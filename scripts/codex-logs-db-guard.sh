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

  if [[ "$protected" != "1" || -s "${db}-wal" ]]; then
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
