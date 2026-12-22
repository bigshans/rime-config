-- 自造词分两级：
--   1) 临时词：新造词先进入 /dev/shm/rime-temp-phrases.tsv，标〔临时〕；
--      每次选中使用计数 +1；达到阈值（默认 3，可配 auto_phrase/promote_threshold）
--      自动升级写入 Rime 用户词典 zrm_auto.userdb，并从临时表移除。
--      临时表在 fcitx5 进程重启后清空。
--   2) 自动造词（持久）：升级后的词进入 zrm_auto.userdb（LevelDB），即时生效、持久化；
--      写入前用 zrm_words.bloom 检查词库是否已有该词，已有则跳过，不重复收录。
-- 自动收集条件：候选 type==sentence（2~4 字）或 assembled（phrase 但辅助码数<字数）；
--   或连续手选单字拼接累计 2~4 字。
-- 手动操作：
--   Ctrl+Alt+Q：把当前候选/刚上屏词加入临时词
--   Ctrl+Alt+E：把当前候选/刚上屏词写入私人词库 zrm_pinyin.private.dict.yaml（持久），后台重编并热重载
--   /lsc、/lsq、/lsd：列出升级/清空临时词、删除单个临时词

local M = {}

local db = require('db')

local last_commit = nil
local last_input = ""
local commit_conn = nil
-- 上屏后紧接着退格删除（应用删掉刚上屏的字）：回滚这次上屏造成的临时词/拼接副作用
local undo = nil
local UNDO_WINDOW = 10 -- 秒
-- 连续上屏拼接（手选组词）：每次上屏的中文部分依次拼起来，最多 4 字
local recent = { text = "", code = "", chars = 0, parts = 0, sentence_ok = false, saved = nil, aux = {}, aux_ok = true }
local AUTO_MIN_LEN = 2
local PROMOTE_THRESHOLD_DEFAULT = 3

local function reset_recent()
    recent.text, recent.code, recent.chars, recent.parts = "", "", 0, 0
    recent.sentence_ok, recent.saved = false, nil
    recent.aux, recent.aux_ok = {}, true
    recent.temp_word = nil
end

local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

local function write_file(path, data)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(data)
    f:close()
    return true
end

local function pick_temp_dir()
    local probe = "/dev/shm/.rime-temp-probe"
    local f = io.open(probe, "w")
    if f then
        f:close()
        os.remove(probe)
        return "/dev/shm"
    end
    return "/tmp"
end

local TEMP_DIR = os.getenv("RIME_TEMP_PHRASE_DIR") or pick_temp_dir()
local TEMP_PATH = TEMP_DIR .. "/rime-temp-phrases.tsv"
local TEMP_MARK = TEMP_DIR .. "/rime-temp-phrases.start"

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

local function norm_code(s)
    -- 去掉每个音节后面的辅助码（`;` + 1~2 个字母），只留主码字母
    s = (s or ""):gsub(";%a?%a?", "")
    return s:gsub("[^A-Za-z]", ""):lower()
end

