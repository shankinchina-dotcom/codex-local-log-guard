#!/bin/zsh
set -euo pipefail

repo_root="${0:A:h:h}"
script="${repo_root}/scripts/codex-logs-db-guard.sh"
plist="${repo_root}/launchd/com.local.codex-logs-guard.plist.template"
manual="${repo_root}/docs/manual.md"
extracted_script="$(/usr/bin/mktemp "${TMPDIR:-/tmp}/codex-logs-guard-manual.XXXXXX")"

cleanup() {
  /bin/rm -f "$extracted_script"
}
trap cleanup EXIT

/bin/zsh -n "$script"
/usr/bin/plutil -lint "$plist"

/usr/bin/awk '
  BEGIN { inside=0; found=0 }
  /^```zsh$/ && found==0 { inside=1; found=1; next }
  inside && /^```$/ { exit }
  inside { print }
' "$manual" > "$extracted_script"

/bin/zsh -n "$extracted_script"
/usr/bin/diff -u "$script" "$extracted_script"

personal_path="/Users/shank""luo"
token_prefix="g""ho_"
if /usr/bin/grep -R -n -E "${personal_path}|${token_prefix}[A-Za-z0-9]+" "$repo_root"; then
  print -u2 -- "FAIL: personal path or credential-like value found"
  exit 1
fi

"${repo_root}/tests/test_guard.sh"

print -- "PASS: all checks"
