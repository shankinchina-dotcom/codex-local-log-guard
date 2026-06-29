#!/bin/zsh
set -euo pipefail

print -- "${1}|${2}" >> "${CODEX_LOG_NOTIFY_CAPTURE:?}"
