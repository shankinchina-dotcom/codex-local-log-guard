# Codex 本地日志持续写盘处理方案

## 1. 适用场景

本文用于处理 macOS 上 Codex 的 `~/.codex/logs_2.sqlite` 因 TRACE 或其他日志持续写入，导致磁盘高频写入、WAL 反复变化或数据库快速膨胀的问题。

方案包含：

1. 判断是否确实存在持续写盘。
2. 备份并验证数据库。
3. 使用 SQLite trigger 阻止 `logs` 表继续写入。
4. 首次保护或 trigger 重建后 checkpoint 并 truncate WAL。
5. 使用 LaunchAgent 在数据库被重建后自动恢复保护。
6. 使用 macOS 原生通知报告修复失败、自动恢复和故障恢复。

## 2. 重要风险

本方案会阻止 `logs` 表的全部 INSERT，不仅是 TRACE。启用后不会产生新的 Codex 本地日志。

这意味着：

- 可以停止该数据库的日志写盘。
- 不影响模型调用，不消耗 Token，也不调用网络。
- 排查 Codex 自身故障时，必须先临时停用保护，否则无法获得新日志。
- SQLite trigger 和 LaunchAgent 都属于持久化配置，执行前应获得设备所有者明确授权。

如果只想降低 TRACE 级别而保留其他日志，应优先寻找 Codex 官方提供的日志级别配置。本方案适用于没有可靠上游开关，且已经确认需要完全停止本地日志写入的情况。

## 3. 环境要求

- macOS
- 当前用户可使用 `/usr/bin/sqlite3`、`/bin/zsh` 和 `launchctl`
- 数据库路径为 `~/.codex/logs_2.sqlite`
- `logs` 表存在

检查依赖：

```bash
/usr/bin/sqlite3 --version
/bin/zsh --version
test -f "$HOME/.codex/logs_2.sqlite"
```

## 4. 先确认是否中招

### 4.1 查看文件大小和时间

```bash
ls -lh "$HOME/.codex/logs_2.sqlite"*
stat -f '%N|size=%z|mtime=%Sm' -t '%Y-%m-%d %H:%M:%S' \
  "$HOME/.codex/logs_2.sqlite" \
  "$HOME/.codex/logs_2.sqlite-wal" \
  "$HOME/.codex/logs_2.sqlite-shm"
```

不要只看 WAL 大小。WAL 可能保持固定容量并循环复用，但修改时间持续变化，仍然代表持续写盘。

### 4.2 检查数据库和日志分布

```bash
/usr/bin/sqlite3 -readonly "$HOME/.codex/logs_2.sqlite" "
SELECT 'quick_check', quick_check FROM pragma_quick_check;
SELECT 'journal_mode', journal_mode FROM pragma_journal_mode;
SELECT level, COUNT(*), SUM(estimated_bytes), MIN(id), MAX(id)
FROM logs
GROUP BY level
ORDER BY COUNT(*) DESC;
SELECT 'state', MAX(id),
       (SELECT seq FROM sqlite_sequence WHERE name='logs'),
       COUNT(*)
FROM logs;
"
```

### 4.3 连续采样

```bash
for i in 1 2 3 4 5; do
  /usr/bin/sqlite3 -readonly "$HOME/.codex/logs_2.sqlite" "
  SELECT strftime('%Y-%m-%d %H:%M:%f','now','localtime'),
         MAX(id),
         (SELECT seq FROM sqlite_sequence WHERE name='logs'),
         COUNT(*)
  FROM logs;
  "
  stat -f 'wal_size=%z|wal_mtime=%Sm' -t '%Y-%m-%d %H:%M:%S' \
    "$HOME/.codex/logs_2.sqlite-wal"
  sleep 3
done
```

以下任一情况可以证明仍在写入：

- `MAX(id)` 或 `sqlite_sequence` 持续增长。
- WAL 修改时间持续变化。
- WAL 大小持续增长。

## 5. 备份数据库

使用 SQLite 在线备份，不要直接复制一个正在写入的数据库：

```bash
DB="$HOME/.codex/logs_2.sqlite"
BACKUP="${DB}.bak-$(date +%Y%m%d-%H%M%S)"

/usr/bin/sqlite3 "$DB" ".backup '$BACKUP'"
/usr/bin/sqlite3 -readonly "file:${BACKUP}?immutable=1" "PRAGMA quick_check;"
ls -lh "$BACKUP"
```

`PRAGMA quick_check` 必须返回 `ok` 后才能继续。

## 6. 一次性停止写入

创建一个拦截全部 INSERT 的 trigger，并清空 WAL：

