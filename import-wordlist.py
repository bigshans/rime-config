#!/usr/bin/env python3
"""把自定义词表导入为 zrm_pinyin.custom 词库（自动生成自然码+辅助码）。

用法:
    ./import-wordlist.py 词表.txt
    ./import-wordlist.py 词表1.txt 词表2.txt -w 20000

词表格式（UTF-8，纯文本，可用 Tab 分隔）:
    词
    词<TAB>权重
    # 也兼容带编码的 Rime 词库：词<TAB>编码<TAB>权重（编码列会被忽略）

导入的词会自动按单字读音生成自然码编码（含辅助码）；
若遇到多音字词条读音不对，可在 zrm_pinyin.user.dict.yaml 中手写覆盖。
"""

import argparse
import re
import subprocess
import sys
from pathlib import Path

HEADER = """---
name: zrm_pinyin.custom
version: "1.0"
sort: by_weight
columns:
  - text
  - weight
use_preset_vocabulary: true
...
"""

CJK_RE = re.compile(r"[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]")
NUM_RE = re.compile(r"^[0-9]+(?:\.[0-9]+)?$")


def parse_wordlist(path, default_weight):
    entries = {}
    skipped = 0
    with open(path, encoding="utf-8", errors="ignore") as f:
        for line in f:
            raw = line.rstrip("\r\n")
            if not raw.strip() or raw.lstrip().startswith("#"):
                continue
            if raw.strip() in ("---", "..."):
                continue
            parts = raw.split("\t")
            word = parts[0].strip()
            if not word or not CJK_RE.search(word):
                skipped += 1
                continue
            # 词条只接受纯中文（不支持的字符会让自动注音失败）
            if not all(CJK_RE.match(ch) for ch in word):
                skipped += 1
                continue
            weight = None
            # 从后续列中取最后一个纯数字列当权重
            for field in reversed(parts[1:]):
                field = field.strip()
                if NUM_RE.match(field):
                    weight = field
                    break
            if weight is None and default_weight is not None:
                weight = str(default_weight)
            entries[word] = weight
    return entries, skipped


def load_existing(path):
    entries = {}
    if not path.exists():
        return entries
    in_body = False
    with open(path, encoding="utf-8", errors="ignore") as f:
        for line in f:
            raw = line.rstrip("\r\n")
            if not in_body:
                if raw.strip() == "...":
                    in_body = True
                continue
            if not raw.strip() or raw.lstrip().startswith("#"):
                continue
            parts = raw.split("\t")
            word = parts[0].strip()
            if not word:
                continue
            weight = parts[1].strip() if len(parts) > 1 and parts[1].strip() else None
            entries[word] = weight
    return entries


def main():
    ap = argparse.ArgumentParser(description="导入自定义词表到 zrm_pinyin.custom.dict.yaml")
    ap.add_argument("files", nargs="+", help="词表文本文件（UTF-8）")
    ap.add_argument("-o", "--output", default=None, help="输出词库路径（默认同目录 zrm_pinyin.custom.dict.yaml）")
    ap.add_argument("-w", "--default-weight", type=int, default=10000,
                    help="未提供权重时的默认权重（默认 10000，设 0 表示留空走预设词频）")
    ap.add_argument("--replace", action="store_true", help="清空已有自定义词库，只保留本次导入")
    args = ap.parse_args()

    script_dir = Path(__file__).resolve().parent
    out_path = Path(args.output) if args.output else script_dir / "zrm_pinyin.custom.dict.yaml"

    existing = {} if args.replace else load_existing(out_path)
    total_added = 0
    total_updated = 0
    total_skipped = 0

    for file in args.files:
        path = Path(file)
        if not path.is_file():
            print(f"跳过不存在的文件: {file}", file=sys.stderr)
            continue
        entries, skipped = parse_wordlist(path, args.default_weight if args.default_weight > 0 else None)
        total_skipped += skipped
        for word, weight in entries.items():
            if word in existing:
                total_updated += 1
            else:
                total_added += 1
            existing[word] = weight

    def sort_key(item):
        word, weight = item
        try:
            return (-float(weight), word)
        except (TypeError, ValueError):
            return (1, word)

    lines = [HEADER]
    for word, weight in sorted(existing.items(), key=sort_key):
        if weight is None:
            lines.append(f"{word}\n")
        else:
            lines.append(f"{word}\t{weight}\n")

    fd = open(out_path, "w", encoding="utf-8")
    try:
        fd.writelines(lines)
    finally:
        fd.close()

    print(f"已写入 {out_path}")
    print(f"新增 {total_added} 条，更新 {total_updated} 条，跳过 {total_skipped} 条，共 {len(existing)} 条")
    builder = script_dir / "build_dict_next.py"
    if builder.exists():
        r = subprocess.run([sys.executable, str(builder), "--user-dir", str(out_path.parent)],
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        print((r.stdout or "").strip())
    ext = out_path.parent / "zrm_pinyin.extended.dict.yaml"
    if ext.exists() and "zrm_pinyin.custom" not in ext.read_text(encoding="utf-8", errors="ignore"):
        print("提示: 请确认 zrm_pinyin.extended.dict.yaml 的 import_tables 中包含 zrm_pinyin.custom", file=sys.stderr)
    print("导入后请重新部署 Rime / 重启 fcitx5 生效。")


if __name__ == "__main__":
    main()
