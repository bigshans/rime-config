#!/usr/bin/env bash
# 重新编译词库并让 fcitx5-rime 通过 D-Bus 执行「重新部署」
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
# 等价于 fcitx 托盘菜单里的「重新部署」
if command -v gdbus >/dev/null 2>&1; then
    gdbus call --session --dest org.fcitx.Fcitx5 --object-path /controller \
        --method org.fcitx.Fcitx.Controller1.SetConfig \
        'fcitx://config/addon/rime/deploy' '<@a{sv} {}>' >/dev/null 2>&1 || true
fi