-- ===== 编码兜底：按字反查主码 =====
-- 联想上屏/整词上屏等场景拿不到真实输入串，编码会缺失或错位（如 鱼鱼 记成 yuu），
-- 反查词库给每个字补一个 2 字母双拼主码，保证编码长度始终是 2×字数。
local char_main_cache = {}
local function char_main_codes(ch)
    local cached = char_main_cache[ch]
    if cached then return cached end
    local list = {}
    pcall(function()
        local code_str = db.openLookup("zrm_pinyin.extended"):lookup(ch)
        if code_str and code_str ~= "" then
            for tok in code_str:gmatch("%S+") do
                local main = tok:match("^([a-z]+)")
                if main and #main == 2 and list[#list + 1] ~= main then
                    list[#list + 1] = main
                end
            end
        end
    end)
    char_main_cache[ch] = list
    return list
end

-- 根据词反查编码；hint 已知时优先取与 hint 对应位置一致的主码
local function derive_code(word, hint)
    local chars = {}
    for _, cp in utf8.codes(word) do
        chars[#chars + 1] = utf8.char(cp)
    end
    if #chars < 1 then return nil end
    local out = {}
    for i, ch in ipairs(chars) do
        local h = hint and hint:sub(2 * i - 1, 2 * i) or ""
        if #h ~= 2 then h = nil end
        local list = char_main_codes(ch)
        local picked = nil
        if h then
            for _, m in ipairs(list) do
                if m == h then picked = m break end
            end
        end
        if not picked then picked = list[1] end
        if not picked then return nil end
        out[#out + 1] = picked
    end
    return table.concat(out)
end

-- 规范化编码：不是「每字 2 字母」就按字反查修正（修不好则保留原样）
local function sanitize_code(code, word)
    code = norm_code(code)
    local n = utf8.len(word or "") or 0
    if n < 1 then return code end
    if #code == 2 * n then return code end
    local derived = derive_code(word, code)
    if derived and #derived == 2 * n then return derived end
    return code
end

-- 从候选 comment（形如 ";dw,pg"）提取逐字辅助码列表；个数需与字数一致，否则视为未知
local function candidate_aux_list(sel, text)
    local comment = (sel and sel.comment) or ""
    if comment:sub(1, 1) ~= ";" then return nil end
    local list = {}
    for part in comment:sub(2):gmatch("[^,]+") do
        list[#list + 1] = part
    end
    local len = utf8.len(text) or 0
    if #list ~= len or #list == 0 then return nil end
    return list
end

local function aux_list_to_str(list)
    if not list or #list == 0 then return nil end
    return table.concat(list, ",")
end

local function parse_aux_str(s)
    if not s or s == "" then return nil end
    local list = {}
    for part in s:gmatch("[^,]+") do list[#list + 1] = part end
    return list
end

local function hint_count(comment)
    if not comment or comment:sub(1, 1) ~= ";" then return 0 end
    local body = comment:sub(2)
    if body == "" then return 0 end
    local n = 1
    for _ in body:gmatch(",") do n = n + 1 end
    return n
end

-- ===== 临时词表：code \t word \t aux \t count =====
local function parse_temp_line(line)
    local fields = {}
    for part in (line .. "\t"):gmatch("([^\t]*)\t") do
        fields[#fields + 1] = part
    end
    -- fields: code, word, aux, count
    local code = fields[1] or ""
    local word = fields[2] or ""
    if code == "" or word == "" then return nil end
    local aux = fields[3]
    if aux == "" then aux = nil end
    local count = tonumber(fields[4] or "") or 1
    if count < 1 then count = 1 end
    -- 旧数据里的畸形编码（长度不等于 2×字数）读入时自动修正
    return { code = sanitize_code(code, word), word = word, aux = aux, count = count }
end

local function load_temp()
    local list = {}
    local data = read_file(TEMP_PATH)
    if not data then return list end
    for line in data:gmatch("[^\n]+") do
        local e = parse_temp_line(line)
        if e then list[#list + 1] = e end
    end
    return list
end

local function save_temp_list(list)
    local lines = {}
    for _, e in ipairs(list) do
        lines[#lines + 1] = string.format("%s\t%s\t%s\t%d", e.code, e.word, e.aux or "", e.count or 1)
    end
    write_file(TEMP_PATH, #lines > 0 and (table.concat(lines, "\n") .. "\n") or "")
end

local function temp_word_list()
    local seen, list = {}, {}
    for _, e in ipairs(load_temp()) do
        if not seen[e.word] then
            seen[e.word] = true
            list[#list + 1] = e
        end
    end
    return list
end

local function temp_find(word)
    for _, e in ipairs(load_temp()) do
        if e.word == word then return e end
    end
end

local function temp_remove_word(word)
    local list = load_temp()
    local out = {}
    for _, e in ipairs(list) do
        if e.word ~= word then out[#out + 1] = e end
    end
    save_temp_list(out)
end

local function clear_temp_words()
    local n = #temp_word_list()
    save_temp_list({})
    reset_recent()
    return n
end

local function temp_add_or_inc(code, word, aux, delta)
    code = sanitize_code(code, word)
    if code == "" then return "nocode" end
    local list = load_temp()
    local found = nil
    for _, e in ipairs(list) do
        if e.word == word and e.code == code then
            found = e
            break
        end
    end
    if found then
        if delta and delta > 0 then
            found.count = (found.count or 1) + delta
            if aux and aux ~= "" then found.aux = aux end
            save_temp_list(list)
            return "inc"
        end
        return "exists"
    end
    if aux and type(aux) == "table" then aux = table.concat(aux, ",") end
    list[#list + 1] = { code = code, word = word, aux = aux, count = (delta and delta > 0) and delta or 1 }
    save_temp_list(list)
    return "added"
end

local function temp_set_count(word, count)
    local list = load_temp()
    for _, e in ipairs(list) do
        if e.word == word then
            e.count = count
            save_temp_list(list)
            return true
        end
    end
    return false
end

-- 回滚一次计数 +1；计数降到 0 及以下时删除该临时词
local function temp_undo_inc(word)
    if not word then return end
    local list = load_temp()
    local out = {}
    local changed = false
    for _, e in ipairs(list) do
        if e.word == word then
            changed = true
            local c = (e.count or 1) - 1
            if c > 0 then
                e.count = c
                out[#out + 1] = e
            end
        else
            out[#out + 1] = e
        end
    end
    if changed then save_temp_list(out) end
end

local function reset_temp_if_new_process()
    -- 只允许 fcitx5 进程做清理：避免离线脚本/测试用 librime 临时启动时误清空 /dev/shm 里的临时词
    local comm = read_file("/proc/self/comm")
    if not comm or not comm:find("fcitx5", 1, true) then return end
    local data = read_file("/proc/self/stat")
    if not data then return end
    local pid = data:match("^(%d+)")
    local idx = data:match(".*%)%s()")
    local token = nil
    if idx then
        local n = 0
        for tok in data:sub(idx):gmatch("%S+") do
            n = n + 1
            if n == 20 then token = (pid or "") .. ":" .. tok break end
        end
    end
    if not token then return end
    if read_file(TEMP_MARK) ~= token then
        write_file(TEMP_MARK, token)
        save_temp_list({})
    end
end

local function sh_quote(s)
    return "'" .. tostring(s):gsub("'", function() return "'\\''" end) .. "'"
end

local function notify(msg)
    msg = tostring(msg):gsub("[%c]+", " ")
    os.execute("notify-send -a fcitx5 -t 1500 " .. sh_quote("Rime 自造词")
        .. " " .. sh_quote(msg) .. " >/dev/null 2>&1 &")
end

-- ===== 私人词库（zrm_pinyin.private.dict.yaml）=====
-- 供 Ctrl+Alt+E 手动加入：写入文本词库后触发后台重编并热重载
local function private_dict_path()
    return rime_api.get_user_data_dir() .. "/zrm_pinyin.private.dict.yaml"
end

local function word_in_private_dict(word)
    local f = io.open(private_dict_path(), "r")
    if not f then return false end
    local found = false
    for line in f:lines() do
        local w = line:match("^([^\t]+)")
        if w == word then
            found = true
            break
        end
    end
    f:close()
    return found
end

local function append_private_word(word)
    if word_in_private_dict(word) then return false end
    local path = private_dict_path()
    local needs_nl = false
    local f = io.open(path, "r")
    if f then
        local data = f:read("*a")
        f:close()
        needs_nl = #data > 0 and data:sub(-1) ~= "\n"
    end
    local out = io.open(path, "a")
    if not out then return false end
    if needs_nl then out:write("\n") end
    out:write(word, "\n")
    out:close()
    return true
end

local function trigger_hot_reload()
    local script = rime_api.get_user_data_dir() .. "/hot-reload.sh"
    os.execute("nohup '" .. script .. "' >/dev/null 2>&1 &")
end

-- ===== 词库存在性 Bloom 过滤器 =====
local bloom_data = nil
local bloom_loaded = false
local BLOOM_HASHES = 3

local function load_bloom()
    if bloom_loaded then return end
    bloom_loaded = true
    local path = rime_api.get_user_data_dir() .. "/zrm_words.bloom"
    local f = io.open(path, "rb")
    if not f then return end
    local data = f:read("*a")
    f:close()
    if data and #data > 0 then bloom_data = data end
end

local function word_hash1(word)
    local h = 2166136261
    for i = 1, #word do
        h = ((h ~ word:byte(i)) * 16777619) % 4294967296
    end
    return h
end

local function word_hash2(word)
    local h = 5381
    for i = 1, #word do
        h = ((h * 33) ~ word:byte(i)) % 4294967296
    end
    return h
end

local function word_in_dict_bloom(word)
    load_bloom()
    if not bloom_data then return false end
    local bits = #bloom_data * 8
    local h1, h2 = word_hash1(word), word_hash2(word)
    for i = 0, BLOOM_HASHES - 1 do
        local idx = (h1 + i * h2) % bits
        local byte_idx = math.floor(idx / 8) + 1
        local b = bloom_data:byte(byte_idx)
        if not b then return false end
        local bit = idx % 8
        if math.floor(b / (2 ^ bit)) % 2 == 0 then return false end
    end
    return true
end

-- ===== 无感造词（持久用户词典 zrm_auto.userdb） =====
-- 词库编码形如「nj;tl rf;pd」：每字 2 字母双拼主码 + 分号 + 2 字母辅助码
local function build_dict_code(code_letters, word, aux)
    local chars = {}
    for _, cp in utf8.codes(word) do
        chars[#chars + 1] = utf8.char(cp)
    end
    local n = #chars
    if n < 2 or #code_letters ~= 2 * n then return nil end
    local parts = {}
    for i = 1, n do
        local main = code_letters:sub(2 * i - 1, 2 * i)
        local a = aux and aux[i]
        local syll = nil
        if a and a ~= "" then
            syll = main .. ";" .. a
        else
            pcall(function()
                local code_str = db.openLookup("zrm_pinyin.extended"):lookup(chars[i])
                if code_str and code_str ~= "" then
                    for tok in code_str:gmatch("%S+") do
                        local pm = tok:match("^([a-z]+);")
                        if pm == main then syll = tok break end
                    end
                    if not syll then syll = code_str:match("%S+") end
                end
            end)
        end
        if not syll or syll == "" then return nil end
        parts[#parts + 1] = syll
    end
    return table.concat(parts, " ")
end

local function user_dict_put(memory, text, code)
    if not memory or not text or not code or code == "" then return false end
    local ok, res = pcall(function()
        local e = DictEntry()
        e.text = text
        e.weight = 1
        e.custom_code = code
        return memory:update_userdict(e, 1, "")
    end)
    return ok and res == true
end

-- 升级到无感造词：词库没有才写入 zrm_auto.userdb（即时生效、持久）
-- 返回 "exists"（词库已有）、"ok"（已写入 zrm_auto）、"fail"
local function promote_word(env, word, code_letters, aux)
    if not word or word == "" then return "fail" end
    if word_in_dict_bloom(word) then return "exists" end
    local aux_list = nil
    if type(aux) == "string" and aux ~= "" then
        aux_list = parse_aux_str(aux)
    elseif type(aux) == "table" then
        aux_list = aux
    end
    local dict_code = build_dict_code(code_letters or "", word, aux_list)
    if dict_code and env.user_dict and user_dict_put(env.user_dict, word, dict_code) then
        return "ok"
    end
    return "fail"
end

-- 回滚升级：把刚写入 zrm_auto 的词标记为删除（userdb 里 commits<0 即删除）
local function demote_word(env, word, code_letters, aux)
    if not env or not env.user_dict or not word or word == "" then return false end
    local aux_list = nil
    if type(aux) == "string" and aux ~= "" then
        aux_list = parse_aux_str(aux)
    elseif type(aux) == "table" then
        aux_list = aux
    end
    local dict_code = build_dict_code(code_letters or "", word, aux_list)
    if not dict_code then return false end
    local ok, res = pcall(function()
        local e = DictEntry()
        e.text = word
        e.weight = 1
        e.custom_code = dict_code
        return env.user_dict:update_userdict(e, -1, "")
    end)
    return ok and res == true
end

local function promote_threshold(config)
    local ok, v = pcall(function() return config:get_int("auto_phrase/promote_threshold") end)
    if ok and type(v) == "number" and v >= 1 then return math.floor(v) end
    return PROMOTE_THRESHOLD_DEFAULT
end

-- 退格删除刚上屏的字：回滚临时词计数/收录/升级与连续拼接
local function rollback_last_commit(env)
    local u = undo
    undo = nil
    if not u then return end
    reset_recent()
    last_commit = nil
    if u.kind == "temp_auto" then
        temp_undo_inc(u.word)
    elseif u.kind == "temp_phrase" then
        if u.promoted then
            if u.promote_status == "ok" then
                demote_word(env, u.word, u.code, u.aux)
            end
            temp_add_or_inc(u.code, u.word, u.aux, u.prev_count or 1)
        elseif (u.prev_count or 0) <= 0 then
            temp_remove_word(u.word)
        else
            temp_set_count(u.word, u.prev_count)
        end
    end
    -- 同步回滚个人联想学习/上下文
    local ok, pp = pcall(require, "personal_predict")
    if ok and pp and pp.rollback_last_commit then
        pp.rollback_last_commit()
    end
end

-- 供 symbol_hint_translator 调用：/ 菜单里列出临时词操作入口
function M.yield_temp_hints(raw, seg)
    if not raw or #raw == 0 or raw:sub(1, 1) ~= "/" or not raw:match("^/[a-z]*$") then
        return false
    end
    local n = #temp_word_list()
    local preview = n > 0 and ("共 " .. n .. " 个临时词") or "暂无临时词"
    local commands = {
        { code = "/lsc", text = "临时词 [/lsc]", desc = n > 0 and (preview .. "，选中加入词典") or preview },
        { code = "/lsq", text = "清空临时词 [/lsq]", desc = n > 0 and (preview .. "，选中清空") or preview },
        { code = "/lsd", text = "删除临时词 [/lsd]", desc = n > 0 and (preview .. "，选中删除") or preview },
    }
    local matched = false
    for _, cmd in ipairs(commands) do
        if #raw < #cmd.code and string.sub(cmd.code, 1, #raw) == raw then
            matched = true
            local cand = Candidate("temp_hint", seg.start, seg._end, cmd.text, cmd.desc)
            cand.quality = 1.0
            yield(cand)
        end
    end
    return matched
end

local function parse_query(raw)
    local s = (raw or ""):lower():gsub("[^a-z;]", "")
    local main = {}
    local aux = {}
    local i = 1
    while i <= #s do
        local ch = s:sub(i, i)
        if ch == ";" then
            local idx = math.ceil(#main / 2)
            if idx < 1 then idx = 1 end
            local j = i + 1
            local a = ""
            while j <= #s and #a < 2 and s:sub(j, j) ~= ";" do
                a = a .. s:sub(j, j)
                j = j + 1
            end
            if a ~= "" then aux[idx] = (aux[idx] or "") .. a end
            i = j
        else
            main[#main + 1] = ch
            i = i + 1
        end
    end
    return table.concat(main), aux
end

local translator = {}
function translator.init(env)
    reset_temp_if_new_process()
end
function translator.func(input, seg, env)
    local raw = env.engine.context.input or ""
    if raw == "/lsd" then
        local words = temp_word_list()
        if #words == 0 then
            yield(Candidate("temp_info", seg.start, seg._end, "（没有临时词）", ""))
        else
            for _, e in ipairs(words) do
                local cand = Candidate("temp_delete", seg.start, seg._end, e.word, "删除")
                cand.quality = 2.0
                yield(cand)
            end
        end
        return
    end
    if raw == "/lsq" then
        local n = #temp_word_list()
        if n == 0 then
            yield(Candidate("temp_info", seg.start, seg._end, "（没有临时词）", ""))
        else
            local cand = Candidate("temp_clear", seg.start, seg._end,
                "清空所有临时词（" .. n .. " 个）", "选中即清空")
            cand.quality = 2.0
            yield(cand)
        end
        return
    end
    if raw == "/lsc" then
        local words = temp_word_list()
        if #words == 0 then
            yield(Candidate("temp_info", seg.start, seg._end, "（没有临时词）", ""))
        else
            for _, e in ipairs(words) do
                local cand = Candidate("temp_promote", seg.start, seg._end, e.word,
                    "加入词典(" .. e.count .. ")")
                cand.quality = 2.0
                yield(cand)
            end
        end
        return
    end
    local in_main, in_aux = parse_query(raw)
    if in_main == "" then return end
    last_input = raw
    for _, e in ipairs(load_temp()) do
        local exact = (e.code == in_main)
        local matched = exact
        if not matched and #in_main >= 2 and e.code:sub(1, #in_main) == in_main then
            matched = true
        end
        if matched then
            local aux_ok = true
            local aux_list = parse_aux_str(e.aux)
            if aux_list and #e.code % 2 == 0 and #aux_list == #e.code / 2 then
                for idx, ia in pairs(in_aux) do
                    local sa = aux_list[idx]
                    if sa and sa ~= "" then
                        ia = ia:lower()
                        if sa:lower():sub(1, #ia) ~= ia then
                            aux_ok = false
                            break
                        end
                    end
                end
            end
            if aux_ok then
                local cand = Candidate("temp_phrase", seg.start, seg._end, e.word, "〔临时〕")
                cand.quality = exact and 2.001 or 1.67
                yield(cand)
            end
        end
    end
end
function translator.fini(env) end


local processor = {}

function processor.init(env)
    reset_temp_if_new_process()
    env.threshold = promote_threshold(env.engine.schema.config)
    if env.user_dict then
        pcall(function() env.user_dict:disconnect() end)
    end
    env.user_dict = nil
    pcall(function()
        env.user_dict = Memory(env.engine, env.engine.schema, "user_dict_set")
    end)
    if commit_conn then commit_conn:disconnect() end
    local ctx = env.engine.context
    commit_conn = ctx.commit_notifier:connect(function(c)
        local text = c:get_commit_text()
        if not text or text == "" then return end
        local sel = nil
        pcall(function() sel = c:get_selected_candidate() end)
        local ctype = (sel and sel.type) or ""
        local genuine = nil
        pcall(function() genuine = sel and sel:get_genuine() end)
        local gtype = (genuine and genuine.type) or ctype
        local len = utf8.len(text) or 0
        local now = os.time()
        local code = norm_code(last_input)

        -- /lsc 菜单选中临时词：强制升级为持久词
        if ctype == "temp_promote" then
            undo = nil
            local word = text
            local entry = temp_find(word)
            reset_recent()
            last_commit = nil
            local status = promote_word(env, word,
                entry and entry.code or sanitize_code(last_input, word),
                entry and entry.aux or nil)
            if status == "ok" then
                temp_remove_word(word)
                notify("已升级为自造词：" .. word .. "（即时生效）")
            elseif status == "exists" then
                temp_remove_word(word)
                notify("词库已有：" .. word .. "（不再重复收录）")
            else
                notify("加入词典失败：" .. word)
            end
            return
        end
        if ctype == "temp_clear" then
            undo = nil
            local n = clear_temp_words()
            last_commit = nil
            notify("已清空 " .. n .. " 个临时词")
            return
        end
        if ctype == "temp_delete" then
            undo = nil
            temp_remove_word(text)
            reset_recent()
            last_commit = nil
            notify("已删除临时词：" .. text)
            return
        end

        -- 选中临时词候选：使用次数 +1；达到阈值则升级为持久自造词并移出临时表
        if ctype == "temp_phrase" then
            local entry = temp_find(text)
            if entry then
                local prev_count = entry.count or 1
                local count = prev_count + 1
                undo = { ts = now, kind = "temp_phrase", word = text,
                    prev_count = prev_count, code = entry.code, aux = entry.aux,
                    promoted = false, promote_status = nil }
                if count >= env.threshold then
                    local status = promote_word(env, text, entry.code, entry.aux)
                    if status == "ok" then
                        temp_remove_word(text)
                        undo.promoted = true
                        undo.promote_status = "ok"
                    elseif status == "exists" then
                        temp_remove_word(text)
                        undo.promoted = true
                        undo.promote_status = "exists"
                    else
                        temp_set_count(text, count)
                    end
                else
                    temp_set_count(text, count)
                end
                reset_recent()
                last_commit = { text = text, ts = now, code = entry.code, aux = entry.aux }
                return
            end
        end

        -- 联想/预测上屏：没有对应的输入串，不能用残留的 last_input 当编码
        -- （否则会记下 yuu、lnuiclnuic 这类畸形编码，临时词永远匹配不上）
        if ctype == "prediction" or gtype == "prediction" then
            reset_recent()
            undo = { ts = now, kind = "none" }
            local paux = candidate_aux_list(sel, text)
            if len >= 2 and has_cjk(text) then
                -- 编码留空：手动 Ctrl+Alt+Q 收录时按字反查
                last_commit = { text = text, ts = now, code = "", aux = aux_list_to_str(paux) }
            else
                last_commit = nil
            end
            return
        end

        -- 内联确认拼词
        local hc = hint_count(sel and sel.comment)
        local assembled = (gtype == "phrase") and hc > 0 and hc < len

        if not has_cjk(text) then
            reset_recent()
            undo = nil
            return
        end
        if code == "" then
            undo = nil
            return
        end

        -- 连续上屏拼接
        undo = { ts = now, kind = "none" }
        if len > 1 and recent.parts > 0 then
            reset_recent()
        end
        recent.text = recent.text .. text
        recent.code = recent.code .. code
        recent.chars = recent.chars + len
        recent.parts = recent.parts + 1
        local caux = candidate_aux_list(sel, text)
        if recent.aux_ok then
            if caux then
                for _, a in ipairs(caux) do recent.aux[#recent.aux + 1] = a end
            else
                recent.aux_ok = false
                recent.aux = {}
            end
        end
        if recent.parts == 1 then
            recent.sentence_ok = (len >= AUTO_MIN_LEN
                and (gtype == "sentence" or assembled))
            if len >= 2 then
                last_commit = { text = text, ts = now, code = last_input, aux = aux_list_to_str(caux) }
            end
        end

        local eligible = (recent.parts >= 2) or recent.sentence_ok
        local new_key, new_aux = nil, nil
        if eligible and recent.chars >= AUTO_MIN_LEN then
            new_key = recent.code .. "\t" .. recent.text
            if recent.aux_ok and #recent.aux == recent.chars then
                new_aux = table.concat(recent.aux, ",")
                new_key = new_key .. "\t" .. new_aux
            end
        end
        if new_key ~= recent.saved then
            -- 临时词阶段不设限制：新组合直接进临时词（计数 1），不查词库
            if new_key then
                -- 从短词扩展成长词时，旧的半截临时词移除
                if recent.temp_word and recent.temp_word ~= recent.text
                    and #recent.text > #recent.temp_word
                    and recent.text:sub(1, #recent.temp_word) == recent.temp_word then
                    temp_remove_word(recent.temp_word)
                end
                local status = temp_add_or_inc(recent.code, recent.text, new_aux, 1)
                if status == "added" or status == "inc" then
                    recent.temp_word = recent.text
                    undo = { ts = now, kind = "temp_auto", word = recent.text }
                end
            end
            recent.saved = new_key
            if new_key then
                last_commit = { text = recent.text, ts = now, code = recent.code, aux = new_aux }
            end
        end
    end)
end

function processor.func(key, env)
    if key:release() then return 2 end
    local ctx = env.engine.context
    local kc = key.keycode

    -- 退格删除刚上屏的字：输入为空且没有拼写时，退格会交给应用删掉前一个字，
    -- 此时回滚上一次上屏的临时词计数/拼接与个人联想学习
    if undo then
        if kc == 0xff08 then -- BackSpace
            local comp = ctx.composition
            if (ctx.input or "") == "" and (not comp or comp:empty())
                and (os.time() - undo.ts) <= UNDO_WINDOW then
                rollback_last_commit(env)
            end
        elseif not ((kc >= 0xffe1 and kc <= 0xffee) or kc == 0xff7f) then
            -- 其它按键（字母/方向/回车等）视为已离开“刚上屏”状态
            undo = nil
        end
    end

    if ctx.input and ctx.input ~= "" then
        last_input = ctx.input
    end

    -- /lsc 菜单：选中 hint 补全输入
    local in_text = ctx.input
    if in_text and in_text:sub(1, 1) == "/" and in_text:match("^/[a-z]*$") then
        local comp = ctx.composition
        if comp and not comp:empty() then
            local seg = comp:back()
            local selected_index = seg.selected_index or 0
            local target = nil
            local kc = key.keycode
            if kc == 0x20 or kc == 0xff0d or kc == 0xff8d then
                target = selected_index
            elseif kc >= 0x31 and kc <= 0x39 then
                local page_size = 9
                local ok, v = pcall(function()
                    return env.engine.schema.config:get_double("menu/page_size")
                end)
                if ok and type(v) == "number" and v > 0 then page_size = math.floor(v) end
                local page_start = math.floor(selected_index / page_size) * page_size
                target = page_start + (kc - 0x31)
            end
            if target ~= nil then
                local cand = seg:get_candidate_at(target)
                if cand and cand.type == "temp_hint" then
                    local code = cand.text and cand.text:match("%[/([a-z0-9]+)%]")
                    if code then
                        ctx.input = "/" .. code
                        return 1
                    end
                elseif cand and cand.type == "temp_clear" then
                    local n = clear_temp_words()
                    last_commit = nil
                    notify("已清空 " .. n .. " 个临时词")
                    ctx:clear()
                    return 1
                elseif cand and cand.type == "temp_delete" then
                    temp_remove_word(cand.text)
                    reset_recent()
                    last_commit = nil
                    notify("已删除临时词：" .. cand.text)
                    ctx:clear()
                    return 1
                elseif cand and cand.type == "temp_info" then
                    ctx:clear()
                    return 1
                end
            end
        end
    end

    local mods = key:ctrl() and key:alt() and not key:shift() and not key:super()
    local is_add = mods and (kc == 0x65 or kc == 0x45)   -- Ctrl+Alt+E：直接持久添加
    local is_temp = mods and (kc == 0x71 or kc == 0x51)  -- Ctrl+Alt+Q：加入临时词
    if not is_add and not is_temp then return 2 end

    local composing = (ctx.input ~= "" and ctx:has_menu())
    local text, code, aux = nil, nil, nil
    if composing then
        local cand = ctx:get_selected_candidate()
        if cand then text = cand.text end
        code = norm_code(ctx.input)
        if cand then aux = aux_list_to_str(candidate_aux_list(cand, cand.text or "")) end
    elseif last_commit and (os.time() - last_commit.ts) <= 10 then
        text = last_commit.text
        code = norm_code(last_commit.code)
        aux = last_commit.aux
    end

    if not text then
        notify("没有可添加的中文词（先选中候选或刚上屏）")
        return 1
    end
    local len = utf8.len(text) or 0
    if len < 2 or not has_cjk(text) then
        notify("只能添加含汉字的词组：" .. text)
        return 1
    end

    if is_temp then
        local status = temp_add_or_inc(code, text, aux, 1)
        if status == "added" then
            notify("已加入临时词：" .. text .. "（使用达阈值自动升级）")
        elseif status == "inc" then
            local e = temp_find(text)
            notify("临时词使用次数：" .. tostring(e and e.count or "?") .. "/" .. tostring(env.threshold) .. "：" .. text)
        elseif status == "exists" then
            notify("临时词已存在：" .. text)
        elseif status == "nocode" then
            notify("临时词需要输入编码后再按：" .. text)
        else
            notify("临时词保存失败：" .. text)
        end
    else
        if word_in_private_dict(text) then
            temp_remove_word(text)
            notify("私人词库已有：" .. text)
        elseif word_in_dict_bloom(text) then
            temp_remove_word(text)
            notify("词库已有，不再重复收录：" .. text)
        elseif append_private_word(text) then
            temp_remove_word(text)
            trigger_hot_reload()
            notify("已加入私人词库：" .. text .. "（正在重编词库）")
        else
            notify("加入私人词库失败：" .. text)
        end
    end
    last_commit = nil
    reset_recent()
    if composing then
        env.engine:commit_text(text)
        ctx:clear()
    end
    return 1
end

function processor.fini(env)
    if commit_conn then
        commit_conn:disconnect()
        commit_conn = nil
    end
end

M.processor = processor
M.translator = translator
return M
