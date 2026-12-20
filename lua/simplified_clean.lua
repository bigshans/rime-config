-- 按当前简繁模式调整优先级，但不丢弃任何字形：
-- simplification 开（简体模式）：含繁体/异体字的候选先暂存，
--   等前面出现 8 个普通候选后再放出来（数量不够时会自然排在末尾），
--   所以「於」这类简体里也合法的姓氏/特殊用字仍然可选，只是不挤占最常用候选。
-- simplification 关（繁体模式）：含简化字的候选同样暂存后再放出，
--   保留繁体优先的排序，同时不禁止使用简体字。

local M = {}
local trad = {}
local simp = {}
local cache = {}

local function load_chars(name)
    local set = {}
    local path = rime_api.get_user_data_dir() .. "/" .. name
    local f = io.open(path, "r")
    if not f then return set end
    local data = f:read("*a")
    f:close()
    for _, cp in utf8.codes(data) do
        if cp ~= 10 and cp ~= 13 then
            set[utf8.char(cp)] = true
        end
    end
    return set
end

local function contains_any(text, set, cache_key)
    local cached = cache[cache_key][text]
    if cached ~= nil then return cached end
    local result = false
    for _, cp in utf8.codes(text) do
        if set[utf8.char(cp)] then
            result = true
            break
        end
    end
    cache[cache_key][text] = result
    return result
end

function M.init(env)
    trad = load_chars("trad_chars.txt")
    simp = load_chars("simp_chars.txt")
    cache = { trad = {}, simp = {} }
end

function M.func(input, env)
    local simplified = env.engine.context:get_option("simplification")
    local set = simplified and trad or simp
    if not set or next(set) == nil then
        for cand in input:iter() do
            yield(cand)
        end
        return
    end
    local cache_key = simplified and "trad" or "simp"
    local held = {}
    for cand in input:iter() do
        if contains_any(cand.text, set, cache_key) then
            held[#held + 1] = cand
        else
            yield(cand)
        end
    end
    for _, h in ipairs(held) do
        yield(h)
    end
end

function M.fini(env)
end

return M
