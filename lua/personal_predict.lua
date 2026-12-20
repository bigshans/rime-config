-- 个人联想（词库接续 + 输入历史学习），配合系统自带的 librime-predict 静态库使用。
--
-- 词库接续：读取 dict_next.tsv（由 build_dict_next.py 从当前词库生成），
--           比如词库有「比如」就得到 比 -> 如。
-- 历史学习：记录连续上屏的词对（受时间间隔限制），带时间衰减；
--           数据单独存在 personal_predict.tsv，不影响任何词库。

local M = {}

local state = {
    dict_next = nil,
    dict_next_loaded = false,
    personal = {},
    current_head = nil,
    pending = false,
    consumed = true,
    last_text = nil,
    last_time = 0,
    busy = false,
    dirty = 0,
    last_save = 0,
}

local function cfg_num(config, key, default)
    local ok, v = pcall(function() return config:get_double(key) end)
    if ok and type(v) == "number" then
        return v
    end
    return default
end

local function cfg_bool(config, key, default)
    local ok, v = pcall(function() return config:get_bool(key) end)
    if ok and type(v) == "boolean" then
        return v
    end
    return default
end

local function decay(score, age_sec, half_life_sec)
    if half_life_sec <= 0 or age_sec <= 0 then
        return score
    end
    return score * (0.5 ^ (age_sec / half_life_sec))
end

local function is_cjk_word(s)
    if not s or s == "" then
        return false
    end
    local ok, n = pcall(function()
        local cnt = 0
        for _, cp in utf8.codes(s) do
            cnt = cnt + 1
            if not ((cp >= 0x4E00 and cp <= 0x9FFF)
                or (cp >= 0x3400 and cp <= 0x4DBF)
                or (cp >= 0xF900 and cp <= 0xFAFF)) then
                return false
            end
        end
        return cnt
    end)
    return ok and n and n > 0
end

