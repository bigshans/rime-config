#!/usr/bin/env python3
"""从当前词库生成词条存在性 Bloom 过滤器 zrm_words.bloom（供无感造词去重）。"""
import sys, os, re

BITS = 1 << 26          # 16 MiB / 128M bits
HASHES = 3

def h1(s):
    x = 2166136261
    for b in s.encode('utf-8'):
        x = ((x ^ b) * 16777619) & 0xffffffff
    return x

def h2(s):
    x = 5381
    for b in s.encode('utf-8'):
        x = ((x * 33) ^ b) & 0xffffffff
    return x

def dict_files(root):
    ext = os.path.join(root, 'zrm_pinyin.extended.dict.yaml')
    names = []
    if os.path.exists(ext):
        in_imports = False
        for line in open(ext, encoding='utf-8', errors='ignore'):
            s = line.strip()
            if s.startswith('import_tables'):
                in_imports = True
                continue
            if in_imports:
                if s.startswith('- '):
                    names.append(s[2:].strip().strip('"').strip("'"))
                elif s and not s.startswith('#'):
                    in_imports = False
    files = []
    for name in names:
        p = os.path.join(root, name + '.dict.yaml')
        if os.path.exists(p):
            files.append(p)
    cp = os.path.join(root, 'custom_phrase.dict.yaml')
    if os.path.exists(cp):
        files.append(cp)
    return files

def main():
    root = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))
    out = os.path.join(root, 'zrm_words.bloom')
    buf = bytearray((BITS + 7) // 8)
    count = 0
    for path in dict_files(root):
        for line in open(path, encoding='utf-8', errors='ignore'):
            if not line or line.startswith('#') or line.startswith('---') or line.startswith('...'):
                continue
            if '\t' in line:
                word = line.split('\t', 1)[0].strip()
            else:
                word = line.strip()
            if not word or word.startswith('- ') or ':' in word and '\t' not in line:
                continue
            if not word:
                continue
            a, b = h1(word), h2(word)
            for i in range(HASHES):
                idx = (a + i * b) % BITS
                buf[idx >> 3] |= 1 << (idx & 7)
            count += 1
    with open(out, 'wb') as f:
        f.write(buf)
    print(f"word bloom: {count} entries, {len(buf)} bytes -> {out}")

if __name__ == '__main__':
    main()
