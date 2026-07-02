# Codex Local Log Guard：阻止 Codex SQLite 日志持续写盘

这是一个面向 macOS 的本地保护方案，用于处理 Codex 的 `~/.codex/logs_2.sqlite` 因 TRACE 或其他日志持续写入，导致 WAL 频繁变化、数据库膨胀和磁盘高频写入的问题。

它使用 SQLite trigger 阻止 `logs` 表写入，并通过用户级 LaunchAgent 在数据库被重建后自动恢复保护。

> [!WARNING]
> 本方案会阻止 `logs` 表的全部 INSERT，不仅是 TRACE。启用后不会产生新的 Codex 本地日志。排查 Codex 自身故障前，必须临时停用保护。

本项目不是 OpenAI 官方项目。使用前请先阅读风险说明和[完整操作手册](docs/manual.md)。

## 功能

- 阻止 `logs` 表继续写入。
- 首次保护或 trigger 重建后 checkpoint 并 truncate WAL。
- 监听数据库变化，数据库重建后自动恢复 trigger。
- 每 3000 秒执行一次兜底检查。
- trigger 丢失、修复失败和故障恢复时发送 macOS 通知。
- 仅成功清理 WAL 时保持静默，避免重复误报。
- 不调用模型、API 或网络，不消耗 Token。
- 不依赖第三方运行库。

## 环境要求

- macOS
- Codex 已创建 `~/.codex/logs_2.sqlite`
- 系统自带 `/usr/bin/sqlite3`、`/bin/zsh` 和 `launchctl`

## 快速安装

### 1. 下载项目

```bash
git clone https://github.com/shankinchina-dotcom/codex-local-log-guard.git
cd codex-local-log-guard
```

### 2. 先备份数据库

```bash
DB="$HOME/.codex/logs_2.sqlite"
BACKUP="${DB}.bak-$(date +%Y%m%d-%H%M%S)"

/usr/bin/sqlite3 "$DB" ".backup '$BACKUP'"
/usr/bin/sqlite3 -readonly "file:${BACKUP}?immutable=1" "PRAGMA quick_check;"
```

只有 `PRAGMA quick_check` 返回 `ok` 才能继续。

### 3. 安装守护脚本

```bash
/usr/bin/install -d -m 755 "$HOME/.codex/scripts"
/usr/bin/install -m 755 scripts/codex-logs-db-guard.sh \
  "$HOME/.codex/scripts/codex-logs-db-guard.sh"
```

### 4. 生成 LaunchAgent

```bash
PLIST="$HOME/Library/LaunchAgents/com.local.codex-logs-guard.plist"
mkdir -p "$HOME/Library/LaunchAgents"

sed "s|__HOME__|$HOME|g" \
  launchd/com.local.codex-logs-guard.plist.template > "$PLIST"

/usr/bin/plutil -lint "$PLIST"
```

### 5. 首次运行并加载

```bash
"$HOME/.codex/scripts/codex-logs-db-guard.sh"

/bin/launchctl bootstrap "gui/$(id -u)" \
  "$HOME/Library/LaunchAgents/com.local.codex-logs-guard.plist"

/bin/launchctl kickstart -k \
  "gui/$(id -u)/com.local.codex-logs-guard"
```

### 6. 验证

```bash
/bin/launchctl print "gui/$(id -u)/com.local.codex-logs-guard"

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

LaunchAgent 正常状态应包含：

- `last exit code = 0`
- `watching = 1`
- `run interval = 3000 seconds`

`state = not running` 是正常的。该任务只在数据库变化、定时器或失败重试触发时短暂运行。

完整的持续采样和验收标准见[操作手册](docs/manual.md#9-验证安装结果)。

## 临时恢复 Codex 日志

需要排查 Codex 自身问题时：

```bash
/bin/launchctl bootout "gui/$(id -u)" \
  "$HOME/Library/LaunchAgents/com.local.codex-logs-guard.plist"

/usr/bin/sqlite3 "$HOME/.codex/logs_2.sqlite" \
  "DROP TRIGGER IF EXISTS block_logs_insert;"
```

排查结束后恢复：

```bash
"$HOME/.codex/scripts/codex-logs-db-guard.sh"

/bin/launchctl bootstrap "gui/$(id -u)" \
  "$HOME/Library/LaunchAgents/com.local.codex-logs-guard.plist"

/bin/launchctl kickstart -k \
  "gui/$(id -u)/com.local.codex-logs-guard"
```

恢复后必须重新验证 trigger、`MAX(id)`、WAL 和 LaunchAgent 状态。

## 测试

测试只使用临时 SQLite 数据库，不会修改真实 Codex 数据库：

```bash
./tests/run.sh
```

覆盖场景：

- trigger 自动创建。
- INSERT 被忽略且 ID 不增长。
- 健康检查保持幂等。
- 数据库替换后自动恢复。
- trigger 正常时不干预非空 WAL，也不通知。
- 修复失败通知及 30 分钟节流。
- 故障恢复通知。

## 原理

核心 trigger：

```sql
CREATE TRIGGER block_logs_insert
BEFORE INSERT ON logs
BEGIN
  SELECT RAISE(IGNORE);
END;
```

LaunchAgent 使用 `WatchPaths` 监听数据库路径，并通过 `StartInterval=3000` 兜底。守护脚本在 trigger 正常时只读检查，不与 Codex 争抢正常 WAL；只有 trigger 缺失或发生真实故障时才修改数据库或状态。

## 文档

- [完整诊断、安装、恢复和卸载手册](docs/manual.md)
- [守护脚本](scripts/codex-logs-db-guard.sh)
- [LaunchAgent 模板](launchd/com.local.codex-logs-guard.plist.template)

## License

[MIT](LICENSE)
