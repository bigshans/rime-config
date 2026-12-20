#!/usr/bin/env bash
# 让 fcitx5-rime 自己执行「重新部署」（与托盘菜单「重新部署」相同），
# 等编译产物更新后弹通知确认已生效。
set -uo pipefail

DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
STAMP="$DIR/build/zrm_pinyin.prism.bin"

stamp() { [ -f "$STAMP" ] && stat -c '%y %s' "$STAMP" 2>/dev/null || echo none; }
notify() {
    command -v notify-send >/dev/null 2>&1 || return 0
    notify-send -a fcitx5 -t 1500 'Rime 自造词' "$1" >/dev/null 2>&1 || true
}

before="$(stamp)"

if command -v gdbus >/dev/null 2>&1; then
    gdbus call --session --dest org.fcitx.Fcitx5 --object-path /controller \
        --method org.fcitx.Fcitx.Controller1.SetConfig \
        'fcitx://config/addon/rime/deploy' '<@a{sv} {}>' >/dev/null || true
fi

# 等待 fcitx5-rime 后台编译完成（编译产物时间戳变化），最多 20 秒
for _ in $(seq 1 200); do
    sleep 0.1
    if [ "$(stamp)" != "$before" ]; then
        # 再等一下让写入落盘
        sleep 0.2
        notify '自造词已生效（热重载完成）'
        exit 0
    fi
done

# 兜底：请求 fcitx5 重新加载配置
command -v fcitx5-remote >/dev/null 2>&1 && fcitx5-remote -r >/dev/null 2>&1 || true
notify '热重载超时，已请求重新加载配置，如仍未生效请手动重新部署'
exit 0
