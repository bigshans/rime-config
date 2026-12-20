local db = require('./db')

-- 自然码辅码保留

local function my_split(inputstr, sep)
    if sep == nil then
        sep = '%s'
    end
    local t = {}
    for str in string.gmatch(inputstr, '([^' .. sep .. ']+)') do
        table.insert(t, str)
    end
    return t
end

local SecondaryFilter = {}

function SecondaryFilter.init(env)
    local engine = env.engine
    local config = engine.schema.config

    -- 获取方案关联的词库名，如果没定义则回退到 schema_id
    local dict_name = config:get_string('translator/dictionary') or config:get_string('schema/schema_id')
    env.dict_name = dict_name
end

local codeCache = {}

local function reverseLookup(env, word)
    local cached = codeCache[word]
    if cached ~= nil then
        return cached or nil
    end
    local code_str = db.openLookup("zrm_pinyin.extended"):lookup(word)
    if not code_str or code_str == '' then
        codeCache[word] = false
        return nil
    end

    local code_list = my_split(code_str, ' ')
    local c = my_split(code_list[1], ';')
    local result = #c == 1 and c[1] or c[2]
    codeCache[word] = result or false
    return result
end

-- 判断一个字符是否为中文（CJK Unified Ideographs 范围）
local function isChineseChar(ch)
    local code = utf8.codepoint(ch)
    return (code >= 0x4E00 and code <= 0x9FFF)
        or (code >= 0x3400 and code <= 0x4DBF) -- 扩展A
        or (code >= 0x20000 and code <= 0x2A6DF) -- 扩展B
        or (code >= 0x2A700 and code <= 0x2B73F) -- 扩展C
        or (code >= 0x2B740 and code <= 0x2B81F) -- 扩展D
        or (code >= 0x2B820 and code <= 0x2CEAF) -- 扩展E
end

function SecondaryFilter.func(input, env)
    for cand in input:iter() do
        local dtype = cand:get_dynamic_type()
        if dtype == 'Simple' then
            yield(cand)
            goto continue
        end
        local codeComment = cand.comment
        local comment = cand.comment
        local textlen = utf8.len(cand.text)
        local commentlen = utf8.len(comment)
        if textlen >= 2 or commentlen == 0 then
            local auxCodes = {}
            local buffer = ''

            for _, c in utf8.codes(cand.text) do
                local ch = utf8.char(c)
                local code = reverseLookup(env, ch)

                if code then
                    -- 之前的 buffer 要先放进去
                    if buffer ~= '' then
                        table.insert(auxCodes, buffer)
                        buffer = ''
                    end
                    table.insert(auxCodes, code)
                else
                    if isChineseChar(ch) then
                        -- 遇到中文，但 reverseLookup 没返回编码
                        if buffer ~= '' then
                            table.insert(auxCodes, buffer)
                            buffer = ''
                        end
                        table.insert(auxCodes, ch)
                    else
                        -- 是非中文字符，缓存起来
                        buffer = buffer .. ch
                    end
                end
            end

            -- 把最后的 buffer 放进去
            if buffer ~= '' then
                table.insert(auxCodes, buffer)
            end

            local aux_str = auxCodes[1]
            -- 拼接最终结果
            if #auxCodes ~= 1 then
                aux_str = table.concat(auxCodes, ',')
            end
            if aux_str ~= cand.text then
                codeComment = ';' .. aux_str
            end
        else
            if commentlen == 0 then
                yield(cand)
                goto continue
            end
            local sp = my_split(comment, ';')
            if #sp <= 1 then
                yield(cand)
                goto continue
            end
            local prefix = my_split(sp[1], '%s')
            table.remove(prefix, #prefix)
            if not noAux then
                codeComment = ';' .. sp[2]
            end
        end

        -- 處理 simplifier
        if dtype == 'Shadow' then
            local shadowText = cand.text
            local originalCand = cand:get_genuine()
            -- 单字 Shadow（简繁转换后）按转换后的字重新取辅助码，避免沿用原繁体字的辅码
            if (utf8.len(shadowText) or 0) == 1 then
                local aux = reverseLookup(env, shadowText)
                if aux then
                    codeComment = ';' .. aux
                end
            end
            -- 直接 yield 新对象，不要赋值给 cand
            yield(ShadowCandidate(originalCand, originalCand.type, shadowText, codeComment))
        else
            -- 3. 直接修改现有 Candidate 的 comment 属性
            cand.comment = codeComment
            yield(cand)
        end
        ::continue::
    end
end

function SecondaryFilter.fini(env)
end

return SecondaryFilter