```bash
/usr/bin/sqlite3 "$HOME/.codex/logs_2.sqlite" ".timeout 10000" "
BEGIN IMMEDIATE;
DROP TRIGGER IF EXISTS block_trace_insert;
DROP TRIGGER IF EXISTS block_logs_insert;
CREATE TRIGGER block_logs_insert
BEFORE INSERT ON logs
BEGIN
  SELECT RAISE(IGNORE);
END;
COMMIT;
PRAGMA wal_checkpoint(TRUNCATE);
"
```

预期 checkpoint 输出为：

```text
0|0|0
```

只创建 trigger 不能覆盖数据库被 Codex 更新或重建的情况，因此还需要守护脚本和 LaunchAgent。

## 7. 安装守护脚本

创建目录：

```bash
mkdir -p "$HOME/.codex/scripts"
```

将以下内容保存为：

```text
~/.codex/scripts/codex-logs-db-guard.sh
```

脚本内容：

```zsh
#!/bin/zsh
set -uo pipefail

sqlite="${CODEX_LOG_SQLITE:-/usr/bin/sqlite3}"
db="${CODEX_LOG_DB:-${HOME}/.codex/logs_2.sqlite}"
state_dir="${CODEX_LOG_GUARD_STATE_DIR:-${HOME}/.codex/logs-guard-state}"
notify_command="${CODEX_LOG_NOTIFY_COMMAND:-}"
failure_marker="${state_dir}/failure_active"
failure_notification_time="${state_dir}/last_failure_notification"
trigger_repaired=0
checked=0

notify_user() {
  local title="$1"
  local message="$2"

  if [[ -n "$notify_command" ]]; then
    "$notify_command" "$title" "$message"
    return
  fi

  /usr/bin/osascript - "$title" "$message" <<'APPLESCRIPT'
on run argv
    display notification (item 2 of argv) with title (item 1 of argv)
end run
APPLESCRIPT
}

safe_notify() {
  notify_user "$1" "$2" >/dev/null 2>&1 || true
}

record_failure() {
  local now
  local last=0

  /bin/mkdir -p "$state_dir" || {
    safe_notify "Codex 日志保护失败" "无法恢复日志保护，将按 10 秒节流重试。"
    return
  }

  now="$(/bin/date +%s)"
  if [[ -r "$failure_notification_time" ]]; then
    last="$(<"$failure_notification_time")"
  fi
  [[ "$last" == <-> ]] || last=0

  if (( now - last >= 1800 )); then
    safe_notify "Codex 日志保护失败" "无法恢复日志保护，将按 10 秒节流重试。"
    print -- "$now" > "$failure_notification_time"
  fi

  if [[ ! -e "$failure_marker" ]]; then
    print -- "$now" > "$failure_marker"
  fi
}

record_success() {
  if [[ -e "$failure_marker" ]]; then
    safe_notify "Codex 日志保护已恢复" "此前故障已解除，trigger 和 WAL 状态正常。"
    /bin/rm -f "$failure_marker" "$failure_notification_time"
  elif (( trigger_repaired )); then
    safe_notify "Codex 日志保护" "检测到保护缺失，已自动恢复并清理 WAL。"
  fi
}

check_and_repair() {
  local protected
  local checkpoint
  local verified

  [[ -f "$db" ]] || return 0
  checked=1

  protected="$($sqlite -readonly "$db" "SELECT COUNT(*) FROM sqlite_schema WHERE type='trigger' AND name='block_logs_insert' AND tbl_name='logs' AND sql NOT LIKE '%WHEN%' AND sql LIKE '%BEFORE INSERT ON logs%' AND sql LIKE '%RAISE(IGNORE)%';")" || return 70

  if [[ "$protected" != "1" ]]; then
    $sqlite "$db" ".timeout 10000" "BEGIN IMMEDIATE; DROP TRIGGER IF EXISTS block_trace_insert; DROP TRIGGER IF EXISTS block_logs_insert; CREATE TRIGGER block_logs_insert BEFORE INSERT ON logs BEGIN SELECT RAISE(IGNORE); END; COMMIT;" >/dev/null || return 70
    trigger_repaired=1
  fi

  if [[ "$protected" != "1" ]]; then
    checkpoint="$($sqlite "$db" ".timeout 10000" "PRAGMA wal_checkpoint(TRUNCATE);")" || return 75
    [[ "$checkpoint" == 0\|* ]] || return 75
  fi

  verified="$($sqlite -readonly "$db" "SELECT COUNT(*) FROM sqlite_schema WHERE type='trigger' AND name='block_logs_insert' AND tbl_name='logs' AND sql NOT LIKE '%WHEN%' AND sql LIKE '%BEFORE INSERT ON logs%' AND sql LIKE '%RAISE(IGNORE)%';")" || return 70
  [[ "$verified" == "1" ]] || return 70
}

check_and_repair
result=$?

if (( result != 0 )); then
  record_failure
  exit "$result"
fi

if (( checked )); then
  record_success
fi
```

