#!/usr/bin/env bash
# 让 fcitx5-rime 自己执行「重新部署」（与托盘菜单「重新部署」相同），
# 由它负责编译词库并热重载，不再额外运行一次 rime_deployer。
set -euo pipefail
if command -v gdbus >/dev/null 2>&1; then
    gdbus call --session --dest org.fcitx.Fcitx5 --object-path /controller \
        --method org.fcitx.Fcitx.Controller1.SetConfig \
        'fcitx://config/addon/rime/deploy' '<@a{sv} {}>' >/dev/null
fi
