#!/usr/bin/env bash
# 下载本配置需要但未入库的大文件：万象 LTS 语法模型
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

GRAM_NAME="wanxiang-lts-zh-hans.gram"
GRAM_URL="https://github.com/amzxyz/RIME-LMDG/releases/download/LTS/${GRAM_NAME}"
GRAM_SIZE=383924268
GRAM_SHA256="8faf066988a00fdd31e0d80f231e0b8db8ea78f3412b3214c700fd3ebb53af0e"
TARGET="${SCRIPT_DIR}/${GRAM_NAME}"
FORCE=0

usage() {
    cat <<EOF
用法: $(basename "$0") [选项]

下载/校验语法模型 ${GRAM_NAME}（约 366 MiB）到 Rime 用户目录：
  ${TARGET}

选项:
  -f, --force   即使已存在也重新下载
  -h, --help    显示本帮助
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -f|--force) FORCE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
    esac
done

file_ok() {
    local f="$1"
    [[ -f "$f" ]] || return 1
    [[ "$(stat -c%s "$f")" == "$GRAM_SIZE" ]] || return 1
    [[ "$(sha256sum "$f" | awk '{print $1}')" == "$GRAM_SHA256" ]]
}

if [[ "$FORCE" -eq 0 ]] && file_ok "$TARGET"; then
    echo "已存在且校验通过：$TARGET"
    exit 0
fi

if [[ -e "$TARGET" && "$FORCE" -eq 0 ]]; then
    echo "检测到已存在的文件校验不通过，将重新下载：$TARGET"
fi

TMP="$(mktemp "${TARGET}.part.XXXXXX")"
trap 'rm -f "$TMP"' EXIT

echo "下载 ${GRAM_NAME} ..."
if command -v curl >/dev/null 2>&1; then
    curl -fL --retry 3 --retry-delay 2 --progress-bar -o "$TMP" "$GRAM_URL"
elif command -v wget >/dev/null 2>&1; then
    wget -O "$TMP" "$GRAM_URL"
else
    echo "需要 curl 或 wget 才能下载" >&2
    exit 1
fi

if ! file_ok "$TMP"; then
    echo "校验失败：大小或 sha256 不匹配" >&2
    exit 1
fi

mv -f "$TMP" "$TARGET"
trap - EXIT
echo "完成：$TARGET"
echo "重新部署 Rime / 重启 fcitx5 后生效。"
