#!/usr/bin/env bash
# 重新编译词库并通过 fcitx 热重载 Rime（不重启整个 fcitx5）
set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LOG="$(mktemp /tmp/rime-hot-reload.XXXXXX.log)"
trap 'rm -f "$LOG"' EXIT
if ! rime_deployer --build "$SCRIPT_DIR" /usr/share/rime-data >"$LOG" 2>&1; then
    exit 1
fi
if grep -q '\[error\]' "$LOG"; then
    exit 1
fi
fcitx5-remote -r >/dev/null 2>&1 || true
