#!/usr/bin/env bash
# 一键部署 Rime 配置并让 fcitx5-rime 自己重新部署（等价于托盘菜单「重新部署」）
# 修改了 rime.lua 等 Lua 全局入口时，用 --restart 完整重启 fcitx5。
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SHARED_DIR="${RIME_SHARED_DATA_DIR:-/usr/share/rime-data}"
DO_RESTART=0

usage() {
    cat <<EOF
用法: $(basename "$0") [选项]

重新编译 Rime 词库/配置，并通过 D-Bus 触发 fcitx5-rime 重新部署。

选项:
  --restart      完整重启 fcitx5（修改了 rime.lua/Lua 全局入口时使用）
  --no-reload    只编译部署，不触发 fcitx5 重新部署
  -h, --help     显示本帮助
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --restart) DO_RESTART=1; shift ;;
        --no-reload|--no-restart) NO_RELOAD=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
    esac
done
NO_RELOAD="${NO_RELOAD:-0}"

PREV_IM="$(fcitx5-remote -n 2>/dev/null || true)"
PREV_STATE="$(fcitx5-remote 2>/dev/null || true)"

LOG="$(mktemp /tmp/rime-deploy.XXXXXX.log)"
trap 'rm -f "$LOG"' EXIT

echo "==> 部署 Rime：$SCRIPT_DIR"
if command -v python3 >/dev/null 2>&1 && [[ -f "$SCRIPT_DIR/build_word_bloom.py" ]]; then
    python3 "$SCRIPT_DIR/build_word_bloom.py" "$SCRIPT_DIR" || echo "警告：Bloom 过滤器生成失败，将沿用旧文件" >&2
fi
if ! rime_deployer --build "$SCRIPT_DIR" "$SHARED_DIR" >"$LOG" 2>&1; then
    echo "部署失败，日志如下：" >&2
    cat "$LOG" >&2
    exit 1
fi

if grep -q '\[error\]' "$LOG"; then
    echo "部署日志中有错误：" >&2
    grep '\[error\]' "$LOG" >&2
    exit 1
fi
echo "部署完成，无编译错误。"

if [[ "$NO_RELOAD" -eq 1 ]]; then
    echo "已跳过 fcitx5 重新部署。"
    exit 0
fi

reload_rime() {
    if command -v gdbus >/dev/null 2>&1; then
        if gdbus call --session --dest org.fcitx.Fcitx5 --object-path /controller \
            --method org.fcitx.Fcitx.Controller1.SetConfig \
            'fcitx://config/addon/rime/deploy' '<@a{sv} {}>' >/dev/null 2>&1; then
            return 0
        fi
    fi
    if command -v fcitx5-remote >/dev/null 2>&1; then
        fcitx5-remote -r >/dev/null 2>&1 && return 0 || true
    fi
    return 1
}

if [[ "$DO_RESTART" -eq 1 ]]; then
    service="$(systemctl --user list-units --type=service --plain --no-legend 2>/dev/null \
        | awk '{print $1}' | grep -m1 '^app-fcitx5@' || true)"
    if [[ -n "$service" ]]; then
        echo "==> 重启 fcitx5 服务：$service"
        systemctl --user restart "$service"
    elif command -v fcitx5-remote >/dev/null 2>&1 && fcitx5-remote --check >/dev/null 2>&1; then
        echo "==> 重启 fcitx5 进程"
        fcitx5-remote -e || true
        sleep 0.5
        (setsid /usr/bin/fcitx5 -d >/dev/null 2>&1 &)
    fi
    echo "fcitx5 已重启。"
elif reload_rime; then
    echo "已通过 D-Bus 触发 fcitx5-rime 重新部署（无需手动在 fcitx 菜单操作）。"
else
    echo "未能连接到运行中的 fcitx5，跳过重新部署。"
fi

# 恢复部署前激活的输入法，避免重启后掉回 keyboard-cn
if command -v fcitx5-remote >/dev/null 2>&1; then
    if [[ -n "${PREV_IM:-}" ]] && [[ "$(fcitx5-remote -n 2>/dev/null || true)" != "$PREV_IM" ]]; then
        fcitx5-remote -s "$PREV_IM" >/dev/null 2>&1 || true
    fi
    if [[ "${PREV_STATE:-}" == "2" ]]; then
        fcitx5-remote -o >/dev/null 2>&1 || true
    fi
fi
