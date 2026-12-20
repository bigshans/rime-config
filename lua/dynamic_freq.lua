-- 动态词频（带时间衰减，可控幅度）
-- 记录最近实际提交的字词，在候选排序中给予有限的“上移”奖励；
-- 奖励随时间按半衰期指数衰减，避免一次生僻选词把词序永久顶乱。
--
-- 可通过 schema 配置（都有默认值）：
-- dynamic_freq:
--   half_life_days: 7   # 半衰期（天）
--   step: 2             # 每 1.0 衰减分对应上移几个名次
--   max_jump: 16        # 单次最多上移名次
--   max_learn_len: 8    # 只记录不超过这么多个字的提交（避免记录整句）

local M = {}

local function cfg_num(config, key, default)
    local ok, v = pcall(function() return config:get_double(key) end)
    if ok and type(v) == "number" then
        return v
    end
    return default
end

local function decay(score, age_sec, half_life_sec)
    if half_life_sec <= 0 then
        return score
    end
    if age_sec <= 0 then
        return score
    end
    return score * (0.5 ^ (age_sec / half_life_sec))
end

local function now_sec()
    return os.time()
end

local function save(env, now)
    local entries = {}
    for text, rec in pairs(env.scores) do
        local s = decay(rec.s, now - rec.t, env.half_life)
        if s >= env.min_score then
            entries[#entries + 1] = { text = text, s = s, t = rec.t }
        end
    end
    table.sort(entries, function(a, b)
        if a.s == b.s then return a.t > b.t end
        return a.s > b.s
    end)
    if #entries > env.max_entries then
        for i = env.max_entries + 1, #entries do
            entries[i] = nil
        end
    end
    local tmp = env.path .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then
        return
    end
    for _, e in ipairs(entries) do
        f:write(e.text, "\t", string.format("%.4f", e.s), "\t", e.t, "\n")
    end
    f:close()
    os.rename(tmp, env.path)
    env.dirty = 0
    env.last_save = now
end

function M.init(env)
    local config = env.engine.schema.config
    env.half_life = cfg_num(config, "dynamic_freq/half_life_days", 7) * 86400
    if env.half_life <= 0 then env.half_life = 7 * 86400 end
    env.step = cfg_num(config, "dynamic_freq/step", 2)
    env.max_jump = cfg_num(config, "dynamic_freq/max_jump", 12)
    env.page_size = cfg_num(config, "menu/page_size", 9)
    if env.page_size < 1 then env.page_size = 9 end
    -- 只预读第一页 + 最大上移名次，避免为了排序把整条候选流全部提前展开
    env.buffer_limit = env.page_size + env.max_jump
    env.min_score = 0.05
    env.max_entries = 3000
    env.max_learn_len = cfg_num(config, "dynamic_freq/max_learn_len", 8)

    env.path = rime_api.get_user_data_dir() .. "/adaptive_freq.tsv"
    env.scores = {}
    env.dirty = 0
    env.last_save = now_sec()
    env.max_s = 0
    env.max_ts = env.last_save

    local f = io.open(env.path, "r")
    if f then
        for line in f:lines() do
            local text, s, t = line:match("^([^\t]+)\t([%d%.]+)\t(%d+)$")
            if text and s and t then
                local score = tonumber(s)
                local ts = tonumber(t)
                if score and ts then
                    env.scores[text] = { s = score, t = ts }
                    local cur = decay(score, env.last_save - ts, env.half_life)
                    if cur > env.max_s then
                        env.max_s = cur
                        env.max_ts = env.last_save
                    end
                end
            end
        end
        f:close()
    end

    -- 提交时记录选中的词组（commit_notifier 在 Clear 之前触发，此时可取到文本）
    env.connection = env.engine.context.commit_notifier:connect(function(ctx)
        local text = ctx:get_commit_text()
        if not text or text == "" or text:find("[\t\r\n]") then
            return
        end
        local len = utf8.len(text)
        if not len or len > env.max_learn_len then
            return
        end
        local now = now_sec()
        local rec = env.scores[text]
        local s = 0
        if rec then
            s = decay(rec.s, now - rec.t, env.half_life)
        end
        s = s + 1
        env.scores[text] = { s = s, t = now }
        local max_cur = decay(env.max_s, now - env.max_ts, env.half_life)
        if s > max_cur then
            env.max_s = s
            env.max_ts = now
        end
        env.dirty = env.dirty + 1
        if env.dirty >= 20 or now - env.last_save >= 5 then
            save(env, now)
        end
    end)
end

function M.fini(env)
    if env.connection then
        env.connection:disconnect()
        env.connection = nil
    end
    if env.scores and env.dirty > 0 then
        save(env, now_sec())
    end
end

function M.func(input, env)
    local ctx_input = env.engine.context.input
    -- 空输入（联想候选）和没码表输入时不干预
    if not ctx_input or #ctx_input == 0 then
        for cand in input:iter() do
            yield(cand)
        end
        return
    end
    local input_len = #ctx_input

    local now = now_sec()
    local max_cur = decay(env.max_s, now - env.max_ts, env.half_life)
    local max_boost = math.floor(max_cur * env.step)
    if max_boost > env.max_jump then
        max_boost = env.max_jump
    end
    if max_boost <= 0 then
        -- 没有生效中的动态加成，直接惰性透传，零额外开销
        for cand in input:iter() do
            yield(cand)
        end
        return
    end

    local iter_fn, iter_state = input:iter()
    if not iter_fn then
        for cand in input:iter() do
            yield(cand)
        end
        return
    end

    local items = {}
    local idx = 0
    local limit = env.page_size + max_boost
    if limit > env.buffer_limit then limit = env.buffer_limit end
    while idx < limit do
        local cand = iter_fn(iter_state)
        if not cand then break end
        local key = idx
        -- 只给吃满整个输入的候选（整词/整句）加权；
        -- 前缀/后缀残句不能因此跳到完整词前面。
        if cand._start == 0 and cand._end == input_len then
            local rec = env.scores[cand.text]
            if rec then
                local s = decay(rec.s, now - rec.t, env.half_life)
                if s >= 0.5 then
                    local boost = math.floor(s * env.step)
                    if boost > env.max_jump then
                        boost = env.max_jump
                    end
                    key = idx - boost
                end
            end
        end
        items[#items + 1] = { cand = cand, key = key, idx = idx }
        idx = idx + 1
    end

    table.sort(items, function(a, b)
        if a.key == b.key then
            return a.idx < b.idx
        end
        return a.key < b.key
    end)
    for _, item in ipairs(items) do
        yield(item.cand)
    end

    -- 剩余候选保持原序、按需惰性产出（不参与上移，避免展开整条候选流）
    while true do
        local cand = iter_fn(iter_state)
        if not cand then break end
        yield(cand)
    end
end

return M
