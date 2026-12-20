#!/usr/bin/env bash
# 一键部署 Rime 配置并重启 fcitx5（确保 rime.lua / Lua 模块重新加载）
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SHARED_DIR="${RIME_SHARED_DATA_DIR:-/usr/share/rime-data}"
NO_RESTART=0

usage() {
    cat <<EOF
用法: $(basename "$0") [选项]

重新编译 Rime 词库/配置，然后重启 fcitx5 以加载新的 Lua 模块。

选项:
  --no-restart   只编译部署，不重启 fcitx5
  -h, --help     显示本帮助
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-restart) NO_RESTART=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
    esac
done

LOG="$(mktemp /tmp/rime-deploy.XXXXXX.log)"
trap 'rm -f "$LOG"' EXIT

echo "==> 部署 Rime：$SCRIPT_DIR"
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

if [[ "$NO_RESTART" -eq 1 ]]; then
    echo "已跳过 fcitx5 重启（--no-restart）。修改 Lua 代码后建议不带参数重新运行。"
    exit 0
fi

restarted=0
service="$(systemctl --user list-units --type=service --plain --no-legend 2>/dev/null \
    | awk '{print $1}' | grep -m1 '^app-fcitx5@' || true)"
if [[ -n "$service" ]]; then
    echo "==> 重启 fcitx5 服务：$service"
    systemctl --user restart "$service"
    restarted=1
elif command -v fcitx5-remote >/dev/null 2>&1 && fcitx5-remote --check >/dev/null 2>&1; then
    echo "==> 重启 fcitx5 进程"
    fcitx5-remote -e || true
    sleep 0.5
    (setsid /usr/bin/fcitx5 -d >/dev/null 2>&1 &)
    restarted=1
fi

if [[ "$restarted" -eq 1 ]]; then
    sleep 1
    if command -v journalctl >/dev/null 2>&1; then
        lua_err="$(journalctl --user --since '3 seconds ago' --no-pager 2>/dev/null \
            | grep -E 'Lua Compoment|lua_gears.*error' | tail -5 || true)"
        if [[ -n "$lua_err" ]]; then
            echo "注意：fcitx5 日志中出现 Lua 初始化错误：" >&2
            echo "$lua_err" >&2
            exit 1
        fi
    fi
    echo "fcitx5 已重启，Lua 组件加载正常。"
else
    echo "未找到正在运行的 fcitx5，请手动启动后再使用输入法。"
fi