设置权限并检查语法：

```bash
chmod 755 "$HOME/.codex/scripts/codex-logs-db-guard.sh"
/bin/zsh -n "$HOME/.codex/scripts/codex-logs-db-guard.sh"
```

这个版本特意区分了两种情况：

- trigger 真正丢失并重建：通知一次。
- 仅成功清理 WAL：保持静默，避免重复误报。

## 8. 安装 LaunchAgent

先查看自己的绝对 HOME 路径：

```bash
printf '%s\n' "$HOME"
```

将下面 XML 中所有 `/Users/YOUR_USERNAME` 替换成上一步输出的真实路径，然后保存为：

```text
~/Library/LaunchAgents/com.local.codex-logs-guard.plist
```

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.local.codex-logs-guard</string>

    <key>ProgramArguments</key>
    <array>
        <string>/bin/zsh</string>
        <string>/Users/YOUR_USERNAME/.codex/scripts/codex-logs-db-guard.sh</string>
    </array>

    <key>EnvironmentVariables</key>
    <dict>
        <key>HOME</key>
        <string>/Users/YOUR_USERNAME</string>
    </dict>

    <key>RunAtLoad</key>
    <true/>

    <key>WatchPaths</key>
    <array>
        <string>/Users/YOUR_USERNAME/.codex/logs_2.sqlite</string>
    </array>

    <key>StartInterval</key>
    <integer>3000</integer>

    <key>ThrottleInterval</key>
    <integer>10</integer>

    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>

    <key>ProcessType</key>
    <string>Background</string>

    <key>Nice</key>
    <integer>10</integer>

    <key>LowPriorityIO</key>
    <true/>

    <key>StandardOutPath</key>
    <string>/dev/null</string>

    <key>StandardErrorPath</key>
    <string>/dev/null</string>
</dict>
</plist>
```

检查并加载：

```bash
PLIST="$HOME/Library/LaunchAgents/com.local.codex-logs-guard.plist"

/usr/bin/plutil -lint "$PLIST"
"$HOME/.codex/scripts/codex-logs-db-guard.sh"
/bin/launchctl bootstrap "gui/$(id -u)" "$PLIST"
/bin/launchctl kickstart -k "gui/$(id -u)/com.local.codex-logs-guard"
```

如果服务已经加载，先执行：

```bash
/bin/launchctl bootout "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.local.codex-logs-guard.plist"
```

然后重新执行 `bootstrap` 和 `kickstart`。

## 9. 验证安装结果

### 9.1 检查服务

```bash
/bin/launchctl print "gui/$(id -u)/com.local.codex-logs-guard"
```

正常结果应包含：

- `last exit code = 0`
- `watching = 1`
- `run interval = 3000 seconds`

`state = not running` 对这个一次性检查任务是正常的。它只在 WatchPaths、定时器或失败重试触发时短暂运行。

### 9.2 检查数据库

```bash
/usr/bin/sqlite3 -readonly "$HOME/.codex/logs_2.sqlite" "
SELECT 'quick_check', quick_check FROM pragma_quick_check;
SELECT name, sql
FROM sqlite_schema
WHERE type='trigger' AND name='block_logs_insert';
SELECT 'state', MAX(id),
       (SELECT seq FROM sqlite_sequence WHERE name='logs'),
       COUNT(*)
FROM logs;
"
```

### 9.3 再次连续采样

重复第 4.3 节的采样。通过标准：

- `MAX(id)` 不增长。
- `sqlite_sequence` 不增长。
- 行数不增长。
- WAL 没有持续增长或持续刷新；允许其他数据库维护产生小型、稳定的 WAL。

## 10. 通知行为

脚本使用 macOS 原生 `osascript` 通知：

- trigger 丢失并成功重建：通知一次。
- trigger 正常时不主动 checkpoint，也不因小型 WAL 通知。
- trigger 重建或随后的 checkpoint 失败：立即通知。
- 持续失败：30 分钟最多通知一次。
- 故障后恢复：通知一次。
- 健康检查：不通知。

故障状态保存在：

```text
~/.codex/logs-guard-state
```

通知不调用模型、API 或网络，不消耗 Token。如果没有横幅，检查 macOS 的通知设置；通知被系统隐藏不影响守护和自动修复。

## 11. 临时恢复 Codex 日志

需要排查 Codex 自身问题时，先取得设备所有者明确授权，然后执行：

```bash
/bin/launchctl bootout "gui/$(id -u)" \
  "$HOME/Library/LaunchAgents/com.local.codex-logs-guard.plist"

