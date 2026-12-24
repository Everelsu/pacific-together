-- In-game Co-op Menu (UMG): Direct IP connect, custom nickname (works without Steam!), session status, and quick rescue tools.
-- Opens via F10 anywhere (and shows a clickable "[F10] CO-OP" badge in the Main Menu).
-- Uses native UMG EditableTextBox + Button polling (IsPressed edge detection) to stay 100% crash-free in UE4SS.
local UEHelpers = require("UEHelpers")
local common = require("common")
local session = require("session")
local safety = require("safety")
local ov = require("overlay")
local lang = require("lang")
local T = lang.t
local log = common.log

local M = {}
if os.getenv("PT_MUTATE") == "nocoopmenu" or os.getenv("PT_SCENARIO") then return M end

local MENU_MAP = "RB_MainMenu"
local Z = 10050
local CREAM = { R = 0.883, G = 0.915, B = 0.646 }
local DIM   = { R = 0.62,  G = 0.65,  B = 0.48 }
local AMBER = { R = 0.87,  G = 0.56,  B = 0.12 }
local BG    = { R = 0.012, G = 0.014, B = 0.012 }
local FIELD = { R = 0.04,  G = 0.05,  B = 0.045 }
local BTN   = { R = 0.06,  G = 0.075, B = 0.065 }
local DARK  = { R = 0.02,  G = 0.02,  B = 0.01 }

local function valid(o) return o ~= nil and type(o) ~= "boolean" and o:IsValid() and not o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) end
local function mapName()
    local w = UEHelpers.GetWorld()
    return valid(w) and UEHelpers.GetGameplayStatics():GetCurrentLevelName(w, true):ToString() or "none"
end
local function inMainMenu() return mapName() == MENU_MAP end

-- Clean up any stale widget after a Lua hot reload
for _, b in ipairs(FindAllOf("CanvasPanel") or {}) do
    if b:IsValid() and b:GetFName():ToString() == "PTCoopMenuRoot" then
        pcall(function() b:GetOuter():GetOuter():RemoveFromParent() end)
    end
end

local ui = nil
local isOpen = false
local statusMsg = ""
local buttons = {} -- { { btn, label, cb, wasDown, lastAt } }

local function makeText(tree, name, size, color, fontKind, spacing, justify)
    local t = StaticConstructObject(StaticFindObject("/Script/UMG.TextBlock"), tree, FName(name))
    t:SetJustification(justify or 0)
    t:SetShadowOffset({ X = 1, Y = 1 })
    t:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.6 })
    local f = t.Font
    f.Size = size
    local fo = ov.fontOf and ov.fontOf(fontKind or "body")
    if fo then f.FontObject = fo end
    if spacing then f.LetterSpacing = spacing end
    t:SetFont(f)
    t:SetColorAndOpacity({ SpecifiedColor = { R = color.R, G = color.G, B = color.B, A = 1 }, ColorUseRule = 0 })
    return t
end

