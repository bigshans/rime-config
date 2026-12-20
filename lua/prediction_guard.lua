-- 联想候选出现时（输入为空），方向键/翻页键/回车/空格直接放行给应用，
-- 顺便关掉当前联想候选；只有数字键或鼠标点击才会上屏联想结果，
-- 避免打完字后顺手按空格/回车把联想词也带上屏。

local M = {}

local FREE_KEYS = {
    [0xff51] = true, -- Left
    [0xff52] = true, -- Up
    [0xff53] = true, -- Right
    [0xff54] = true, -- Down
    [0xff0d] = true, -- Return
    [0xff8d] = true, -- KP_Enter
    [0x20] = true,   -- space
    [0xff80] = true, -- KP_Space
    [0xff50] = true, -- Home
    [0xff57] = true, -- End
    [0xff55] = true, -- Page_Up
    [0xff56] = true, -- Page_Down
    [0xff95] = true, -- KP_Home
    [0xff96] = true, -- KP_Left
    [0xff97] = true, -- KP_Up
    [0xff98] = true, -- KP_Right
    [0xff99] = true, -- KP_Down
    [0xff9a] = true, -- KP_Page_Up
    [0xff9b] = true, -- KP_Page_Down
    [0xff9c] = true, -- KP_End
}

function M.init(env)
end

local function is_punct(kc)
    return (kc >= 0x21 and kc <= 0x2f)
        or (kc >= 0x3a and kc <= 0x40)
        or (kc >= 0x5b and kc <= 0x60)
        or (kc >= 0x7b and kc <= 0x7e)
end

function M.func(key, env)
    if key:release() then
        return 2 -- kNoop
    end
    local kc = key.keycode
    local ctx = env.engine.context
    -- 只有“输入为空但菜单还在”才是联想候选状态
    if ctx.input ~= "" or not ctx:has_menu() then
        return 2 -- kNoop
    end
    local comp = ctx.composition
    if not comp or comp:empty() then
        return 2 -- kNoop
    end
    local back = comp:back()
    if not (back and back:has_tag("prediction")) then
        return 2 -- kNoop
    end

    if FREE_KEYS[kc] then
        comp:pop_back()
        -- kRejected：让 fcitx 把按键交给应用，而不是被候选菜单吃掉
        return 0
    end

    -- 标点键：先撤掉联想占位段，再交给后续 punctuator 正常处理，
    -- 这样一次按键就能出中文标点，不会先被联想菜单当成翻页键吃掉。
    if is_punct(kc) then
        comp:pop_back()
        return 2 -- kNoop，继续走后续 processor
    end

    return 2 -- kNoop
end

function M.fini(env)
end

return M
