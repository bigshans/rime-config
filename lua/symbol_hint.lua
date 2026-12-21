-- `/` 符号提示：
-- 输入 `/` 时列出所有符号分类（带中文名和示例），输入 `/前缀` 时按代码前缀筛选；
-- 按空格/回车或数字选中某个分类后，自动把输入补成对应的 `/代码`，再显示该分类的符号。
-- 精确输入已存在的分类代码（如 /fh）时仍由 Rime 原生 punctuator 直接显示符号。

local user_phrase = require("user_phrase")

local M = {}

local entries = {}
local exact = {}
local loaded = false

local function load_hints(env)
    if loaded then return end
    loaded = true
    entries = {}
    exact = {}
    local path = rime_api.get_user_data_dir() .. "/symbol_hints.tsv"
    local f = io.open(path, "r")
    if not f then return end
    for line in f:lines() do
        local code, label, preview, keywords = line:match("^([^\t]+)\t([^\t]*)\t([^\t]*)\t?(.*)$")
        if code and code ~= "" then
            local kw = {}
            if keywords and keywords ~= "" then
                for tok in keywords:gmatch("%S+") do
                    kw[#kw + 1] = tok
                end
            end
            entries[#entries + 1] = {
                code = code,
                label = label ~= "" and label or code,
                preview = preview or "",
                keywords = kw,
            }
            exact[code] = true
        end
    end
    f:close()
end

local function context_hint_code(env)
    local ctx = env.engine.context
    local input = ctx.input
    if not input or not input:match("^/[a-z]*$") then
        return nil
    end
    return input:sub(2)
end

local translator = {}

function translator.init(env)
    load_hints(env)
end

local function entry_matches(e, prefix)
    if e.code:sub(1, #prefix) == prefix then
        return true
    end
    for _, kw in ipairs(e.keywords or {}) do
        if kw:sub(1, #prefix) == prefix then
            return true
        end
    end
    return false
end

function translator.func(input, seg, env)
    load_hints(env)
    local prefix = context_hint_code(env)
    if prefix == nil then return end
    -- 精确匹配交给原生 punctuator；对于单字母前缀（如 /f、/j），
    -- 仍然提示更长的分类代码，方便发现 /fh、/jt 等入口。
    -- 单独输入 / 时，第一个候选给可打印的 / 本身
    if prefix == "" then
        local full_shape = env.engine.context:get_option("full_shape")
        local cand = Candidate(
            "symbol_slash",
            seg.start,
            seg._end,
            full_shape and "／" or "/",
            full_shape and "〔全角〕" or "〔半角〕")
        yield(cand)
    end
    -- 临时词操作入口放在 / 分类提示最前面
    if user_phrase.yield_temp_hints then
        user_phrase.yield_temp_hints(env.engine.context.input, seg)
    end
    local allow_longer = (exact[prefix] and #prefix == 1)
    if exact[prefix] and not allow_longer then return end
    for _, e in ipairs(entries) do
        if prefix == "" or entry_matches(e, prefix) then
            if exact[prefix] and e.code == prefix then
                goto continue
            end
            local cand = Candidate(
                "symbol_hint",
                seg.start,
                seg._end,
                e.label .. " [/" .. e.code .. "]",
                e.preview)
            yield(cand)
        end
        ::continue::
    end
end

function translator.fini(env)
end

local processor = {}

function processor.init(env)
    load_hints(env)
end

local function candidate_is_hint(cand)
    if not cand then return false end
    return cand.type == "symbol_hint"
        or (cand.text and cand.text:match("%[/[a-z0-9]+%]%s*$") ~= nil and cand.comment ~= nil)
end

local function extract_code(cand)
    if not cand or not cand.text then return nil end
    local code = cand.text:match("%[/([a-z0-9]+)%]")
    return code
end

function processor.func(key, env)
    if key:release() then return 2 end
    local ctx = env.engine.context
    local input = ctx.input
    if not input or not input:match("^/[a-z]*$") then
        return 2
    end
    local comp = ctx.composition
    if comp:empty() then return 2 end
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
    if target == nil then return 2 end

    local cand = seg:get_candidate_at(target)
    if not candidate_is_hint(cand) then return 2 end
    local code = extract_code(cand)
    if not code then return 2 end

    ctx.input = "/" .. code
    return 1 -- kAccepted
end

function processor.fini(env)
end

M.translator = translator
M.processor = processor
return M
