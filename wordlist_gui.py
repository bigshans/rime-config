#!/usr/bin/env python3
"""自然码自定义词库的本地网页管理页面。

运行:
    ./wordlist_gui.py
然后在浏览器访问 http://127.0.0.1:8765/ （默认自动打开）。

只依赖 Python 标准库，只监听本机 127.0.0.1。
"""

import argparse
import errno
import json
import os
import re
import subprocess
import sys
import webbrowser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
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


def parse_wordlist(text, default_weight):
    """返回 (entries_dict, skipped_count)。权重为 str 或 None。"""
    entries = {}
    skipped = 0
    for line in text.splitlines():
        raw = line.rstrip("\r\n")
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        if raw.strip() in ("---", "..."):
            continue
        parts = raw.split("\t")
        word = parts[0].strip()
        if not word or not CJK_RE.search(word) or not all(CJK_RE.match(ch) for ch in word):
            skipped += 1
            continue
        weight = None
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


SHARED_DATA_DIR = Path(os.environ.get("RIME_SHARED_DATA_DIR", "/usr/share/rime-data"))

# 导入目标词库：key -> (文件名, 缺失时使用的头部)
TARGETS = {
    "custom": ("zrm_pinyin.custom.dict.yaml", None),
    "private": (
        "zrm_pinyin.private.dict.yaml",
        '---\nname: zrm_pinyin.private\nversion: "1.0"\nsort: by_weight\n'
        "use_preset_vocabulary: true\n...\n\n",
    ),
    "user": (
        "zrm_pinyin.user.dict.yaml",
        '---\nname: zrm_pinyin.user\nversion: "2020.12.27"\nsort: by_weight\n'
        "use_preset_vocabulary: true\n...\n\n",
    ),
    "main": ("zrm_pinyin.dict.yaml", None),
}
TARGET_LABELS = {
    "custom": "自定义词库",
    "private": "私人词库",
    "user": "用户词库",
    "main": "主词库",
}

_DICT_WORDS_CACHE = {}


def iter_import_names(user_dir):
    """按 zrm_pinyin.extended.dict.yaml 的 import_tables 列出词库名。"""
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
                if s.startswith("-"):
                    name = s[1:].strip().strip("\"'")
                    if name and not name.startswith("#") and name not in names:
                        names.append(name)
                elif s and not s.startswith("#"):
                    break
    for extra in ("zrm_pinyin.custom", "zrm_pinyin.private", "zrm_pinyin.user"):
        if extra not in names:
            names.append(extra)
    return names


def active_dict_sources(user_dir):
    result = []
    for name in iter_import_names(user_dir):
        for base in (user_dir, SHARED_DATA_DIR):
            p = base / f"{name}.dict.yaml"
            if p.exists():
                result.append((name, p))
                break
    return result


def dict_words(path):
    """读取一个 .dict.yaml 的词条集合（缓存，按 mtime/size 失效）。"""
    st = path.stat()
    sig = (st.st_mtime_ns, st.st_size)
    cached = _DICT_WORDS_CACHE.get(path)
    if cached and cached[0] == sig:
        return cached[1]
    words = set()
    in_body = False
    with open(path, encoding="utf-8", errors="ignore") as f:
        for line in f:
            raw = line.rstrip("\r\n")
            if not in_body:
                if raw.strip() == "...":
                    in_body = True
                continue
            if not raw or raw.lstrip().startswith("#"):
                continue
            word = raw.split("\t", 1)[0].strip()
            if word:
                words.add(word)
    _DICT_WORDS_CACHE[path] = (sig, words)
    return words


def find_duplicates(user_dir, words, include_custom=True):
    """返回 {word: [来源词库名...]}，与当前生效的全部词库比较。"""
    remaining = set(words)
    found = {}
    if not remaining:
        return found
    for name, path in active_dict_sources(user_dir):
        if not include_custom and name == "zrm_pinyin.custom":
            continue
        if not remaining:
            break
        hits = remaining & dict_words(path)
        for w in hits:
            found.setdefault(w, []).append(name)
        remaining -= hits
    return found


