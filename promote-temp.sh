#!/usr/bin/env bash
# 快速列出当前临时词，选择若干加入私人词库（zrm_pinyin.private.dict.yaml），然后触发热重载。
#
# 用法：
#   ./promote-temp.sh         交互选择（终端里用 fzf，桌面快捷键/非终端用 kdialog）
#   ./promote-temp.sh --all   把当前所有临时词加入词典
#
# 选中的词会从 /dev/shm/rime-temp-phrases.tsv 中移除，并追加到
# zrm_pinyin.private.dict.yaml，随后调用 hot-reload.sh。
set -euo pipefail

DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TEMP="${RIME_TEMP_PHRASE_FILE:-/dev/shm/rime-temp-phrases.tsv}"
USER_DICT="${RIME_USER_DICT:-$DIR/zrm_pinyin.private.dict.yaml}"

notify() {
    command -v notify-send >/dev/null 2>&1 || return 0
    notify-send -a fcitx5 -t 2000 'Rime 临时词' "$1" >/dev/null 2>&1 || true
}

if [ ! -s "$TEMP" ]; then
    echo "当前没有临时词。"
    notify "当前没有临时词"
    exit 0
fi

# 按词去重（同一词只保留第一条编码），生成编号表：编号<TAB>词<TAB>编码
mapfile -t ENTRIES < <(awk -F'\t' 'NF>=2 && $2 != "" && !seen[$2]++ {printf "%d\t%s\t%s\n", ++n, $2, $1}' "$TEMP")
if [ "${#ENTRIES[@]}" -eq 0 ]; then
    echo "当前没有临时词。"
    exit 0
fi

if [ "${1:-}" = "--all" ]; then
    SELECTED="$(printf '%s\n' "${ENTRIES[@]}" | cut -f1)"
elif [ -t 0 ] && [ -t 1 ] && command -v fzf >/dev/null 2>&1; then
    SELECTED="$(printf '%s\n' "${ENTRIES[@]}" \
        | fzf --multi --reverse --height=60% --delimiter='\t' --with-nth=2,3 \
            --header='Tab 多选，Enter 加入词典，Esc 取消（词 | 编码）' \
        | cut -f1 || true)"
elif command -v kdialog >/dev/null 2>&1 && [ -n "${WAYLAND_DISPLAY:-}${DISPLAY:-}" ]; then
    args=()
    while IFS=$'\t' read -r idx word code; do
        args+=("$idx" "$word    ($code)" "off")
    done <<< "$(printf '%s\n' "${ENTRIES[@]}")"
    SELECTED="$(kdialog --checklist '选择要加入词典的临时词' 420 520 20 "${args[@]}" 2>/dev/null \
        | tr ' ' '\n' | tr -d '"' || true)"
else
    echo "当前临时词（词 / 编码）："
    printf '%s\n' "${ENTRIES[@]}" | awk -F'\t' '{printf "  %-14s %s\n", $2, $3}'
    echo "提示：终端里可用 fzf 交互选择，或使用 --all 全部加入。"
    exit 0
fi

[ -n "${SELECTED:-}" ] || exit 0

declare -A PICK=()
for idx in $SELECTED; do
    PICK["$idx"]=1
done

word_exists() {
    awk -F'\t' -v w="$1" '$0 == w || $1 == w { found = 1 } END { exit found ? 0 : 1 }' "$USER_DICT" 2>/dev/null
}

added=0
skipped=0
selected_words=()
added_words=()
for line in "${ENTRIES[@]}"; do
    IFS=$'\t' read -r idx word code <<< "$line"
    [ -n "${PICK[$idx]:-}" ] || continue
    selected_words+=("$word")
    if word_exists "$word"; then
        skipped=$((skipped + 1))
        continue
    fi
    if [ -s "$USER_DICT" ] && [ -n "$(tail -c 1 "$USER_DICT" 2>/dev/null)" ]; then
        printf '\n' >> "$USER_DICT"
    fi
    printf '%s\n' "$word" >> "$USER_DICT"
    added=$((added + 1))
    added_words+=("$word")
done

# 选中的词从临时表移除（已在词典里的也一并清掉，避免临时表残留）
if [ "${#selected_words[@]}" -gt 0 ] && [ -f "$TEMP" ]; then
    tmp_tmp="${TEMP}.tmp.$$"
    printf '%s\n' "${selected_words[@]}" | awk -F'\t' '
        NR == FNR { sel[$0] = 1; next }
        NF >= 2 && !($2 in sel) { print }
    ' - "$TEMP" > "$tmp_tmp"
    mv -f "$tmp_tmp" "$TEMP"
    chmod 600 "$TEMP" 2>/dev/null || true
fi

if [ "$added" -gt 0 ]; then
    preview="$added 个"
    if [ "${#added_words[@]}" -le 3 ]; then
        preview="$added 个：$(IFS='、'; echo "${added_words[*]}")"
    fi
    msg="已加入 $preview 到词典（正在重编词库）"
    [ "$skipped" -gt 0 ] && msg="$msg，跳过已存在 $skipped 个"
    echo "$msg"
    notify "$msg"
    if [ -x "$DIR/hot-reload.sh" ]; then
        nohup "$DIR/hot-reload.sh" >/dev/null 2>&1 &
    fi
else
    msg="所选的 $skipped 个词已在词典中（已从临时表移除）"
    echo "$msg"
    notify "$msg"
fi
