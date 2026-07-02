#!/bin/zsh
set -euo pipefail
unsetopt BG_NICE

repo_root="${0:A:h:h}"
guard="${repo_root}/scripts/codex-logs-db-guard.sh"
recorder="${repo_root}/tests/notify-recorder.sh"
test_dir="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/codex-logs-guard-test.XXXXXX")"
db="${test_dir}/logs.sqlite"
bad_db="${test_dir}/bad.sqlite"
capture="${test_dir}/notifications.log"
state_dir="${test_dir}/state"
wal_pid=""

cleanup() {
  exec 9>&- 2>/dev/null || true
  if [[ -n "$wal_pid" ]]; then
    /bin/kill "$wal_pid" 2>/dev/null || true
  fi
  /bin/rm -rf "$test_dir"
}
trap cleanup EXIT

assert_eq() {
  local expected="$1"
  local actual="$2"
  local message="$3"
  if [[ "$actual" != "$expected" ]]; then
    print -u2 -- "FAIL: ${message}: expected=${expected} actual=${actual}"
    exit 1
  fi
}

notification_count() {
  if [[ -f "$capture" ]]; then
    /usr/bin/wc -l < "$capture" | /usr/bin/tr -d ' '
  else
    print -- "0"
  fi
}

run_guard() {
  CODEX_LOG_DB="$1" \
  CODEX_LOG_GUARD_STATE_DIR="$state_dir" \
  CODEX_LOG_NOTIFY_COMMAND="$recorder" \
  CODEX_LOG_NOTIFY_CAPTURE="$capture" \
  "$guard"
}

/usr/bin/sqlite3 "$db" "CREATE TABLE logs (id INTEGER PRIMARY KEY AUTOINCREMENT, level TEXT NOT NULL); INSERT INTO logs(level) VALUES ('INFO');"

run_guard "$db"
assert_eq "1" "$(notification_count)" "successful trigger repair must notify once"
assert_eq "Codex 日志保护|检测到保护缺失，已自动恢复并清理 WAL。" "$(/usr/bin/sed -n '1p' "$capture")" "repair notification content"

/usr/bin/sqlite3 "$db" "INSERT INTO logs(level) VALUES ('TRACE');"
db_state="$(/usr/bin/sqlite3 -readonly "$db" "SELECT COUNT(*) || '|' || MAX(id) || '|' || (SELECT seq FROM sqlite_sequence WHERE name='logs') FROM logs;")"
assert_eq "1|1|1" "$db_state" "insert must be ignored without advancing ids"

mtime_before="$(/usr/bin/stat -f '%m' "$db")"
/bin/sleep 1
run_guard "$db"
mtime_after="$(/usr/bin/stat -f '%m' "$db")"
assert_eq "$mtime_before" "$mtime_after" "healthy run must not write database"
assert_eq "1" "$(notification_count)" "healthy run must not notify"

wal_fifo="${test_dir}/wal.fifo"
/usr/bin/mkfifo "$wal_fifo"
/usr/bin/sqlite3 "$db" < "$wal_fifo" > "${test_dir}/wal-session.log" &
wal_pid=$!
exec 9>"$wal_fifo"
print -u9 -- "PRAGMA journal_mode=WAL;"
print -u9 -- "PRAGMA wal_autocheckpoint=0;"
print -u9 -- "CREATE TABLE maintenance (id INTEGER PRIMARY KEY);"
print -u9 -- "INSERT INTO maintenance(id) VALUES (1);"
/bin/sleep 1
if [[ ! -s "${db}-wal" ]]; then
  print -u2 -- "FAIL: test setup must create a non-empty WAL"
  exit 1
fi
run_guard "$db"
assert_eq "1" "$(notification_count)" "healthy WAL must stay silent"
if [[ ! -s "${db}-wal" ]]; then
  print -u2 -- "FAIL: healthy trigger must leave unrelated WAL untouched"
  exit 1
fi
print -u9 -- ".exit"
exec 9>&-
wait "$wal_pid"
wal_pid=""

print -n -- "not a sqlite database" > "$bad_db"
if run_guard "$bad_db" 2>/dev/null; then
  print -u2 -- "FAIL: malformed database must fail"
  exit 1
fi
assert_eq "2" "$(notification_count)" "first failure must notify immediately"

if run_guard "$bad_db" 2>/dev/null; then
  print -u2 -- "FAIL: repeated malformed database run must fail"
  exit 1
fi
assert_eq "2" "$(notification_count)" "failure within 30 minutes must be throttled"

print -- "0" > "${state_dir}/last_failure_notification"
if run_guard "$bad_db" 2>/dev/null; then
  print -u2 -- "FAIL: expired-throttle malformed database run must fail"
  exit 1
fi
assert_eq "3" "$(notification_count)" "failure after throttle window must notify"

run_guard "$db"
assert_eq "4" "$(notification_count)" "recovery after failure must notify once"
assert_eq "Codex 日志保护已恢复|此前故障已解除，trigger 和 WAL 状态正常。" "$(/usr/bin/sed -n '4p' "$capture")" "recovery notification content"

run_guard "$db"
assert_eq "4" "$(notification_count)" "healthy run after recovery must not notify"

/bin/mv "$db" "${db}.old"
/usr/bin/sqlite3 "$db" "CREATE TABLE logs (id INTEGER PRIMARY KEY AUTOINCREMENT, level TEXT NOT NULL);"
run_guard "$db"
trigger_count="$(/usr/bin/sqlite3 -readonly "$db" "SELECT COUNT(*) FROM sqlite_schema WHERE type='trigger' AND name='block_logs_insert';")"
assert_eq "1" "$trigger_count" "replaced database must be repaired"

print -- "PASS: trigger, WAL, replacement, notification, throttle, and recovery"