local function makeButton(tree, name, labelKey, primary, cb)
    local B = StaticFindObject("/Script/UMG.Border")
    local BtnCls = StaticFindObject("/Script/UMG.Button")
    local frame = StaticConstructObject(B, tree, FName(name .. "Frame"))
    local btn = StaticConstructObject(BtnCls, tree, FName(name))
    local col = primary and AMBER or CREAM
    frame:SetBrushColor({ R = col.R, G = col.G, B = col.B, A = primary and 0.95 or 0.55 })
    frame:SetPadding({ Left = 1, Top = 1, Right = 1, Bottom = 1 })
    btn:SetBackgroundColor({ R = primary and AMBER.R or BTN.R, G = primary and AMBER.G or BTN.G, B = primary and AMBER.B or BTN.B, A = 0.95 })
    local txt = makeText(tree, name .. "Txt", 16, primary and DARK or CREAM, "body", 20, 1)
    txt:SetText(FText(T(labelKey)))
    btn:SetContent(txt)
    frame:SetContent(btn)
    local entry = { frame = frame, btn = btn, txt = txt, key = labelKey, cb = cb, wasDown = false, lastAt = 0 }
    buttons[#buttons + 1] = entry
    return entry
end

local function makeInput(tree, name, initialText, hintKey)
    local B = StaticFindObject("/Script/UMG.Border")
    local BoxCls = StaticFindObject("/Script/UMG.EditableTextBox")
    local SB = StaticFindObject("/Script/UMG.SizeBox")
    local frame = StaticConstructObject(B, tree, FName(name .. "Frame"))
    local sb = StaticConstructObject(SB, tree, FName(name .. "Size"))
    local box = StaticConstructObject(BoxCls, tree, FName(name))
    frame:SetBrushColor({ R = CREAM.R, G = CREAM.G, B = CREAM.B, A = 0.5 })
    frame:SetPadding({ Left = 1, Top = 1, Right = 1, Bottom = 1 })
    sb:SetWidthOverride(340)
    sb:SetHeightOverride(34)
    pcall(function()
        local st = box.WidgetStyle
        st.BackgroundColor = { SpecifiedColor = { R = FIELD.R, G = FIELD.G, B = FIELD.B, A = 0.95 }, ColorUseRule = 0 }
        st.ForegroundColor = { SpecifiedColor = { R = CREAM.R, G = CREAM.G, B = CREAM.B, A = 1 }, ColorUseRule = 0 }
        local fo = ov.fontOf and ov.fontOf("body")
        if fo then st.Font.FontObject = fo end
        st.Font.Size = 15
        box.WidgetStyle = st
    end)
    pcall(function() box:SetHintText(FText(T(hintKey))) end)
    pcall(function() box:SetText(FText(initialText or "")) end)
    sb:SetContent(box)
    frame:SetContent(sb)
    return frame, box
end

local function setStatus(msg)
    statusMsg = msg or ""
    if ui and valid(ui.feedback) then
        pcall(function() ui.feedback:SetText(FText(statusMsg)) end)
    end
end

local function refreshLabels()
    if not ui then return end
    pcall(function()
        ui.title:SetText(FText(T("menu.title")))
        ui.nickLbl:SetText(FText(T("menu.nick_label")))
        ui.ipLbl:SetText(FText(T("menu.ip_label")))
        ui.toolsLbl:SetText(FText(T("menu.tools_label")))
        ui.nickBox:SetHintText(FText(T("menu.nick_hint")))
        ui.ipBox:SetHintText(FText(T("menu.ip_hint")))
        for _, b in ipairs(buttons) do
            if valid(b.txt) and b.key then
                b.txt:SetText(FText(T(b.key)))
            end
        end
    end)
end

local function refreshSessionInfo()
    if not (ui and valid(ui.info)) then return end
    local st = session.status and session.status() or { role = "Solo", guests = {} }
    local line
    if st.role == "Host" then
        local gnames = {}
        for _, g in ipairs(st.guests or {}) do gnames[#gnames + 1] = g.name or "Guest" end
        local glist = #gnames > 0 and table.concat(gnames, ", ") or T("rescue.no_guests")
        line = string.format("%s (%s)  |  %s", T("rescue.role_host"), st.closed and T("rescue.closed") or T("rescue.open"), glist)
    elseif st.role == "Guest" then
        local ping = st.rttAvg and string.format("  |  %.0f ms", st.rttAvg) or ""
        line = string.format("%s  |  %s%s", T("rescue.role_guest"), st.join or "?", ping)
    else
        line = T("menu.role_solo")
    end
    pcall(function() ui.info:SetText(FText(line)) end)
    local inGame = not inMainMenu()
    local isHost = common.netMode() == "listen"
    pcall(function()
        if valid(ui.toolsBox) then ui.toolsBox:SetVisibility(inGame and 0 or 1) end
        if valid(ui.btnToggleSess.frame) then ui.btnToggleSess.frame:SetVisibility((inGame and isHost) and 0 or 1) end
        if valid(ui.btnKick.frame) then ui.btnKick.frame:SetVisibility((inGame and isHost and #(st.guests or {}) > 0) and 0 or 1) end
        if valid(ui.btnToggleSess.txt) and isHost then
            ui.btnToggleSess.txt:SetText(FText(T(st.closed and "menu.reopen_sess" or "menu.close_sess")))
        end
        if valid(ui.btnKick.txt) and isHost and st.guests and st.guests[1] then
            ui.btnKick.txt:SetText(FText(T("menu.kick_first", st.guests[1].name or "Guest")))
        end
    end)
end

local function applyInputMode(open)
    local pc = UEHelpers.GetPlayerController()
    if not valid(pc) then return end
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if open then
        pcall(function()
            pc.bShowMouseCursor = true
            wbl:SetInputMode_GameAndUIEx(pc, ui and ui.widget or nil, 0, false)
        end)
    elseif not inMainMenu() then
        pcall(function()
            pc.bShowMouseCursor = false
            wbl:SetInputMode_GameOnly(pc)
        end)
    end
end

function M.setOpen(open)
    isOpen = not not open
    if ui and valid(ui.panel) then
        pcall(function() ui.panel:SetVisibility(isOpen and 0 or 1) end)
    end
    if isOpen and ui then
        pcall(function()
            ui.nickBox:SetText(FText(session.getNickname() or ""))
            ui.ipBox:SetText(FText(session.getJoinAddress() or ""))
        end)
        refreshLabels()
        refreshSessionInfo()
    end
    applyInputMode(isOpen)
end

function M.toggle() M.setOpen(not isOpen) end

local function build()
    local pc = UEHelpers.GetPlayerController()
    if not valid(pc) then return end
    local w = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):Create(pc, StaticFindObject("/Script/UMG.UserWidget"), pc)
    if not valid(w) or not valid(w.WidgetTree) then return end
    buttons = {}
    local tree = w.WidgetTree
    local canvas = StaticConstructObject(StaticFindObject("/Script/UMG.CanvasPanel"), tree, FName("PTCoopMenuRoot"))
    tree.RootWidget = canvas

    -- Floating badge in the Main Menu ("CO-OP [F10]")
    local badgeBtn = makeButton(tree, "PTCoopBadge", "menu.badge", true, function() M.toggle() end)
    local bs = canvas:AddChildToCanvas(badgeBtn.frame)
    bs:SetAnchors({ Minimum = { X = 1, Y = 0 }, Maximum = { X = 1, Y = 0 } })
    bs:SetAlignment({ X = 1, Y = 0 })
    bs:SetPosition({ X = -28, Y = 24 })
    bs:SetSize({ X = 190, Y = 40 })
    badgeBtn.frame:SetVisibility(1)

    -- Main Co-op card (top-right / centered-right, never covers main menu buttons on the left)
    local B = StaticFindObject("/Script/UMG.Border")
    local VBox = StaticFindObject("/Script/UMG.VerticalBox")
    local HBox = StaticFindObject("/Script/UMG.HorizontalBox")
    local frame = StaticConstructObject(B, tree, FName("PTCoopFrame"))
    local inner = StaticConstructObject(B, tree, FName("PTCoopInner"))
    frame:SetBrushColor({ R = CREAM.R, G = CREAM.G, B = CREAM.B, A = 0.85 })
    frame:SetPadding({ Left = 2, Top = 2, Right = 2, Bottom = 2 })
    inner:SetBrushColor({ R = BG.R, G = BG.G, B = BG.B, A = 0.94 })
    inner:SetPadding({ Left = 24, Top = 18, Right = 24, Bottom = 20 })
    local col = StaticConstructObject(VBox, tree, FName("PTCoopCol"))
    frame:SetContent(inner); inner:SetContent(col)

    local kicker = makeText(tree, "PTCoopKicker", 12, DIM, "small", 450, 0)
    kicker:SetText(FText("PACIFIC TOGETHER  " .. common.MOD_VERSION .. "  ·  PROTO " .. common.PROTOCOL_VERSION))
    col:AddChildToVerticalBox(kicker)

    local title = makeText(tree, "PTCoopTitle", 32, CREAM, "title", 40, 0)
    title:SetText(FText(T("menu.title")))
    col:AddChildToVerticalBox(title):SetPadding({ Left = 0, Top = 4, Right = 0, Bottom = 4 })

    local info = makeText(tree, "PTCoopInfo", 14, AMBER, "body", 0, 0)
    col:AddChildToVerticalBox(info):SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 12 })

    -- Nickname section
    local nickLbl = makeText(tree, "PTNickLbl", 14, DIM, "small", 120, 0)
    nickLbl:SetText(FText(T("menu.nick_label")))
    col:AddChildToVerticalBox(nickLbl):SetPadding({ Left = 0, Top = 4, Right = 0, Bottom = 4 })

    local nickRow = StaticConstructObject(HBox, tree, FName("PTNickRow"))
    local nickFrame, nickBox = makeInput(tree, "PTNickInput", session.getNickname(), "menu.nick_hint")
    local btnSaveNick = makeButton(tree, "PTSaveNick", "menu.save_nick", false, function()
        local raw = ""
        pcall(function() raw = nickBox:GetText():ToString() end)
        local saved = session.setNickname(raw)
        if saved ~= "" then setStatus(T("menu.msg_nick_saved", saved)) else setStatus(T("menu.msg_nick_cleared")) end
    end)
    nickRow:AddChildToHorizontalBox(nickFrame):SetPadding({ Left = 0, Top = 0, Right = 8, Bottom = 0 })
    nickRow:AddChildToHorizontalBox(btnSaveNick.frame)
    col:AddChildToVerticalBox(nickRow):SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 12 })

    -- Direct IP section
    local ipLbl = makeText(tree, "PTIpLbl", 14, DIM, "small", 120, 0)
    ipLbl:SetText(FText(T("menu.ip_label")))
    col:AddChildToVerticalBox(ipLbl):SetPadding({ Left = 0, Top = 4, Right = 0, Bottom = 4 })

    local ipFrame, ipBox = makeInput(tree, "PTIpInput", session.getJoinAddress(), "menu.ip_hint")
    col:AddChildToVerticalBox(ipFrame):SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 8 })

    local ipBtns = StaticConstructObject(HBox, tree, FName("PTIpBtns"))
    local btnConnect = makeButton(tree, "PTConnect", "menu.connect", true, function()
        local rawNick, rawIp = "", ""
        pcall(function() rawNick = nickBox:GetText():ToString() end)
        pcall(function() rawIp = ipBox:GetText():ToString() end)
        if rawNick ~= "" then session.setNickname(rawNick) end
        local ok, res = session.connectDirect(rawIp)
        if ok then
            setStatus(T("menu.msg_connecting", res))
            M.setOpen(false)
        else
            setStatus(T("menu.msg_bad_ip"))
        end
    end)
    local btnDisconnect = makeButton(tree, "PTDisconnect", "menu.disconnect", false, function()
        session.disconnectDirect()
        pcall(function() ipBox:SetText(FText("")) end)
        setStatus(T("menu.msg_disconnected"))
        refreshSessionInfo()
    end)
    ipBtns:AddChildToHorizontalBox(btnConnect.frame):SetPadding({ Left = 0, Top = 0, Right = 8, Bottom = 0 })
    ipBtns:AddChildToHorizontalBox(btnDisconnect.frame)
    col:AddChildToVerticalBox(ipBtns):SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 14 })

    -- In-game tools section (hidden in Main Menu)
    local toolsBox = StaticConstructObject(VBox, tree, FName("PTToolsBox"))
    local toolsLbl = makeText(tree, "PTToolsLbl", 14, DIM, "small", 120, 0)
    toolsLbl:SetText(FText(T("menu.tools_label")))
    toolsBox:AddChildToVerticalBox(toolsLbl):SetPadding({ Left = 0, Top = 4, Right = 0, Bottom = 6 })

    local toolsRow1 = StaticConstructObject(HBox, tree, FName("PTToolsRow1"))
    local btnTp = makeButton(tree, "PTTp", "menu.tp", false, function()
        local pc = UEHelpers.GetPlayerController()
        UEHelpers.GetKismetSystemLibrary():ExecuteConsoleCommand(UEHelpers.GetWorld(), "ptrescue tp", pc)
        setStatus(T("rescue.msg_tping"))
    end)
    local btnSync = makeButton(tree, "PTSync", "menu.resync", false, function()
        local pc = UEHelpers.GetPlayerController()
        UEHelpers.GetKismetSystemLibrary():ExecuteConsoleCommand(UEHelpers.GetWorld(), "ptrescue sync", pc)
        setStatus(T("rescue.msg_resync"))
    end)
    local btnUnstick = makeButton(tree, "PTUnstick", "menu.unstick", false, function()
        local pc = UEHelpers.GetPlayerController()
        UEHelpers.GetKismetSystemLibrary():ExecuteConsoleCommand(UEHelpers.GetWorld(), "ptrescue unstick", pc)
        setStatus(T("rescue.msg_unstick"))
    end)
    toolsRow1:AddChildToHorizontalBox(btnTp.frame):SetPadding({ Left = 0, Top = 0, Right = 6, Bottom = 0 })
    toolsRow1:AddChildToHorizontalBox(btnSync.frame):SetPadding({ Left = 0, Top = 0, Right = 6, Bottom = 0 })
    toolsRow1:AddChildToHorizontalBox(btnUnstick.frame)
    toolsBox:AddChildToVerticalBox(toolsRow1):SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 6 })

    local toolsRow2 = StaticConstructObject(HBox, tree, FName("PTToolsRow2"))
    local btnToggleSess = makeButton(tree, "PTToggleSess", "menu.close_sess", false, function()
        if session.setClosed then
            local msg = session.setClosed(not session.isClosed())
            setStatus(msg)
            refreshSessionInfo()
        end
    end)
    local btnKick = makeButton(tree, "PTKick", "menu.kick_first", false, function()
        if session.kick then
            local msg = session.kick(1)
            setStatus(msg)
            refreshSessionInfo()
        end
    end)
    toolsRow2:AddChildToHorizontalBox(btnToggleSess.frame):SetPadding({ Left = 0, Top = 0, Right = 6, Bottom = 0 })
    toolsRow2:AddChildToHorizontalBox(btnKick.frame)
    toolsBox:AddChildToVerticalBox(toolsRow2):SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 10 })
    col:AddChildToVerticalBox(toolsBox)

    -- Footer: Language + Close
    local foot = StaticConstructObject(HBox, tree, FName("PTFoot"))
    local btnLang = makeButton(tree, "PTLang", "menu.lang", false, function()
        lang.toggle()
        refreshLabels()
        refreshSessionInfo()
        setStatus(T("rescue.msg_lang_switched"))
    end)
    local btnClose = makeButton(tree, "PTClose", "menu.close", false, function() M.setOpen(false) end)
    foot:AddChildToHorizontalBox(btnLang.frame):SetPadding({ Left = 0, Top = 0, Right = 8, Bottom = 0 })
    foot:AddChildToHorizontalBox(btnClose.frame)
    col:AddChildToVerticalBox(foot):SetPadding({ Left = 0, Top = 4, Right = 0, Bottom = 8 })

    local feedback = makeText(tree, "PTFeedback", 14, AMBER, "body", 0, 0)
    feedback:SetText(FText(statusMsg))
    col:AddChildToVerticalBox(feedback)

    local ps = canvas:AddChildToCanvas(frame)
    ps:SetAnchors({ Minimum = { X = 1, Y = 0.5 }, Maximum = { X = 1, Y = 0.5 } })
    ps:SetAlignment({ X = 1, Y = 0.5 })
    ps:SetPosition({ X = -36, Y = 0 })
    ps:SetAutoSize(true)
    frame:SetVisibility(1)

    w:AddToViewport(Z)
    return {
        widget = w, panel = frame, badge = badgeBtn.frame, title = title, info = info,
        nickLbl = nickLbl, nickBox = nickBox, ipLbl = ipLbl, ipBox = ipBox,
        toolsBox = toolsBox, toolsLbl = toolsLbl, btnToggleSess = btnToggleSess, btnKick = btnKick,
        feedback = feedback,
    }
