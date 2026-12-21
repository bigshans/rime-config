-- 自造词：
--   临时词（自动）：只收录“词库里没有的组合词”——上屏候选 type == "sentence" 且 2~4 字，
--        记入 /dev/shm/rime-temp-phrases.tsv（tmpfs，格式 编码<TAB>词<TAB>逐字辅助码），
--        匹配时按正常词库规则：支持主码全码/前缀补全，也支持任意音节的辅助码校验（前缀匹配）；标“临时”。
--        不编译词库、立即生效；重启系统或 fcitx5 进程重启后自动清空
--        （用 /proc/self/stat 的 pid+启动时间戳判断）。
--        普通词库词（type 为 phrase/completion/user_phrase）不会进临时表。
--        另外：连续上屏的中文（逐字/逐词手选，不限时间）会自动拼接成临时词（最多 4 字），
--        如先选「临时」再选「词」→ 收录「临时词」。
--   输入 /lsc ：列出当前临时词作为候选，选中即写入持久词典并热重载；
--        输入 /、/l 、/ls 时也会出现 「临时词 [/lsc]」 提示入口。
--   输入 /lsq ：显示「清空所有临时词」候选，选中即清空临时词表。
--   输入 /lsd ：列出当前临时词，选中即删除该条临时词。
--   Ctrl+Alt+Q：手动补录/固定当前选中的候选词到临时词表（无条件，显式操作）。
--   Ctrl+Alt+E：写入私人词库 zrm_pinyin.private.dict.yaml（持久），后台重编译词库并热重载。
-- 三种方式都支持：候选高亮时，或刚上屏后 10 秒内。
-- 删除：编辑 zrm_pinyin.private.dict.yaml，或直接重启 fcitx5 清掉临时词。

local M = {}

local last_commit = nil
local last_input = ""
local commit_conn = nil
-- 连续上屏拼接（手选组词）：每次上屏的中文部分依次拼起来，不限时间，最多 4 字
-- 只把“当前最新结果”写入临时表：前缀行会被下一步覆盖，不留下半截词
local recent = { text = "", code = "", chars = 0, parts = 0, sentence_ok = false, saved = nil, aux = {}, aux_ok = true }
local STITCH_MAX = 4 -- 最多拼接的字数

local function reset_recent()
    recent.text, recent.code, recent.chars, recent.parts = "", "", 0, 0
    recent.sentence_ok, recent.saved = false, nil
    recent.aux, recent.aux_ok = {}, true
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

-- 自动收录临时词的候选类型与长度限制：只记词库里没有的组合词
local AUTO_TYPES = { sentence = true }
local AUTO_MIN_LEN, AUTO_MAX_LEN = 2, 4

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
    -- 去掉每个音节后面的辅助码（`;` + 1~2 个字母，辅助码在词库中固定为 2 个字母）
    -- 如 lq;dwui;pg -> lqui；lqui;pg -> lqui
    -- 不能直接截断第一个 `;` 之后，因为光标移动可以把辅助码插在音节中间
    s = (s or ""):gsub(";%a?%a?", "")
    return s:gsub("[^A-Za-z]", ""):lower()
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