def append_bare_words(path, words, header=None):
    """向已有词库文件追加裸词行（不重写原文件内容），返回追加条数。"""
    if not words:
        return 0
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(header or "", encoding="utf-8")
    need_nl = False
    with open(path, "rb") as f:
        f.seek(0, os.SEEK_END)
        if f.tell() > 0:
            f.seek(-1, os.SEEK_END)
            need_nl = f.read(1) != b"\n"
    with open(path, "a", encoding="utf-8") as f:
        if need_nl:
            f.write("\n")
        for word in words:
            f.write(word + "\n")
    return len(words)


def write_entries(path, entries):
    def sort_key(item):
        word, weight = item
        if weight is None:
            return (1, 0.0, word)
        try:
            return (0, -float(weight), word)
        except (TypeError, ValueError):
            return (1, 0.0, word)

    lines = [HEADER]
    for word, weight in sorted(entries.items(), key=sort_key):
        if weight is None or str(weight).strip() == "":
            lines.append(f"{word}\n")
        else:
            lines.append(f"{word}\t{weight}\n")
    path.write_text("".join(lines), encoding="utf-8")


def run_deploy(user_dir):
    try:
        proc = subprocess.run(
            ["rime_deployer", "--build", str(user_dir), "/usr/share/rime-data"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=180,
        )
        out = proc.stdout or ""
        tail = "\n".join(out.strip().splitlines()[-8:])
        return proc.returncode == 0, tail
    except Exception as e:  # noqa: BLE001
        return False, str(e)


def rebuild_dict_next(user_dir):
    builder = user_dir / "build_dict_next.py"
    if not builder.exists():
        return
    try:
        subprocess.run(
            [sys.executable, str(builder), "--user-dir", str(user_dir)],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=60,
        )
    except Exception:  # noqa: BLE001
        pass


HTML = r"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>自然码 · 自定义词库</title>
<style>
:root {
  color-scheme: light dark;
  --bg: #f6f7f9; --card: #ffffff; --text: #1c1f23; --muted: #6b7280;
  --border: #dfe3e8; --accent: #2563eb; --accent-text: #fff;
  --danger: #dc2626; --ok: #16a34a;
}
@media (prefers-color-scheme: dark) {
  :root { --bg: #111318; --card: #1a1d24; --text: #e5e7eb; --muted: #9ca3af;
    --border: #2b303a; --accent: #3b82f6; --danger: #f87171; --ok: #4ade80; }
}
* { box-sizing: border-box; }
body { margin: 0; padding: 24px; background: var(--bg); color: var(--text);
  font-family: system-ui, -apple-system, "Segoe UI", "Noto Sans SC", sans-serif; }
.wrap { max-width: 1000px; margin: 0 auto; }
h1 { font-size: 22px; margin: 0 0 4px; }
.sub { color: var(--muted); font-size: 13px; margin-bottom: 18px; }
.card { background: var(--card); border: 1px solid var(--border); border-radius: 12px;
  padding: 16px 18px; margin-bottom: 16px; }
.card h2 { font-size: 15px; margin: 0 0 12px; }
.row { display: flex; gap: 12px; flex-wrap: wrap; align-items: center; }
textarea, input[type=text], input[type=number], select { background: var(--bg); color: var(--text);
  border: 1px solid var(--border); border-radius: 8px; padding: 8px 10px; font: inherit; }
textarea { width: 100%; min-height: 130px; resize: vertical; font-family: ui-monospace, monospace; font-size: 13px; }
button { background: var(--accent); color: var(--accent-text); border: 0; border-radius: 8px;
  padding: 8px 14px; font: inherit; cursor: pointer; }
button.secondary { background: var(--bg); color: var(--text); border: 1px solid var(--border); }
button.danger { background: transparent; color: var(--danger); border: 1px solid var(--border); padding: 4px 8px; }
button:disabled { opacity: .55; cursor: default; }
.drop { border: 2px dashed var(--border); border-radius: 10px; padding: 22px; text-align: center;
  color: var(--muted); cursor: pointer; margin-bottom: 12px; }
.drop.over { border-color: var(--accent); color: var(--accent); }
table { width: 100%; border-collapse: collapse; font-size: 13px; }
th, td { padding: 7px 8px; border-bottom: 1px solid var(--border); text-align: left; }
th { color: var(--muted); font-weight: 600; position: sticky; top: 0; background: var(--card); }
tr:last-child td { border-bottom: 0; }
.tablebox { max-height: 420px; overflow: auto; border: 1px solid var(--border); border-radius: 8px; }
.pill { font-size: 12px; padding: 2px 8px; border-radius: 999px; background: var(--bg); color: var(--muted); }
.ok { color: var(--ok); }
.err { color: var(--danger); }
.log { font-family: ui-monospace, monospace; font-size: 12px; white-space: pre-wrap;
  background: var(--bg); border-radius: 8px; padding: 10px; margin-top: 10px; max-height: 160px; overflow: auto; display: none; }
.hidden { display: none !important; }
label.chk { display: inline-flex; gap: 6px; align-items: center; font-size: 13px; color: var(--muted); }
input[type=number] { width: 110px; }
.wsearch { min-width: 220px; flex: 1; }
.small { font-size: 12px; color: var(--muted); }
</style>
</head>
<body>
<div class="wrap">
  <h1>自然码 · 自定义词库</h1>
  <div class="sub" id="paths">读取中…</div>

  <div class="card">
    <h2>导入词表</h2>
    <div class="row" style="margin-bottom: 12px;">
      <label class="chk">导入目标：
        <select id="target">
          <option value="custom">自定义词库 zrm_pinyin.custom.dict.yaml</option>
          <option value="private">私人词库 zrm_pinyin.private.dict.yaml</option>
          <option value="user">用户词库 zrm_pinyin.user.dict.yaml</option>
          <option value="main">主词库 zrm_pinyin.dict.yaml</option>
        </select>
      </label>
      <span class="small">导入时会与当前生效词库（extended imports、私人词库、自定义词库）比对，重复字词自动跳过；非自定义词库仅追加裸词、忽略权重。</span>
    </div>
    <div class="drop" id="drop">把词表文件拖到这里，或点击选择文件（支持 .txt / .tsv / .dict.yaml）</div>
    <input type="file" id="file" multiple class="hidden" accept=".txt,.tsv,.yaml,.yml,text/plain">
    <textarea id="importText" placeholder="也可以直接粘贴：每行 词 或 词<TAB>权重&#10;例：&#10;绝绝子&#9;50000&#10;赛博朋克&#9;80000&#10;硬核"></textarea>
    <div class="row" style="margin-top: 12px;">
      <label class="chk">未提供时的默认权重 <input type="number" id="defWeight" value="10000" min="0" step="1000">（0 = 走预设词频）</label>
      <label class="chk"><input type="radio" name="mode" value="merge" checked> 合并追加</label>
      <label class="chk"><input type="radio" name="mode" value="replace"> 清空重建</label>
      <label class="chk"><input type="checkbox" id="autoDeploy" checked> 写入后自动部署</label>
    </div>
    <div class="row" style="margin-top: 12px;">
      <button id="previewBtn" class="secondary">解析预览</button>
      <button id="importBtn" disabled>确认导入</button>
      <span id="previewInfo" class="small"></span>
    </div>
    <div id="previewBox" class="tablebox hidden" style="margin-top: 12px;">
      <table><thead><tr><th>词</th><th>权重</th><th>状态</th></tr></thead><tbody id="previewBody"></tbody></table>
    </div>
  </div>

  <div class="card">
    <h2>当前自定义词库 <span class="pill" id="countPill">0 条</span></h2>
    <div class="row" style="margin-bottom: 12px;">
      <input type="text" id="search" class="wsearch" placeholder="搜索词…">
      <button id="saveBtn" class="secondary">保存修改</button>
      <button id="deployBtn" class="secondary">重新部署</button>
    </div>
    <div class="tablebox">
      <table><thead><tr><th style="width: 45%;">词</th><th style="width: 35%;">权重（留空=预设词频）</th><th></th></tr></thead>
      <tbody id="wordBody"></tbody></table>
    </div>
    <div class="small" id="listHint" style="margin-top: 8px;"></div>
  </div>

  <div class="log" id="log"></div>
</div>

<script>
const $ = id => document.getElementById(id);
let entries = [];      // [[word, weight|null], ...]
let previewEntries = null;
let pendingText = "";
const MAX_RENDER = 500;
const TARGET_LABELS = {custom: "自定义词库", private: "私人词库", user: "用户词库", main: "主词库"};

function showLog(msg, isErr) {
  const el = $("log");
  el.style.display = "block";
  el.className = "log" + (isErr ? " err" : "");
  el.textContent = msg;
}

async function api(path, opts) {
  const res = await fetch(path, Object.assign({headers: {"Content-Type": "application/json"}}, opts));
  if (!res.ok) throw new Error(await res.text());
  return await res.json();
}

async function loadState() {
  const d = await api("/api/entries");
  entries = d.entries || [];
  $("paths").textContent = "词库文件：" + d.path;
  renderList();
  if (d.extended_ok === false) {
    showLog("提醒：zrm_pinyin.extended.dict.yaml 中还没有 import_tables: zrm_pinyin.custom，导入后不会生效。", true);
  }
}

function renderList() {
  const q = $("search").value.trim();
  const tbody = $("wordBody");
  tbody.innerHTML = "";
  $("countPill").textContent = entries.length + " 条";
  let shown = 0, total = 0;
  entries.forEach(([word, weight], idx) => {
    if (q && !word.includes(q)) return;
    total++;
    if (shown >= MAX_RENDER) return;
    shown++;
    const tr = document.createElement("tr");
    const td1 = document.createElement("td");
    td1.textContent = word;
    const td2 = document.createElement("td");
    const inp = document.createElement("input");
    inp.type = "number";
    inp.step = "1000";
    inp.min = "0";
    inp.value = weight == null ? "" : weight;
    inp.placeholder = "预设";
    inp.addEventListener("input", () => {
      entries[idx][1] = inp.value.trim() === "" ? null : inp.value.trim();
    });
    td2.appendChild(inp);
    const td3 = document.createElement("td");
    const del = document.createElement("button");
    del.className = "danger";
    del.textContent = "删除";
    del.addEventListener("click", () => {
      entries.splice(idx, 1);
      renderList();
    });
    td3.appendChild(del);
    tr.append(td1, td2, td3);
    tbody.appendChild(tr);
  });
  $("listHint").textContent = total > MAX_RENDER
    ? `共匹配 ${total} 条，仅显示前 ${MAX_RENDER} 条，可用搜索缩小范围。`
    : (q ? `匹配 ${total} 条。` : "可直接修改权重或删除词条，然后点「保存修改」。");
}

async function parsePreview() {
  const text = $("importText").value;
  if (!text.trim()) { showLog("请先拖入文件或粘贴词表。", true); return; }
  const defW = parseInt($("defWeight").value || "0", 10);
  const target = $("target").value;
  const mode = document.querySelector('input[name=mode]:checked').value;
  const d = await api("/api/preview", {
    method: "POST",
    body: JSON.stringify({text, default_weight: defW > 0 ? defW : null, target, mode})
  });
  previewEntries = d.entries || [];
  pendingText = text;
  const newCount = d.new_count ?? previewEntries.filter(e => e.status === "new").length;
  $("previewInfo").textContent = `有效 ${d.valid} 条：可导入 ${newCount} 条，重复已存在 ${d.duplicates ?? 0} 条（自动跳过），格式跳过 ${d.skipped} 条`;
  const tbody = $("previewBody");
  tbody.innerHTML = "";
  previewEntries.slice(0, 200).forEach(e => {
    const tr = document.createElement("tr");
    const td1 = document.createElement("td"); td1.textContent = e.word;
    const td2 = document.createElement("td"); td2.textContent = e.weight == null ? "预设词频" : e.weight;
    const td3 = document.createElement("td");
    if (e.status === "duplicate") {
      td3.textContent = "已存在" + (e.sources && e.sources.length ? "：" + e.sources.join("、") : "");
    } else {
      td3.textContent = "新增";
      td3.className = "ok";
    }
    tr.append(td1, td2, td3);
    tbody.appendChild(tr);
  });
  $("previewBox").classList.remove("hidden");
  $("importBtn").disabled = newCount === 0;
  if (previewEntries.length > 200) {
    $("previewInfo").textContent += `（预览仅显示前 200 条）`;
  }
}

async function doImport() {
  if (!pendingText.trim() || !previewEntries) return;
  const defW = parseInt($("defWeight").value || "0", 10);
  const target = $("target").value;
  const mode = target === "custom" ? document.querySelector('input[name=mode]:checked').value : "merge";
  $("importBtn").disabled = true;
  try {
    const d = await api("/api/import", {
      method: "POST",
      body: JSON.stringify({text: pendingText, default_weight: defW > 0 ? defW : null, target, mode})
    });
    const label = TARGET_LABELS[d.target] || d.target;
    showLog(`导入到${label}完成：新增 ${d.added}，跳过重复 ${d.duplicates}，格式跳过 ${d.skipped}，目标词库共 ${d.total} 条。`);
    $("importText").value = "";
    $("previewBox").classList.add("hidden");
    $("previewInfo").textContent = "";
    previewEntries = null;
    await loadState();
    if ($("autoDeploy").checked) await doDeploy();
  } catch (e) {
    showLog("导入失败：" + e, true);
  } finally {
    $("importBtn").disabled = !previewEntries;
  }
}

async function doSave() {
  try {
    const d = await api("/api/save", {
      method: "POST",
      body: JSON.stringify({entries})
    });
    showLog(`已保存 ${d.saved} 条。`);
    await loadState();
    if ($("autoDeploy").checked) await doDeploy();
  } catch (e) {
    showLog("保存失败：" + e, true);
  }
}

async function doDeploy() {
  $("deployBtn").disabled = true;
  showLog("正在重新部署 Rime（约需几秒）…");
  try {
    const d = await api("/api/deploy", {method: "POST", body: "{}"});
    showLog((d.ok ? "部署成功" : "部署失败") + "：\n" + (d.output || ""));
  } catch (e) {
    showLog("部署失败：" + e, true);
  } finally {
    $("deployBtn").disabled = false;
  }
}

function readFiles(files) {
  const arr = Array.from(files);
  Promise.all(arr.map(f => f.text())).then(texts => {
    const cur = $("importText").value;
    $("importText").value = (cur ? cur.replace(/\s+$/, "") + "\n" : "") + texts.join("\n");
    previewEntries = null;
    $("importBtn").disabled = true;
    showLog(`已读入 ${arr.length} 个文件，点击「解析预览」确认。`);
  });
}

$("drop").addEventListener("click", () => $("file").click());
$("file").addEventListener("change", e => { readFiles(e.target.files); e.target.value = ""; });
["dragenter", "dragover"].forEach(ev => $("drop").addEventListener(ev, e => {
  e.preventDefault(); $("drop").classList.add("over");
}));
["dragleave", "drop"].forEach(ev => $("drop").addEventListener(ev, e => {
  e.preventDefault(); $("drop").classList.remove("over");
}));
$("drop").addEventListener("drop", e => readFiles(e.dataTransfer.files));
$("importText").addEventListener("input", () => {
  previewEntries = null; $("importBtn").disabled = true;
});
$("previewBtn").addEventListener("click", () => parsePreview().catch(e => showLog(String(e), true)));
$("target").addEventListener("change", () => {
  const isCustom = $("target").value === "custom";
  document.querySelector('input[name=mode][value=replace]').disabled = !isCustom;
  if (!isCustom) document.querySelector('input[name=mode][value=merge]').checked = true;
  previewEntries = null;
  $("importBtn").disabled = true;
});
document.querySelectorAll('input[name=mode]').forEach(el => el.addEventListener("change", () => {
  previewEntries = null;
  $("importBtn").disabled = true;
}));
$("importBtn").addEventListener("click", doImport);
$("saveBtn").addEventListener("click", doSave);
$("deployBtn").addEventListener("click", doDeploy);
$("search").addEventListener("input", renderList);

loadState().catch(e => showLog("加载失败：" + e, true));
</script>
</body>
</html>
"""


class Handler(BaseHTTPRequestHandler):
    user_dir: Path

    def log_message(self, fmt, *args):
        pass

    @property
    def dict_path(self):
        return self.user_dir / "zrm_pinyin.custom.dict.yaml"

    def _send_json(self, obj, code=200):
        data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _send_html(self):
        data = HTML.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _read_json(self):
        length = int(self.headers.get("Content-Length", "0") or 0)
        if length <= 0:
            return {}
        return json.loads(self.rfile.read(length).decode("utf-8"))

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path in ("/", "/index.html"):
            self._send_html()
            return
        if path == "/api/entries":
            entries = load_existing(self.dict_path)
            ext = self.user_dir / "zrm_pinyin.extended.dict.yaml"
            extended_ok = True
            if ext.exists():
                extended_ok = "zrm_pinyin.custom" in ext.read_text(encoding="utf-8", errors="ignore")
            data = [[w, v] for w, v in sorted(
                entries.items(), key=lambda x: (x[1] is None, -float(x[1]) if x[1] else 0, x[0]))]
            self._send_json({
                "entries": data,
                "path": str(self.dict_path),
                "extended_ok": extended_ok,
            })
            return
        self.send_error(404)

    def do_POST(self):
        path = self.path.split("?", 1)[0]
        try:
            body = self._read_json()
        except Exception as e:  # noqa: BLE001
            self._send_json({"error": f"请求格式错误: {e}"}, 400)
            return

        if path == "/api/preview":
            text = body.get("text", "")
            def_w = body.get("default_weight")
            target = body.get("target", "custom")
            if target not in TARGETS:
                target = "custom"
            mode = body.get("mode", "merge")
            parsed, skipped = parse_wordlist(text, def_w)
            include_custom = not (target == "custom" and mode == "replace")
            dups = find_duplicates(self.user_dir, parsed.keys(), include_custom=include_custom)
            entries = []
            for word, weight in parsed.items():
                sources = dups.get(word)
                entries.append({
                    "word": word,
                    "weight": weight,
                    "status": "duplicate" if sources else "new",
                    "sources": sources or [],
                })
            new_count = sum(1 for e in entries if e["status"] == "new")
            self._send_json({
                "entries": entries,
                "valid": len(parsed),
                "new_count": new_count,
                "duplicates": len(dups),
                "skipped": skipped,
                "target": target,
            })
            return

        if path == "/api/import":
            text = body.get("text", "")
            def_w = body.get("default_weight")
            target = body.get("target", "custom")
            if target not in TARGETS:
                target = "custom"
            mode = body.get("mode", "merge") if target == "custom" else "merge"
            parsed, skipped = parse_wordlist(text, def_w)
            include_custom = not (target == "custom" and mode == "replace")
            dups = find_duplicates(self.user_dir, parsed.keys(), include_custom=include_custom)
            new_items = [(w, wt) for w, wt in parsed.items() if w not in dups]
            duplicate_count = len(parsed) - len(new_items)
            filename, header = TARGETS[target]
            target_path = self.user_dir / filename
            if target == "custom":
                existing = {} if mode == "replace" else load_existing(target_path)
                for word, weight in new_items:
                    existing[word] = weight
                write_entries(target_path, existing)
                added = len(new_items)
                total = len(existing)
            else:
                # 其他词库：追加裸词，保留原文件内容与顺序
                added = append_bare_words(target_path, [w for w, _ in new_items], header)
                total = len(load_existing(target_path))
            rebuild_dict_next(self.user_dir)
            self._send_json({
                "added": added,
                "duplicates": duplicate_count,
                "skipped": skipped,
                "total": total,
                "target": target,
            })
            return

        if path == "/api/save":
            raw_entries = body.get("entries", [])
            entries = {}
            for item in raw_entries:
                if not isinstance(item, (list, tuple)) or len(item) < 1:
                    continue
                word = str(item[0]).strip()
                if not word or not all(CJK_RE.match(ch) for ch in word):
                    continue
                weight = item[1] if len(item) > 1 else None
                if weight is not None:
                    weight = str(weight).strip()
                    if weight == "":
                        weight = None
                    elif not NUM_RE.match(weight):
                        continue
                entries[word] = weight
            write_entries(self.dict_path, entries)
            rebuild_dict_next(self.user_dir)
            self._send_json({"saved": len(entries)})
            return

        if path == "/api/deploy":
            ok, output = run_deploy(self.user_dir)
            self._send_json({"ok": ok, "output": output})
            return

        self.send_error(404)


def open_browser(url):
    """尝试打开浏览器；成功返回 True，失败返回 False。"""
    try:
        if webbrowser.open(url):
            return True
    except Exception:  # noqa: BLE001
        pass
    for cmd in (["xdg-open", url], ["gio", "open", url]):
        try:
            subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            return True
        except Exception:  # noqa: BLE001
            continue
    return False


def main():
    ap = argparse.ArgumentParser(description="自然码自定义词库网页管理")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--no-open", action="store_true", help="不自动打开浏览器")
    ap.add_argument("--user-dir", default=None, help="Rime 用户目录（默认脚本所在目录）")
    args = ap.parse_args()

    script_dir = Path(__file__).resolve().parent
    user_dir = Path(args.user_dir).expanduser().resolve() if args.user_dir else script_dir
    Handler.user_dir = user_dir

    port = args.port
    server = None
    for _ in range(20):
        try:
            server = ThreadingHTTPServer((args.host, port), Handler)
            break
        except OSError as e:
            if e.errno == errno.EADDRINUSE:
                port += 1
                continue
            print(f"无法监听 {args.host}:{port}：{e}", file=sys.stderr, flush=True)
            return 1
    if server is None:
        print(f"端口 {args.port}~{port} 都被占用，无法启动。", file=sys.stderr, flush=True)
        return 1
    if port != args.port:
        print(f"端口 {args.port} 被占用，改用 {port}。", flush=True)

    url = f"http://{args.host}:{port}/"
    print(f"自然码自定义词库管理：{url}", flush=True)
    print(f"词库文件：{user_dir / 'zrm_pinyin.custom.dict.yaml'}", flush=True)
    print("按 Ctrl+C 退出。", flush=True)
    if not args.no_open:
        if not open_browser(url):
            print("未能自动打开浏览器，请手动在浏览器访问上面的 URL。", flush=True)
        else:
            print("已请求打开浏览器；若页面无法访问，请检查系统代理是否绕过 localhost/127.0.0.1。", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