local function load_dict_next(env)
    if state.dict_next_loaded then
        return
    end
    state.dict_next_loaded = true
    local map = {}
    local f = io.open(env.dict_next_path, "r")
    if not f then
        state.dict_next = map
        return
    end
    for line in f:lines() do
        local head, rest = line:match("^([^\t]+)\t(.+)$")
        if head and rest then
            local list = {}
            for item in rest:gmatch("[^,]+") do
                list[#list + 1] = item
            end
            if #list > 0 then
                map[head] = list
            end
        end
    end
    f:close()
    state.dict_next = map
end

local function save_personal(env, now)
    local rows = {}
    for prev, nexts in pairs(state.personal) do
        for nxt, rec in pairs(nexts) do
            local s = decay(rec.s, now - rec.t, env.half_life)
            if s >= 0.05 then
                rows[#rows + 1] = { prev = prev, nxt = nxt, s = s, t = rec.t }
                rec.s = s
                rec.t = now
            else
                nexts[nxt] = nil
            end
        end
        if next(nexts) == nil then
            state.personal[prev] = nil
        end
    end
    table.sort(rows, function(a, b)
        if a.s == b.s then return a.t > b.t end
        return a.s > b.s
    end)
    if #rows > 3000 then
        for i = 3001, #rows do rows[i] = nil end
    end
    local tmp = env.personal_path .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then return end
    for _, r in ipairs(rows) do
        if not r.prev:find("[\t\r\n]") and not r.nxt:find("[\t\r\n]") then
            f:write(r.prev, "\t", r.nxt, "\t", string.format("%.4f", r.s), "\t", r.t, "\n")
        end
    end
    f:close()
    os.rename(tmp, env.personal_path)
    state.dirty = 0
    state.last_save = now
end

local function personal_candidates(env, head, now)
    local nexts = state.personal[head]
    if not nexts then return nil end
    local arr = {}
    for nxt, rec in pairs(nexts) do
        local s = decay(rec.s, now - rec.t, env.half_life)
        if s >= 0.3 then
            arr[#arr + 1] = { text = nxt, s = s }
        end
    end
    if #arr == 0 then return nil end
    table.sort(arr, function(a, b)
        if a.s == b.s then return a.text < b.text end
        return a.s > b.s
    end)
    return arr
end

local function has_prediction_for(env, head)
    if not head then return false end
    if state.personal[head] and next(state.personal[head]) ~= nil then
        return true
    end
    load_dict_next(env)
    local arr = state.dict_next[head]
    return arr ~= nil and #arr > 0
end

local processor = {}

function processor.init(env)
    local engine = env.engine
    local config = engine.schema.config
    env.enabled = cfg_bool(config, "personal_predict/enable", true)
    if not env.enabled then return end
    env.half_life = cfg_num(config, "personal_predict/half_life_days", 30) * 86400
    if env.half_life <= 0 then env.half_life = 30 * 86400 end
    env.max_history = cfg_num(config, "personal_predict/max_history", 4)
    env.max_dict = cfg_num(config, "personal_predict/max_dict", 4)
    env.max_interval = cfg_num(config, "personal_predict/max_interval_seconds", 300)
    env.max_learn_len = cfg_num(config, "personal_predict/max_learn_len", 8)

    local dir = rime_api.get_user_data_dir()
    env.dict_next_path = dir .. "/dict_next.tsv"
    env.personal_path = dir .. "/personal_predict.tsv"

    state.env = env
    state.last_save = os.time()
    state.dict_next_loaded = false
    state.personal = {}
    -- 启动时加载词库接续表，避免第一次联想时卡顿
    load_dict_next(env)

    local f = io.open(env.personal_path, "r")
    if f then
        for line in f:lines() do
            local prev, nxt, s, t = line:match("^([^\t]+)\t([^\t]+)\t([%d%.]+)\t(%d+)$")
            if prev and nxt and s and t then
                local score = tonumber(s)
                local ts = tonumber(t)
                if score and ts then
                    state.personal[prev] = state.personal[prev] or {}
                    state.personal[prev][nxt] = { s = score, t = ts }
                end
            end
        end
        f:close()
    end

    state.connection = engine.context.commit_notifier:connect(function(ctx)
        local text = ctx:get_commit_text()
        if not text or text == "" then
            return
        end
        local selected = ctx:get_selected_candidate()
        local is_prediction = selected ~= nil and selected.type == "prediction"
        local now = os.time()
        if is_cjk_word(text) and (utf8.len(text) or 999) <= env.max_learn_len then
            local prev = state.last_text
            if prev and (now - state.last_time) <= env.max_interval then
                state.personal[prev] = state.personal[prev] or {}
                local rec = state.personal[prev][text]
                local s = 0
                if rec then
                    s = decay(rec.s, now - rec.t, env.half_life)
                end
                s = s + 1
                if s > 60 then s = 60 end
                state.personal[prev][text] = { s = s, t = now }
                state.dirty = state.dirty + 1
                if state.dirty >= 10 or now - state.last_save >= 5 then
                    save_personal(env, now)
                end
            end
            state.last_text = text
            state.last_time = now
            state.current_head = text
            -- 联想只做一重：选中的是联想词时不再继续联想
            state.pending = (not is_prediction) and ((utf8.len(text) or 999) <= env.max_learn_len)
            state.consumed = false
        else
            state.last_text = nil
            state.last_time = now
            state.pending = false
        end
    end)

    state.update_connection = engine.context.update_notifier:connect(function(ctx)
        if state.busy or not state.pending or state.consumed then
            return
        end
        if not ctx:get_option("prediction") then
            return
        end
        local comp = ctx.composition
        if ctx.input ~= "" or (comp and not comp:empty()) then
            if comp and not comp:empty() then
                local back = comp:back()
                if back and back:has_tag("prediction") then
                    state.consumed = true
                end
            end
            return
        end
        local head = state.current_head
        if not has_prediction_for(env, head) then
            return
        end
        local seg = Segment(#ctx.input, #ctx.input)
        seg.tags = { prediction = true, placeholder = true }
        ctx.composition:push_back(seg)
        state.consumed = true
        state.busy = true
        local ok = pcall(function()
            engine:compose(ctx)
        end)
        state.busy = false
        if not ok then
            -- 出错时清理，避免留下空段
            if ctx.composition and not ctx.composition:empty() then
                local back = ctx.composition:back()
                if back and back:has_tag("prediction") then
                    ctx.composition:pop_back()
                end
            end
        end
    end)
end

function processor.func(key, env)
    return 2 -- kNoop
end

function processor.fini(env)
    if state.connection then
        state.connection:disconnect()
        state.connection = nil
    end
    if state.update_connection then
        state.update_connection:disconnect()
        state.update_connection = nil
    end
    if state.env and state.dirty > 0 then
        save_personal(state.env, os.time())
    end
end

local translator = {}

function translator.init(env)
    local config = env.engine.schema.config
    env.enabled = cfg_bool(config, "personal_predict/enable", true)
end

function translator.func(input, seg, env)
    if not env.enabled then return end
    if not seg:has_tag("prediction") then return end
    local head = state.current_head
    if not head or head == "" then return end
    local now = os.time()
    local seen = {}
    local yielded = 0
    local max_history = (state.env and state.env.max_history) or 4
    local max_dict = (state.env and state.env.max_dict) or 4

    local plist = personal_candidates(state.env, head, now)
    if plist then
        for _, item in ipairs(plist) do
            if yielded >= max_history then break end
            if not seen[item.text] then
                seen[item.text] = true
                yielded = yielded + 1
                local cand = Candidate("prediction", seg.start, seg._end, item.text, "")
                cand.quality = 2.0
                yield(cand)
            end
        end
    end

    load_dict_next(state.env)
    local dlist = state.dict_next[head]
    if dlist then
        local count = 0
        for _, nxt in ipairs(dlist) do
            if count >= max_dict then break end
            if not seen[nxt] then
                seen[nxt] = true
                count = count + 1
                yielded = yielded + 1
                local cand = Candidate("prediction", seg.start, seg._end, nxt, "")
                cand.quality = 1.0
                yield(cand)
            end
        end
    end
end

function translator.fini(env)
end

M.processor = processor
M.translator = translator
return M
