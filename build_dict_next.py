#!/usr/bin/env python3
"""扫描当前自然码词库，生成「词头 -> 后续词」映射 dict_next.tsv。

规则：把词库里的词按词边界拆成前后两段（两段本身也都是词库里的词），
例如「比如」得到 比 -> 如，「赛博朋克」得到 赛博 -> 朋克。
供 lua/personal_predict.lua 做词库内联想使用。
"""

import argparse
import re
from collections import defaultdict
from pathlib import Path

CJK_RE = re.compile(r"^[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]+$")
NUM_RE = re.compile(r"^[0-9]+(?:\.[0-9]+)?$")


def load_imported_dict_files(user_dir: Path):
    ext = user_dir / "zrm_pinyin.extended.dict.yaml"
    names = []
    if ext.exists():
        in_imports = False
        for line in ext.read_text(encoding="utf-8", errors="ignore").splitlines():
            s = line.strip()
            if s.startswith("import_tables"):
                in_imports = True
                continue
            if in_imports:
                if s.startswith("- "):
                    name = s[2:].strip().strip('"').strip("'")
                    if name and not name.startswith("#"):
                        names.append(name)
                elif s and not s.startswith("#"):
                    in_imports = False
    files = []
    seen = set()
    for name in names:
        if name in seen:
            continue
        seen.add(name)
        p = user_dir / f"{name}.dict.yaml"
        if p.exists():
            files.append(p)
    return files


def load_vocab_freqs(user_dir: Path):
    freqs = {}
    for fn in ("essay.txt", "essay-zh-hans.txt"):
        p = user_dir / fn
        if not p.exists():
            continue
        for line in p.read_text(encoding="utf-8", errors="ignore").splitlines():
            parts = line.split("\t")
            if len(parts) < 2:
                continue
            try:
                w = float(parts[1])
            except ValueError:
                continue
            word = parts[0]
            if w > freqs.get(word, 0):
                freqs[word] = w
    return freqs


def parse_dict_file(path: Path):
    """返回 [(word, explicit_weight_or_0)]"""
    entries = []
    try:
        f = open(path, encoding="utf-8", errors="ignore")
    except OSError:
        return entries
    with f:
        for line in f:
            raw = line.rstrip("\r\n")
            if not raw or raw[0] == "#" or "\t" not in raw:
                continue
            parts = raw.split("\t")
            word = parts[0].strip()
            if not word or not CJK_RE.match(word):
                continue
            weight = 0.0
            if len(parts) > 2:
                w = parts[2].strip()
                if NUM_RE.match(w):
                    weight = float(w)
            entries.append((word, weight))
    return entries


def build(user_dir: Path, max_per_head=5):
    files = load_imported_dict_files(user_dir)
    freqs = load_vocab_freqs(user_dir)
    weights = {}
    words = set()
    for path in files:
        for word, weight in parse_dict_file(path):
            if len(word) < 1 or len(word) > 8:
                continue
            words.add(word)
            # 词的权重：词频表优先，显式数值权重作为补充
            w = max(freqs.get(word, 0), weights.get(word, 0))
            if weight > 0:
                w = max(w, weight)
            weights[word] = w

    # 自定义/用户词库里的词头始终保留，哪怕不在公用词频表里
    custom_heads = set()
    for fn in ("zrm_pinyin.custom.dict.yaml", "zrm_pinyin.user.dict.yaml",
                      "zrm_pinyin.private.dict.yaml"):
        for word, _ in parse_dict_file(user_dir / fn):
            custom_heads.add(word)

    pairs = defaultdict(dict)
    for word in words:
        if len(word) < 2:
            continue
        for i in range(1, len(word)):
            head, nxt = word[:i], word[i:]
            if len(head) > 4 or len(nxt) > 4:
                continue
            if head not in words or nxt not in words:
                continue
            # 单字词头全保留；多字词头只保留自定义词或较高频词，控制加载开销
            if len(head) > 1 and head not in custom_heads and freqs.get(head, 0) < 3000:
                continue
            # 整词词频/显式权重为主，后词词频只做很小的排序参考
            score = (freqs.get(word, 0) * 10.0
                     + weights.get(word, 0)
                     + freqs.get(nxt, 0) * 0.001 + 1.0)
            if score > pairs[head].get(nxt, 0):
                pairs[head][nxt] = score

    lines = []
    total_pairs = 0
    for head in sorted(pairs):
        items = sorted(pairs[head].items(), key=lambda kv: (-kv[1], kv[0]))[:max_per_head]
        if not items:
            continue
        total_pairs += len(items)
        lines.append(head + "\t" + ",".join(nxt for nxt, _ in items) + "\n")

    out = user_dir / "dict_next.tsv"
    out.write_text("".join(lines), encoding="utf-8")
    return len(files), len(lines), total_pairs, out, pairs


def main():
    ap = argparse.ArgumentParser(description="生成词库续词映射 dict_next.tsv")
    ap.add_argument("--user-dir", default=None)
    ap.add_argument("-n", "--max-per-head", type=int, default=5)
    args = ap.parse_args()
    user_dir = Path(args.user_dir).expanduser().resolve() if args.user_dir else Path(__file__).resolve().parent
    nfiles, nheads, npairs, out, _ = build(user_dir, args.max_per_head)
    print(f"扫描 {nfiles} 个词库文件，生成 {nheads} 个词头 / {npairs} 条接续 -> {out}")


if __name__ == "__main__":
    main()
