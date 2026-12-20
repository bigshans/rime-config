-- 以词定字：输入词语后，按首字键/末字键，只取当前选中词的首字或末字上屏。
-- 默认：bracketleft -> 首字，bracketright -> 末字
-- 可在 schema 配置：
--   select_char/enable: true
--   select_char/first_key: bracketleft
--   select_char/last_key: bracketright
-- 也兼容旧键位：key_binder/select_first_character、key_binder/select_last_character。

local M = {}

local function char_at(text, index)
    local start = utf8.offset(text, index)
    if not start then return nil end
    local nxt = utf8.offset(text, index + 1)
    if not nxt then return nil end
    return text:sub(start, nxt - 1)
end

local function first_char(text)
    return char_at(text, 1)
end

local function last_char(text)
    local n = utf8.len(text)
    if not n or n < 1 then return nil end
    return char_at(text, n)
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

local function read_config(config, key, default)
    local ok, value = pcall(function()
        return config:get_string(key)
    end)
    if ok and type(value) == "string" and value ~= "" then
        return value
    end
    return default
end

function M.init(env)
    local config = env.engine.schema.config
    env.enabled = true
    local ok, value = pcall(function()
        return config:get_bool("select_char/enable")
    end)
    if ok and value ~= nil then
        env.enabled = value
    end
    env.first_key = read_config(config, "select_char/first_key",
        read_config(config, "key_binder/select_first_character", "bracketleft"))
    env.last_key = read_config(config, "select_char/last_key",
        read_config(config, "key_binder/select_last_character", "bracketright"))
    env.first_matches = env.first_key == "bracketleft"
    env.last_matches = env.last_key == "bracketright"
end

local function commit_character(ctx, candidate_text, picker)
    local chosen = picker(candidate_text)
    if not chosen or chosen == "" then
        return false
    end
    -- 取词尾之前段作为已确认前缀，只把当前词的所选单字上屏
    ctx:clear_previous_segment()
    local prefix = ctx:get_commit_text() or ""
    ctx:clear()
    return prefix .. chosen
end

function M.func(key, env)
    if not env.enabled then
        return 2 -- kNoop
    end
    if key:release() then
        return 2 -- kNoop
    end

    local ctx = env.engine.context
    if not ctx:has_menu() then
        return 2
    end
    -- 联想占位状态没有输入码，交给 prediction_guard 当标点处理
    if ctx.input == "" then
        return 2
    end

    local repr = key:repr()
    local is_first = (env.first_key and repr == env.first_key)
    local is_last = (env.last_key and repr == env.last_key)
    if not is_first and not is_last then
        return 2
    end

    local cand = ctx:get_selected_candidate()
    if not cand then
        return 2
    end
    local text = cand.text
    local len = utf8.len(text)
    if not len or len < 2 or not has_cjk(text) then
        return 2
    end

    local picker = is_first and first_char or last_char
    local new_text = commit_character(ctx, text, picker)
    if not new_text then
        return 2
    end
    env.engine:commit_text(new_text)
    return 1 -- kAccepted
end

function M.fini(env)
end

return M
