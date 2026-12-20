-- 自造词写入真实用户词典 zrm_pinyin.user.dict.yaml（会被 extended 引入），
-- 并非动态词频；写入后在后台重新编译词库并热重载 Rime。
-- 快捷键：Ctrl+Alt+E（候选高亮时或刚上屏后 10 秒内）
-- 删除：编辑 zrm_pinyin.user.dict.yaml 或使用词库管理工具后运行 hot-reload.sh。

local M = {}

local last_commit = nil
local commit_conn = nil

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

local function user_dict_path()
    return rime_api.get_user_data_dir() .. "/zrm_pinyin.user.dict.yaml"
end

local function word_exists(word)
    local f = io.open(user_dict_path(), "r")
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
    local path = user_dict_path()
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
function translator.init(env) end
function translator.func(input, seg, env) end
function translator.fini(env) end

local processor = {}
function processor.init(env)
    if commit_conn then commit_conn:disconnect() end
    local ctx = env.engine.context
    commit_conn = ctx.commit_notifier:connect(function(c)
        local text = c:get_commit_text()
        if text and utf8.len(text) >= 2 and has_cjk(text) then
            last_commit = { text = text, ts = os.time() }
        end
    end)
end

function processor.func(key, env)
    if key:release() then return 2 end
    local kc = key.keycode
    local is_add = key:ctrl() and key:alt() and not key:shift() and not key:super()
        and (kc == 0x65 or kc == 0x45)
    if not is_add then return 2 end
    local ctx = env.engine.context
    local text = nil
    if ctx.input ~= "" and ctx:has_menu() then
        local cand = ctx:get_selected_candidate()
        if cand then text = cand.text end
    elseif last_commit and (os.time() - last_commit.ts) <= 10 then
        text = last_commit.text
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
    local composing = (ctx.input ~= "" and ctx:has_menu())
    if append_word(text) then
        trigger_hot_reload()
        notify("已添加自造词：" .. text .. "（正在重编词库）")
    elseif word_exists(text) then
        notify("自造词已存在：" .. text)
    else
        notify("添加自造词失败（词典不可写？）：" .. text)
    end
    last_commit = nil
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
