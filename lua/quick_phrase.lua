-- 快捷自造词：
-- 输入候选时按 Ctrl+Alt+E，把当前选中的候选词加入 quick_phrases.tsv
-- （自动按单字自然码拼出编码），并直接上屏该词。
-- 删除自造词沿用 Rime 原生键位：Shift+Delete / Ctrl+K（emacs 绑定）。
-- 之后输入对应编码即可再次打出该词，不需要重新编译整个词库。

local M = {}

local db = require('db')

local words = {}       -- code -> { word1, word2, ... }
local loaded = false
local last_commit = nil  -- { text, code, ts } 最近一次正常上屏的中文词
local commit_conn = nil

local function split(str, sep)
    local t = {}
    for part in string.gmatch(str, "([^" .. sep .. "]+)") do
        t[#t + 1] = part
    end
    return t
end

local function load(env)
    if loaded then return end
    loaded = true
    words = {}
    local path = rime_api.get_user_data_dir() .. "/quick_phrases.tsv"
    local f = io.open(path, "r")
    if not f then return end
    for line in f:lines() do
        local code, word = line:match("^([^\t]+)\t(.+)$")
        if code and word and code ~= "" and word ~= "" then
            words[code] = words[code] or {}
            table.insert(words[code], word)
        end
    end
    f:close()
end

local function save_word(env, code, word)
    local path = rime_api.get_user_data_dir() .. "/quick_phrases.tsv"
    local f = io.open(path, "a")
    if not f then return false end
    f:write(code, "\t", word, "\n")
    f:close()
    words[code] = words[code] or {}
    for _, w in ipairs(words[code]) do
        if w == word then return true end
    end
    table.insert(words[code], word)
    return true
end

local function has_word(env, word)
    load(env)
    for _, list in pairs(words) do
        for _, w in ipairs(list) do
            if w == word then return true end
        end
    end
    return false
end

local function remove_word(env, word)
    load(env)
    local path = rime_api.get_user_data_dir() .. "/quick_phrases.tsv"
    local f = io.open(path, "r")
    if not f then return false end
    local kept = {}
    local removed = false
    for line in f:lines() do
        local code, w = line:match("^([^\t]+)\t(.+)$")
        if code and w == word then
            removed = true
        else
            kept[#kept + 1] = line
        end
    end
    f:close()
    if not removed then return false end
    local tmp = path .. ".tmp"
    local out = io.open(tmp, "w")
    if not out then return false end
    for _, line in ipairs(kept) do out:write(line, "\n") end
    out:close()
    os.rename(tmp, path)
    -- 重载内存映射
    words = {}
    loaded = true
    for _, line in ipairs(kept) do
        local code, w = line:match("^([^\t]+)\t(.+)$")
        if code and w and code ~= "" then
            words[code] = words[code] or {}
            table.insert(words[code], w)
        end
    end
    return true
end

local function has_cjk(text)
    for _, cp in utf8.codes(text) do
        if (cp >= 0x3400 and cp <= 0x4DBF)
            or (cp >= 0x4E00 and cp <= 0x9FFF)
            or (cp >= 0xF900 and cp <= 0xFAFF) then
            return true
        end
    end
    return false
end

local function code_of_char(ch)
    local ok, code_str = pcall(function()
        return db.openLookup("zrm_pinyin.extended"):lookup(ch)
    end)
    if not ok or not code_str or code_str == "" then return nil end
    local first = code_str:match("^(%S+)")
    if not first then return nil end
    return first:match("^([^;]+)") or first
end

local function encode_word(word)
    local code = {}
    for _, cp in utf8.codes(word) do
        local ch = utf8.char(cp)
        local c = code_of_char(ch)
        if not c then return nil end
        code[#code + 1] = c
    end
    if #code == 0 then return nil end
    return table.concat(code)
end

local translator = {}

function translator.init(env)
    load(env)
end

function translator.func(input, seg, env)
    load(env)
    local norm = (input or ""):gsub("[^A-Za-z]", ""):lower()
    if norm == "" then return end

    local exact = {}
    local prefixed = {}
    for code, list in pairs(words) do
        if code == norm then
            for _, word in ipairs(list) do
                exact[#exact + 1] = word
            end
        elseif #norm >= 2 and code:sub(1, #norm) == norm then
            for _, word in ipairs(list) do
                prefixed[#prefixed + 1] = { word = word, code = code }
            end
        end
    end
    for _, word in ipairs(exact) do
        yield(Candidate("quick_phrase", seg.start, seg._end, word, ""))
    end
    table.sort(prefixed, function(a, b)
        if #a.code == #b.code then return a.word < b.word end
        return #a.code < #b.code
    end)
    for _, item in ipairs(prefixed) do
        yield(Candidate("quick_phrase", seg.start, seg._end, item.word,
            "~" .. item.code:sub(#norm + 1)))
    end
end

function translator.fini(env)
end

local processor = {}

function processor.init(env)
    load(env)
    -- 记住最近一次正常上屏的中文词，便于上屏后按 Ctrl+Alt+E 补加
    local ctx = env.engine.context
    if commit_conn then
        commit_conn:disconnect()
    end
    commit_conn = ctx.commit_notifier:connect(function(c)
        local text = c:get_commit_text()
        if not text or utf8.len(text) < 2 or not has_cjk(text) then
            return
        end
        local input = c.input
        if not input or input == "" then
            return
        end
        local code = input:gsub("[^A-Za-z]", ""):lower()
        if code ~= "" then
            last_commit = { text = text, code = code, ts = os.time() }
        end
    end)
end

function processor.func(key, env)
    if key:release() then return 2 end
    local kc = key.keycode
    -- 原生删除键位：Shift+Delete，或 emacs 绑定 Ctrl+K
    local is_del = (key:shift() and not key:ctrl() and not key:alt() and not key:super()
            and kc == 0xffff)
        or (key:ctrl() and not key:alt() and not key:shift() and not key:super()
            and (kc == 0x6b or kc == 0x4b))
    -- 添加键位：Ctrl+Alt+E
    local is_add = key:ctrl() and key:alt() and not key:shift() and not key:super()
        and (kc == 0x65 or kc == 0x45)
    if not is_add and not is_del then
        return 2
    end
    local ctx = env.engine.context
    local composing = (ctx.input ~= "" and ctx:has_menu())
    local cand = composing and ctx:get_selected_candidate() or nil
    if not composing then
        -- 刚上屏完也可以补加：Ctrl+Alt+E 对最近上屏的中文词生效
        if is_add and last_commit and (os.time() - last_commit.ts) <= 10 then
            save_word(env, last_commit.code, last_commit.text)
            last_commit = nil
            return 1 -- kAccepted
        end
        return 2
    end
    if not cand then return 2 end
    local text = cand.text
    if not text or utf8.len(text) < 2 or not has_cjk(text) then
        return 2
    end
    if is_del then
        if not has_word(env, text) then return 2 end
        if not remove_word(env, text) then return 2 end
        pcall(function() ctx:refresh_non_confirmed_composition() end)
        return 1 -- kAccepted
    end
    local code = nil
    local comp = ctx.composition
    if comp and not comp:empty() then
        local seg = comp:back()
        if seg and seg.start == 0 and seg._end == #ctx.input then
            -- 候选覆盖整个当前输入时，直接用用户实际输入的编码，
            -- 避免多音字反向查表取到低权重读音。
            code = ctx.input:gsub("[^A-Za-z]", ""):lower()
        end
    end
    if not code or code == "" then
        code = encode_word(text)
    end
    if not code or code == "" then
        return 2
    end
    save_word(env, code, text)
    env.engine:commit_text(text)
    ctx:clear()
    return 1 -- kAccepted
end

function processor.fini(env)
    if commit_conn then
        commit_conn:disconnect()
        commit_conn = nil
    end
end

M.translator = translator
M.processor = processor
return M
