-- 简体模式下隐藏「简繁转换后仍残留的繁体原候选」，
-- 避免同一位置同时出现 于/於、后/後 这类繁简重复候选。
-- 繁體模式下（simplification 关闭）不做过滤，繁体字仍可正常使用。

local M = {}
local trad = nil
local cache = {}

local function load_trad(env)
    if trad then return end
    trad = {}
    local path = rime_api.get_user_data_dir() .. "/trad_chars.txt"
    local f = io.open(path, "r")
    if not f then return end
    local data = f:read("*a")
    f:close()
    for _, cp in utf8.codes(data) do
        if cp ~= 10 and cp ~= 13 then
            trad[utf8.char(cp)] = true
        end
    end
end

local function has_trad(text)
    local cached = cache[text]
    if cached ~= nil then return cached end
    local result = false
    for _, cp in utf8.codes(text) do
        if trad[utf8.char(cp)] then
            result = true
            break
        end
    end
    cache[text] = result
    return result
end

function M.init(env)
    load_trad(env)
end

function M.func(input, env)
    if not env.engine.context:get_option("simplification") or not trad then
        for cand in input:iter() do
            yield(cand)
        end
        return
    end
    for cand in input:iter() do
        if not has_trad(cand.text) then
            yield(cand)
        end
    end
end

function M.fini(env)
end

return M