/usr/bin/sqlite3 "$HOME/.codex/logs_2.sqlite" \
  "DROP TRIGGER IF EXISTS block_logs_insert;"
```

确认 trigger 已移除：

```bash
/usr/bin/sqlite3 -readonly "$HOME/.codex/logs_2.sqlite" "
SELECT COUNT(*)
FROM sqlite_schema
WHERE type='trigger' AND name='block_logs_insert';
"
```

预期结果为 `0`。此时再复现故障并收集日志。

## 12. 排查完成后恢复保护

```bash
"$HOME/.codex/scripts/codex-logs-db-guard.sh"

/bin/launchctl bootstrap "gui/$(id -u)" \
  "$HOME/Library/LaunchAgents/com.local.codex-logs-guard.plist"

/bin/launchctl kickstart -k \
  "gui/$(id -u)/com.local.codex-logs-guard"
```

恢复后必须重新执行第 9 节的全部验证，不能只确认 trigger 存在。

## 13. 卸载和回滚

永久停用前先备份数据库。然后执行：

```bash
/bin/launchctl bootout "gui/$(id -u)" \
  "$HOME/Library/LaunchAgents/com.local.codex-logs-guard.plist"

/usr/bin/sqlite3 "$HOME/.codex/logs_2.sqlite" \
  "DROP TRIGGER IF EXISTS block_logs_insert;"
```

确认 Codex 已恢复写入后，才考虑删除以下文件：

```text
~/.codex/scripts/codex-logs-db-guard.sh
~/Library/LaunchAgents/com.local.codex-logs-guard.plist
~/.codex/logs-guard-state
```

通常不需要用旧备份覆盖当前数据库。覆盖会丢失备份之后的数据，仅应在数据库损坏且明确接受数据回退时执行。

## 14. 常见问题

### 14.1 “检测到保护缺失”通知一直弹

检查脚本是否错误地把“WAL 清理成功”也标记成 trigger 修复。正确版本只在真正重建 trigger 时设置：

```zsh
trigger_repaired=1
```

trigger 正常时不得因 WAL 非空执行 checkpoint。checkpoint 只能发生在本次确实发现并重建 trigger 的分支中。

### 14.2 `state = not running` 是否代表失效

不是。该 LaunchAgent 是短任务，正常完成后退出。重点检查 `last exit code = 0`、`watching = 1` 和 `run interval = 3000 seconds`。

### 14.3 `last exit code` 非 0

LaunchAgent 将 stdout 和 stderr 重定向到了 `/dev/null`。手动运行脚本查看真实错误：

```bash
"$HOME/.codex/scripts/codex-logs-db-guard.sh"
echo $?
```

常见原因：

- 数据库正在重建，`logs` 表尚未出现。
- SQLite 被其他进程长时间锁定。
- 数据库损坏。
- 文件权限错误。

### 14.4 WAL 大小固定是否代表没有写盘

不代表。WAL 可以固定容量循环复用。必须同时检查 WAL 修改时间、`MAX(id)` 和 `sqlite_sequence`。

### 14.5 电脑重启后是否有效

有效。用户登录后 LaunchAgent 会自动加载并立即运行一次。未登录期间 LaunchAgent 不运行，但 Codex 通常也不会运行。

### 14.6 是否消耗 Token

不消耗。整个方案只运行本机 zsh、SQLite、launchd 和 macOS 通知。

## 15. 最终验收清单

- [ ] 备份存在且 `PRAGMA quick_check` 返回 `ok`。
- [ ] `block_logs_insert` 存在且没有 `WHEN` 条件。
- [ ] LaunchAgent 的 plist 通过 `plutil -lint`。
- [ ] LaunchAgent `last exit code = 0`。
- [ ] LaunchAgent `watching = 1`。
- [ ] LaunchAgent `run interval = 3000 seconds`。
- [ ] 连续采样至少 15 秒，`MAX(id)`、序列和行数不增长。
- [ ] WAL 没有持续增长或持续刷新；小型、稳定的 WAL 可以存在。
- [ ] trigger 丢失并恢复时会通知。
- [ ] trigger 正常且存在非空 WAL 时，不 checkpoint、不通知。
- [ ] 修复失败通知具备 30 分钟节流。
- [ ] 已记录临时恢复日志和恢复保护的操作流程。