-- 解析输入为：主码字母串 in_main、每个音节的辅助码 in_aux[idx]
-- 主码每音节 2 字母；`;` 后的 1~2 个字母是当前音节的辅助码（支持光标插到音节中间）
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
            if a ~= "" then
                aux[idx] = (aux[idx] or "") .. a
            end
            i = j
        else
            main[#main + 1] = ch
            i = i + 1
        end
    end
    return table.concat(main), aux
end

-- 候选 comment（形如 ";re,kh,kw"）里的辅助码个数，正常每个汉字一个
local function hint_count(comment)
    if not comment or comment:sub(1, 1) ~= ";" then return 0 end
    local body = comment:sub(2)
    if body == "" then return 0 end
    local n = 1
    for _ in body:gmatch(",") do n = n + 1 end
    return n
end

-- /proc/<pid>/stat 的 pid + 第 22 字段（启动时刻），用来区分 fcitx5 进程是否重启过
local function proc_start_token()
    local data = read_file("/proc/self/stat")
    if not data then return nil end
    local pid = data:match("^(%d+)")
    local idx = data:match(".*%)%s()")
    if not idx then return nil end
    local n = 0
    for tok in data:sub(idx):gmatch("%S+") do
        n = n + 1
        if n == 20 then return (pid or "") .. ":" .. tok end
    end
    return nil
end

local function reset_temp_if_new_process()
    -- 只允许 fcitx5 进程做清理：避免离线脚本/测试用 librime 临时启动时误清空 /dev/shm 里的临时词
    local comm = read_file("/proc/self/comm")
    if not comm or not comm:find("fcitx5", 1, true) then return end
    local token = proc_start_token()
    if not token then return end
    if read_file(TEMP_MARK) ~= token then
        write_file(TEMP_MARK, token)
        write_file(TEMP_PATH, "")
    end
end

local function load_temp()
    local list = {}
    local data = read_file(TEMP_PATH)
    if not data then return list end
    for line in data:gmatch("[^\n]+") do
        local code, rest = line:match("^([A-Za-z]+)\t(.+)$")
        if code and rest then
            local word, aux = rest:match("^([^\t]+)\t?(.*)$")
            if word and word ~= "" then
                list[#list + 1] = { code = code:lower(), word = word, aux = (aux ~= "" and aux or nil) }
            end
        end
    end
    return list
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

local function temp_remove_word(word)
    local data = read_file(TEMP_PATH) or ""
    local out = {}
    for line in data:gmatch("[^\n]+") do
        local rest = line:match("^[A-Za-z]+\t(.+)$")
        local w = rest and rest:match("^([^\t]+)")
        if not (w == word) then out[#out + 1] = line end
    end
    write_file(TEMP_PATH, #out > 0 and (table.concat(out, "\n") .. "\n") or "")
end

local function clear_temp_words()
    local n = #temp_word_list()
    write_file(TEMP_PATH, "")
    reset_recent()
    return n
end

local function temp_exists(code, word)
    for _, e in ipairs(load_temp()) do
        if e.code == code and e.word == word then return true end
    end
    return false
end

local function save_temp(code, word, aux)
    code = norm_code(code)
    if code == "" then return "nocode" end
    if temp_exists(code, word) then return "exists" end
    local data = read_file(TEMP_PATH) or ""
    if data ~= "" and data:sub(-1) ~= "\n" then data = data .. "\n" end
    local line = code .. "\t" .. word
    if aux and aux ~= "" then line = line .. "\t" .. aux end
    if not write_file(TEMP_PATH, data .. line .. "\n") then
        return "error"
    end
    return "added"
end

-- 用新行替换旧行（连续拼接时覆盖上一步的前缀，不把半截词写进临时表）
local function temp_update_line(old_line, new_line)
    local data = read_file(TEMP_PATH) or ""
    local lines = {}
    local removed = false
    for line in data:gmatch("[^\n]+") do
        if old_line and not removed and line == old_line then
            removed = true
        else
            lines[#lines + 1] = line
        end
    end
    if new_line then
        local exists = false
        for _, line in ipairs(lines) do
            if line == new_line then
                exists = true
                break
            end
        end
        if not exists then lines[#lines + 1] = new_line end
    end
    write_file(TEMP_PATH, #lines > 0 and (table.concat(lines, "\n") .. "\n") or "")
end

local function private_dict_path()
    return rime_api.get_user_data_dir() .. "/zrm_pinyin.private.dict.yaml"
end

local function word_exists(word)
    local f = io.open(private_dict_path(), "r")
    if not f then return false end
    local found = false
    for line in f:lines() do
        if line == word or line:match("^" .. word .. "\t") then
            found = true
            break
        end
    end
    f:close()
    return found
end

local function append_word(word)
    if word_exists(word) then
        return false
    end
    local path = private_dict_path()
    local f = io.open(path, "r")
    local needs_nl = false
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

local function sh_quote(s)
    return "'" .. tostring(s):gsub("'", function() return "'\\''" end) .. "'"
end

local function notify(msg)
    msg = tostring(msg):gsub("[%c]+", " ")
    os.execute("notify-send -a fcitx5 -t 1500 " .. sh_quote("Rime 自造词")
        .. " " .. sh_quote(msg) .. " >/dev/null 2>&1 &")
end

local translator = {}
function translator.init(env)
    reset_temp_if_new_process()
end
function translator.func(input, seg, env)
    local raw = env.engine.context.input or ""
    -- /lsd：列出临时词，选中即删除单个临时词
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
    -- /lsq：清空所有临时词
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
    -- /lsc：列出当前临时词，选中即加入持久词典（见 commit_notifier）
    if raw == "/lsc" then
        local words = temp_word_list()
        if #words == 0 then
            yield(Candidate("temp_info", seg.start, seg._end, "（没有临时词）", ""))
        else
            for _, e in ipairs(words) do
                local cand = Candidate("temp_promote", seg.start, seg._end, e.word, "加入词典") 
                cand.quality = 2.0
                yield(cand)
            end
        end
        return
    end
    -- / 、/l 、/ls：给一个提示入口，选中后自动补全为 /lsc
    if raw:sub(1, 1) == "/" and #raw > 0 and #raw < 4
        and raw:match("^/[a-z]*$") and string.sub("/lsc", 1, #raw) == raw then
        local words = temp_word_list()
        local preview = #words > 0 and ("共 " .. #words .. " 个临时词") or "暂无临时词"
        local cand = Candidate("temp_hint", seg.start, seg._end, "临时词 [/lsc]", preview)
        cand.quality = 1.0
        yield(cand)
        return
    end

    local in_main, in_aux = parse_query(raw)
    if in_main == "" then return end
    -- translator 在按键处理、context 更新之后才被调用，这里的 input 才是最新编码
    last_input = raw
    for _, e in ipairs(load_temp()) do
        -- 主码匹配：完全相等，或前缀补全（至少 2 个字母，类似正常词库的 enable_completion）
        local exact = (e.code == in_main)
        local matched = exact
        if not matched and #in_main >= 2 and e.code:sub(1, #in_main) == in_main then
            matched = true
        end
        if matched then
            -- 辅助码校验：词条存有完整逐字辅助码时，输入里带上的辅助码要做前缀匹配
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
                local cand = Candidate("temp_phrase", seg.start, seg._end, e.word, "临时")
                -- 精确匹配排在前面，补全靠后（正常词库也差不多这种层次）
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
    if commit_conn then commit_conn:disconnect() end
    local ctx = env.engine.context
    commit_conn = ctx.commit_notifier:connect(function(c)
        local text = c:get_commit_text()
        if not text or text == "" then return end
        local sel = nil
        pcall(function() sel = c:get_selected_candidate() end)
        local ctype = (sel and sel.type) or ""
        local len = utf8.len(text) or 0
        local now = os.time()
        local code = norm_code(last_input)

        -- 从 /lsc 临时词菜单选中：加入持久词典并触发热重载
        if ctype == "temp_promote" then
            local word = text
            temp_remove_word(word)
            reset_recent()
            last_commit = nil
            if append_word(word) then
                trigger_hot_reload()
                notify("已加入词典：" .. word .. "（正在重编词库）")
            elseif word_exists(word) then
                notify("词典中已有：" .. word)
            else
                notify("加入词典失败：" .. word)
            end
            return
        end
        if ctype == "temp_clear" then
            local n = clear_temp_words()
            last_commit = nil
            notify("已清空 " .. n .. " 个临时词")
            return
        end
        if ctype == "temp_delete" then
            temp_remove_word(text)
            reset_recent()
            last_commit = nil
            notify("已删除临时词：" .. text)
            return
        end

        -- 内联确认拼词（如 临时 + 词 同一次编码）：最后只发一次提交，type 为 phrase，
        -- 但 comment 只有最后一段的辅助码（个数少于字数）≠ 真正的词库词
        local hc = hint_count(sel and sel.comment)
        local assembled = (ctype == "phrase") and hc > 0 and hc < len

        if not has_cjk(text) then
            reset_recent()
            return
        end
        if code == "" then return end

        -- 连续上屏拼接：
        --   - 单字提交：继续拼到当前缓冲（如 临时 + 词 → 临时词、逐字手选 你+哈+哦）
        --   - 多字提交：视为一个新的词边界，先把上一个缓冲定稿（保留已写入的条目），
        --     再开新缓冲；避免「刘氏」后面接着打「是我」时把「刘氏」覆盖掉
        if len > 1 and recent.parts > 0 then
            reset_recent()
        end
        if len > STITCH_MAX or recent.chars + len > STITCH_MAX then
            reset_recent()
        end
        recent.text = recent.text .. text
        recent.code = recent.code .. code
        recent.chars = recent.chars + len
        recent.parts = recent.parts + 1
        -- 累积逐字辅助码（来自候选 comment，如 ;dw,pg）
        local caux = candidate_aux_list(sel, text)
        if recent.aux_ok then
            if caux then
                for _, a in ipairs(caux) do
                    recent.aux[#recent.aux + 1] = a
                end
            else
                recent.aux_ok = false
                recent.aux = {}
            end
        end
        if recent.parts == 1 then
            recent.sentence_ok = (len >= AUTO_MIN_LEN and len <= AUTO_MAX_LEN
                and (AUTO_TYPES[ctype] or assembled))
            if len >= 2 then
                last_commit = { text = text, ts = now, code = last_input, aux = aux_list_to_str(caux) }
            end
        end

        -- 只保存当前最新拼接结果：如果后面继续拼更长的词，上一步的前缀行会被覆盖
        local eligible = (recent.parts >= 2) or recent.sentence_ok
        local new_line = nil
        local new_aux = nil
        if eligible and recent.chars >= AUTO_MIN_LEN and recent.chars <= STITCH_MAX then
            new_line = recent.code .. "\t" .. recent.text
            if recent.aux_ok and #recent.aux == recent.chars then
                new_aux = table.concat(recent.aux, ",")
                new_line = new_line .. "\t" .. new_aux
            end
        end
        if new_line ~= recent.saved then
            temp_update_line(recent.saved, new_line)
            recent.saved = new_line
            if new_line then
                last_commit = { text = recent.text, ts = now, code = recent.code, aux = new_aux }
            end
        end
    end)
end

function processor.func(key, env)
    if key:release() then return 2 end
    local ctx = env.engine.context
    if ctx.input and ctx.input ~= "" then
        last_input = ctx.input
    end

    -- /lsc 菜单：选中 hint 补全输入，选中空列表提示则清掉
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
                if ok and type(v) == "number" and v > 0 then
                    page_size = math.floor(v)
                end
                local page_start = math.floor(selected_index / page_size) * page_size
                target = page_start + (kc - 0x31)
            end
            if target ~= nil then
                local cand = seg:get_candidate_at(target)
                if cand and cand.type == "temp_hint" then
                    ctx.input = "/lsc"
                    return 1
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

    local kc = key.keycode
    local mods = key:ctrl() and key:alt() and not key:shift() and not key:super()
    local is_add = mods and (kc == 0x65 or kc == 0x45)   -- E：写入持久词典
    local is_temp = mods and (kc == 0x71 or kc == 0x51)  -- Q：临时自造词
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
        local status = save_temp(code, text, aux)
        if status == "added" then
            notify("已临时添加（重启后失效）：" .. text .. " → " .. norm_code(code))
        elseif status == "exists" then
            notify("临时自造词已存在：" .. text)
        elseif status == "nocode" then
            notify("临时自造词需要输入编码后再按：" .. text)
        else
            notify("临时自造词保存失败：" .. text)
        end
    else
        if append_word(text) then
            trigger_hot_reload()
            notify("已添加自造词：" .. text .. "（正在重编词库）")
        elseif word_exists(text) then
            notify("自造词已存在：" .. text)
        else
            notify("添加自造词失败（词典不可写？）：" .. text)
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
