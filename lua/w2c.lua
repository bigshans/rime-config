-- 以词定字（※ 标记方案）：
-- 输入词码后按 `|`（Shift+\）会得到带 ※ 标记的词候选（如 比如※），
-- 本过滤器把它拆成逐字候选（比、如），并附上辅助码提示。
-- 修复原实现的问题：
--   * 反查数据库名写死 schema_id，扩展词库下取不到辅助码而报错；
--   * valid 标记不清零，后续普通词候选也被误拆；
--   * 每字都 print 调试信息。

local db = require('db')

local W2cFilter = {}

local SPLITTER = "※"

local aux_cache = {}

local function split(str, sep)
    local t = {}
    for part in string.gmatch(str, "([^" .. sep .. "]+)") do
        t[#t + 1] = part
    end
    return t
end

local function char_iter(str)
    local chars = {}
    for _, cp in utf8.codes(str) do
        chars[#chars + 1] = utf8.char(cp)
    end
    return chars
end

local function reverseLookup(env, word)
    local cached = aux_cache[word]
    if cached ~= nil then
        return cached or nil
    end
    local code_str = db.openLookup(env.dict_name):lookup(word)
    if not code_str or code_str == "" then
        aux_cache[word] = false
        return nil
    end
    local code_list = split(code_str, " ")
    local aux = code_list[1] and split(code_list[1], ";")[2] or nil
    aux_cache[word] = aux or false
    return aux
end

function W2cFilter.init(env)
    local engine = env.engine
    local config = engine.schema.config
    -- 与 secondary_code_filter 一致：使用实际编译的词库名（zrm_pinyin.extended）
    env.dict_name = config:get_string("translator/dictionary")
        or config:get_string("schema/schema_id")
        or "zrm_pinyin"
end

function W2cFilter.func(input, env)
    local in_w2c = false
    for cand in input:iter() do
        local text = cand.text
        local is_marked = false
        if #text > 0 and text:sub(-#SPLITTER) == SPLITTER then
            is_marked = true
            text = text:sub(1, -#SPLITTER - 1)
        end

        if is_marked then
            in_w2c = true
            local chars = char_iter(text)
            if #chars > 1 then
                for _, word in ipairs(chars) do
                    local auxCode = reverseLookup(env, word)
                    local comment = " ?" .. text
                    if auxCode ~= nil then
                        comment = comment .. ";" .. auxCode
                    end
                    -- 以词定字候选的范围只用所占词的范围
                    yield(Candidate("w2c", cand.start, cand._end, word, comment))
                end
                goto continue
            end
        end

        -- 已经进入以词定字模式后，不再展示普通整词候选，避免和拆字候选混在一起
        if in_w2c then
            goto continue
        end

        if is_marked then
            -- 单字带标记时直接展示去掉标记后的字
            yield(Candidate(cand.type, cand.start, cand._end, text, cand.comment))
        else
            yield(cand)
        end
        ::continue::
    end
end

function W2cFilter.fini(env)
end

return W2cFilter
