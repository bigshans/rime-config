-- 按当前简繁模式隐藏另一套字形：
-- simplification 开（汉字模式）：丢掉含繁体字的候选（simplifier 已生成对应简体 ShadowCandidate）；
-- simplification 关（漢字模式）：丢掉含简化字的候选，保留繁体候选。
-- 结果就是自动按简繁选择对应的词形。

local M = {}
local trad = nil
local simp = nil
local cache_trad = {}
local cache_simp = {}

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

local function has_any(text, set, cache)
    local cached = cache[text]
    if cached ~= nil then return cached end
    local result = false
    for _, cp in utf8.codes(text) do
        if set[utf8.char(cp)] then
            result = true
            break
        end
    end
    cache[text] = result
    return result
end

function M.init(env)
    trad = load_chars("trad_chars.txt")
    simp = load_chars("simp_chars.txt")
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
    local cache = simplified and cache_trad or cache_simp
    for cand in input:iter() do
        if not has_any(cand.text, set, cache) then
            yield(cand)
        end
    end
end

function M.fini(env)
end

return M