end

local toggleWanted = false
local lastF7 = 0
common.onKey("F7", function()
    local t = os.clock()
    if t - lastF7 >= 0.35 then
        lastF7 = t
        toggleWanted = true
    end
end)

RegisterLoadMapPreHook(function()
    isOpen = false
    pcall(function() if ui and valid(ui.widget) then ui.widget:RemoveFromParent() end end)
    ui, buttons = nil, {}
end)

local refreshAt = 0
LoopInGameThreadWithDelay(33, function()
    local ok, err = pcall(function()
        if toggleWanted then
            toggleWanted = false
            if not (ui and valid(ui.widget) and ui.widget:IsInViewport()) then ui = build() end
            if ui then M.toggle() end
        end
        local mainMenu = inMainMenu()
        if mainMenu and not (ui and valid(ui.widget) and ui.widget:IsInViewport()) then
            ui = build()
        end
        if not (ui and valid(ui.widget)) then return end
        if valid(ui.badge) then
            ui.badge:SetVisibility(mainMenu and 0 or 1)
        end
        if not mainMenu and not isOpen then return end
        local nowT = os.clock()
        for _, b in ipairs(buttons) do
            if valid(b.btn) then
                local down = b.btn:IsPressed()
                if down and not b.wasDown and nowT - b.lastAt >= 0.25 then
                    b.lastAt = nowT
                    local okc, e = pcall(b.cb)
                    if not okc then log("PT|error coopmenu btn %s: %s", tostring(b.key), tostring(e)) end
                end
                b.wasDown = down
            end
        end
        if isOpen and nowT - refreshAt >= 1.0 then
            refreshAt = nowT
            refreshSessionInfo()
        end
    end)
    if not ok then log("PT|error coopmenu %s", tostring(err)) end
end)

return M
