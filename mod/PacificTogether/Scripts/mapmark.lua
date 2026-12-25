-- P8 (D17): Player map markers + distinct colored 2D & 3D world waypoints.
--   * Distinct per-player color palette: Host = Sky Blue, Guest 1 = Emerald Green, Guest 2 = Amber, Guest 3 = Magenta.
--   * When a remote player is seated inside BP_PlayerCarNew, their duplicate on-foot ARC map arrow & 3D HUD marker
--     are hidden so the map shows ONE clean car arrow instead of two stacked arrows. The moment anyone exits on foot,
--     their colored player arrow appears immediately.
--   * Partner waypoints render BOTH on the 2D ARC map (MapIconComponent) AND in the 3D world (SC_GenericObjective ->
--     UMG_GenericObjective), tinted in that player's distinct color with "<nickname> <distance> m".
--   * The local player's own BP_WaypointActor is also tinted in their own color (Host Blue / Guest Green) on both
--     the 2D map and 3D HUD so Host and Guest waypoints are unmistakably distinct everywhere!
local UEHelpers = require("UEHelpers")
local common = require("common")
local safety = require("safety")
local nametag = require("nametag")
local net = require("net")
local log = common.log

local M = { HANDOVER = 3000 } -- uu, 30 m: where the name tag fades into the 3D HUD objective marker
if os.getenv("PT_MUTATE") == "nomapmark" then return M end

local ICON = "/Script/MinimapPlugin.MapIconComponent"
local HUD = "/Game/UI/NavigationSystems/SC_GenericObjective.SC_GenericObjective_C"
local WP = "/Game/UI/CarEquipment/Internal/Gobbler/BP_WaypointActor.BP_WaypointActor_C"
local XF = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
local TYPE_WAYPOINT = 0 -- EObjectiveMarkerDisplayType::Standard (solid-dot diamond, identical to BP_WaypointActor!)

local COL_HOST = { R = 0.15, G = 0.55, B = 1.0, A = 1.0 }
local GUEST_COLS = {
    { R = 0.15, G = 0.95, B = 0.30, A = 1.0 }, -- Guest 1: Emerald Green
    { R = 1.00, G = 0.65, B = 0.10, A = 1.0 }, -- Guest 2: Warm Amber
    { R = 0.95, G = 0.25, B = 0.95, A = 1.0 }, -- Guest 3: Magenta
}
local guestSlots, guestSlotCount = {}, 0
local function guestSlotOf(id)
    if not id then return 1 end
    local k = tostring(id)
    if not guestSlots[k] then
        guestSlotCount = guestSlotCount + 1
        guestSlots[k] = ((guestSlotCount - 1) % #GUEST_COLS) + 1
    end
    return guestSlots[k]
end
local function colorFor(isHost, peerId)
    if isHost then return COL_HOST end
    return GUEST_COLS[guestSlotOf(peerId)]
end

local proxyOf = {} -- full names of our own icon components the host-icon copy must leave alone
local marks = {} -- character full name -> { icon, hud, shown, text, iconVis }

local function valid(o) return o ~= nil and o:IsValid() and not o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) end

local function class(path)
    local c = StaticFindObject(path)
    if not c:IsValid() then c = LoadAsset(path) end
    return c
end

local function worldCar()
    local w = UEHelpers.GetWorld()
    if not valid(w) then return nil end
    local wn = w:GetFullName()
    for _, c in ipairs(FindAllOf("BP_PlayerCarNew_C") or {}) do
        if valid(c) and valid(c:GetWorld()) and c:GetWorld():GetFullName() == wn then return c end
    end
end

local function carIcon()
    local c = worldCar()
    return (valid(c) and valid(c.MapIcon)) and c.MapIcon or nil
end

local function isInCar(ch)
    if not valid(ch) then return false end
    local ok, p = pcall(function() return ch:GetAttachParentActor() end)
    return ok and valid(p) and p:GetClass():GetFName():ToString() == "BP_PlayerCarNew_C"
end

-- Tint a UMG_GenericObjective widget's diamond icon, off-screen arrow, and text cleanly.
local function tintObjectiveWidget(sc, col)
    if not (valid(sc) and col) then return end
    pcall(function()
        local w = sc.MainIconWidget
        if valid(w) then
            if valid(w.MainImage) then w.MainImage:SetColorAndOpacity(col) end
            if valid(w.TaskText) then
                w.TaskText:SetColorAndOpacity({ SpecifiedColor = col, ColorUseRule = 0 })
            end
        end
        local aw = sc.ArrowWidget
        if valid(aw) then
            aw:SetColorAndOpacity(col)
        end
    end)
end

-- nil until the car (and so the style to copy) exists
local function addIcon(char, col)
    local s = carIcon()
    if not s then return nil end
    local icon = char:AddComponentByClass(class(ICON), false, XF, false)
    icon.IconTexture, icon.IconMaterial_UMG, icon.IconMaterial_Canvas = s.IconTexture, s.IconMaterial_UMG, s.IconMaterial_Canvas
    icon:SetIconSize(s.IconSize, s.IconSizeUnit)
    icon:SetIconZOrder(s.IconZOrder + 1)
    icon:SetIconDrawColor(col)
    icon:SetIconRotates(true)
    icon:SetIconVisible(not isInCar(char))
    return icon
end

local function addHud(char, col)
    local c = char:AddComponentByClass(class(HUD), false, XF, false)
    c.UpdatePositionOnTick = true
    c:ActivateObjective() -- creates UMG_GenericObjective and adds it to viewport
    if valid(c.MainIconWidget) then
        c:SetMarkerVisuals(TYPE_WAYPOINT, FText(""))
        tintObjectiveWidget(c, col)
        c.MainIconWidget:SetVisibility(2) -- hidden until past HANDOVER
    end
    return c
end

local pins, pinTex = {}, nil -- senderId -> { icon, hud, pos, name, col, active, text }

local function update()
    local list = safety.active() and nametag.others() or {}
    local pc = UEHelpers.GetPlayerController()
    local cam = valid(pc) and valid(pc.PlayerCameraManager) and pc.PlayerCameraManager:GetCameraLocation()
    local seen = {}
    -- On a guest in 3-4P, the host is the peer with the lowest PlayerId among remote players.
    local hostPid = nil
    if safety.guest() then
        for _, ch in ipairs(list) do
            local ps = valid(ch) and ch.PlayerState
            local id = valid(ps) and ps.PlayerId
            if id and (hostPid == nil or id < hostPid) then hostPid = id end
        end
    end
    for _, ch in ipairs(list) do
        if valid(ch) then
            local key = ch:GetFullName()
            local ps = ch.PlayerState
            local pid = valid(ps) and ps.PlayerId or key
            local otherIsHost = safety.guest() and (#list == 1 or pid == hostPid)
            local col = colorFor(otherIsHost, pid)
            local m = marks[key] or {}
            marks[key], seen[key] = m, true
            if not valid(m.icon) then m.icon = addIcon(ch, col) end
            if not valid(m.hud) then m.hud = addHud(ch, col) end

            local seated = isInCar(ch)
            -- Hide redundant on-foot arrow on ARC map when the partner is inside the car (no stacked double arrows!).
            if valid(m.icon) then
                local wantVis = not seated
                if m.iconVis ~= wantVis then
                    m.iconVis = wantVis
                    m.icon:SetIconVisible(wantVis)
                end
                if wantVis then
                    pcall(function()
                        if not m.icon.bIconRotates then m.icon:SetIconRotates(true) end
                        m.icon:K2_SetWorldRotation({ Pitch = 0, Yaw = ch:K2_GetActorRotation().Yaw, Roll = 0 }, false, {}, true)
                    end)
                end
            end

            local w = valid(m.hud) and m.hud.MainIconWidget
            if cam and w and valid(w) then
                local l = ch:K2_GetActorLocation()
                local d = math.sqrt((cam.X - l.X) ^ 2 + (cam.Y - l.Y) ^ 2 + (cam.Z - l.Z) ^ 2)
                local show = (not seated) and (d > M.HANDOVER)
                if show then
                    local text = (valid(ps) and ps:GetPlayerName():ToString() or "") .. " " .. math.floor(d / 100 + 0.5) .. " m"
                    if text ~= m.text then m.text = text; w.TaskText:SetText(FText(text)) end
                    w.ObjectiveText:SetVisibility(0)
                    tintObjectiveWidget(m.hud, col)
                end
                if show ~= m.shown then m.shown = show; w:SetVisibility(show and 0 or 2) end
            end
        end
    end
    -- Partner left or session ended: remove player markers
    for key, m in pairs(marks) do
        if not seen[key] then
            if valid(m.hud) then m.hud:DeactivateObjective(false); m.hud:K2_DestroyComponent(m.hud) end
            if valid(m.icon) then m.icon:K2_DestroyComponent(m.icon) end
            marks[key] = nil
        end
    end

    -- Refresh live distance & color tint on active 3D partner waypoints
    if cam then
        for _, p in pairs(pins) do
            if p.active and valid(p.hud) and valid(p.hud.MainIconWidget) and p.pos then
                local dx, dy, dz = cam.X - p.pos.X, cam.Y - p.pos.Y, cam.Z - p.pos.Z
                local distM = math.floor(math.sqrt(dx * dx + dy * dy + dz * dz) / 100 + 0.5)
                local label = (p.name ~= "" and (p.name .. " ") or "") .. tostring(distM) .. " m"
                if label ~= p.text then
                    p.text = label
                    pcall(function() p.hud.MainIconWidget.TaskText:SetText(FText(label)) end)
                end
                pcall(function()
                    p.hud.MainIconWidget.ObjectiveText:SetVisibility(0)
                    p.hud.MainIconWidget:SetVisibility(0)
                end)
                tintObjectiveWidget(p.hud, p.col)
            end
        end
    end
end

-- ARC map terrain recapture on guest once level streams in
local RECAPTURE = { 30 }
local captureSeen, captureDone = nil, 0

-- ARC Waypoints (2D map pin + 3D world HUD diamond, color-coded per player!)
local wp = { sent = nil, got = nil, pending = {} }

local function localPlayerName()
    local pc = UEHelpers.GetPlayerController()
    local ps = valid(pc) and pc.PlayerState
    if valid(ps) then
        local ok, nm = pcall(function() return ps:GetPlayerName():ToString() end)
        if ok and nm and nm ~= "" then return nm:gsub("[|\r\n]", "") end
    end
    return safety.guest() and "Guest" or "Host"
end

local function waypoint()
    local w = UEHelpers.GetWorld()
    if not valid(w) then return nil end
    local wn = w:GetFullName()
    for _, a in ipairs(FindAllOf("BP_WaypointActor_C") or {}) do
        if valid(a) and valid(a:GetWorld()) and a:GetWorld():GetFullName() == wn then return a end
    end
end

local function wpState(a)
    if not a then return "none" end
    local l = a:K2_GetActorLocation()
    local role = safety.guest() and "G" or "H"
    return string.format("%s|%s|%.0f %.0f %.0f", role, localPlayerName(), l.X, l.Y, l.Z)
end

local function pinTexture()
    if valid(pinTex) then return pinTex end
    for _, t in ipairs(FindAllOf("Texture2D") or {}) do
        if valid(t) and t:GetFName():ToString() == "Map-Pin" then pinTex = t; return t end
    end
end

local function hidePartnerPin(id)
    local p = pins[id]
    if not p then return end
    p.active = false
    if valid(p.icon) then pcall(function() p.icon:SetIconVisible(false) end) end
    if valid(p.hud) then
        pcall(function()
            if valid(p.hud.MainIconWidget) then p.hud.MainIconWidget:SetVisibility(2) end
            p.hud:DeactivateObjective(false)
        end)
    end
end

-- Show partner's waypoint BOTH on the 2D ARC map AND as a tinted 3D world HUD diamond with name + distance!
local function showPartnerPin(id, isHost, pname, x, y, z)
    local s, tex, h = carIcon(), pinTexture(), FindFirstOf("BP_GobblerMapBounds_C")
    if not (s and tex and valid(h)) then return false end
    local col = colorFor(isHost, id)
    local p = pins[id] or {}
    pins[id] = p

    if not valid(p.icon) then
        p.icon = h:AddComponentByClass(class(ICON), true, XF, false)
        proxyOf[p.icon:GetFullName()] = true
    end
    p.icon:SetIconTexture(tex)
    p.icon:ResetIconMaterialForUMG()
    p.icon:ResetIconMaterialForCanvas()
    p.icon:K2_SetWorldLocationAndRotation({ X = x, Y = y, Z = z }, { Pitch = 0, Yaw = 0, Roll = 0 }, false, {}, true)
    p.icon:SetIconSize(s.IconSize, s.IconSizeUnit)
    p.icon:SetIconZOrder(s.IconZOrder + 2)
    p.icon:SetIconDrawColor(col)
    p.icon:SetIconVisible(true)

    -- 3D world HUD marker (same SC_GenericObjective used by BP_WaypointActor, tinted to player's distinct color)
    if not valid(p.hud) then
        p.hud = h:AddComponentByClass(class(HUD), true, XF, false)
        p.hud.UpdatePositionOnTick = true
    end
    pcall(function()
        p.hud:K2_SetWorldLocationAndRotation({ X = x, Y = y, Z = z + 150 }, { Pitch = 0, Yaw = 0, Roll = 0 }, false, {}, true)
        p.hud:ActivateObjective()
        p.hud:SetMarkerVisuals(TYPE_WAYPOINT, FText(pname ~= "" and pname or (isHost and "Host" or "Guest")))
        if valid(p.hud.MainIconWidget) then
            p.hud.MainIconWidget:SetVisibility(0)
            p.hud.MainIconWidget.ObjectiveText:SetVisibility(0)
        end
        tintObjectiveWidget(p.hud, col)
    end)

    p.pos = { X = x, Y = y, Z = z }
    p.name = pname or ""
    p.col = col
    p.active = true
    p.text = nil
    return true
end

local function applyPartner(id, s)
    if s == "none" then
        hidePartnerPin(id)
        return true
    end
    -- New format: "H|Name|x y z" or "G|Name|x y z"; backward compatible with legacy "x y z"
    local role, pname, xs, ys, zs = s:match("^([HG])|([^|]*)|(%S+) (%S+) (%S+)$")
    local isHost = (role == "H")
    if not zs then
        xs, ys, zs = s:match("^(%S+) (%S+) (%S+)$")
        isHost = safety.guest()
        pname = isHost and "Host" or "Guest"
    end
    if not zs then return true end
    return showPartnerPin(id, isHost, pname, tonumber(xs), tonumber(ys), tonumber(zs))
end

net.share("g.map.wp", function(_, s, from)
    if not safety.active() then return end
    wp.pending[from] = s
    if applyPartner(from, s) then wp.pending[from] = nil end
    log("PT|mapmark partner waypoint %s from=%s", s, tostring(from))
end)

local function waypointTick()
    if not safety.active() then wp.sent, wp.got, wp.pending = nil, nil, {}; return end
    for id, p in pairs(wp.pending) do if applyPartner(id, p) then wp.pending[id] = nil end end
    local own = waypoint()
    if own then
        local myCol = colorFor(not safety.guest(), "local")
        if valid(own.MapIcon) then pcall(function() own.MapIcon:SetIconDrawColor(myCol) end) end
        if valid(own.SC_GenericObjective) then tintObjectiveWidget(own.SC_GenericObjective, myCol) end
    end
    local s = wpState(own)
    if s ~= wp.sent then
        wp.sent = s
        if s ~= wp.got then net.send("g.map.wp", s); log("PT|mapmark waypoint sent %s", s) end
        wp.got = nil
    end
end

if os.getenv("PT_MUTATE") ~= "nowaypoint" then
    LoopInGameThreadWithDelay(500, function()
        local ok, err = pcall(waypointTick)
        if not ok then log("PT|error mapmark waypoint %s", tostring(err)) end
    end)
end

-- Sync host's ARC map world icons (junctions, buildings, gateways) to guest
local SKIP = { ["Car_-_Key"] = true, ["Map-Pin"] = true }
local hostIcons, applied, sentIcons, sentAt, proxies, holder = nil, nil, nil, nil, {}, nil
local hid, missing = {}, {}
local DEFAULT_MAT = { ["/MinimapPlugin/Materials/Icons/M_UMG_MapIcon.M_UMG_MapIcon"] = true, ["/MinimapPlugin/Materials/Icons/M_Canvas_MapIcon.M_Canvas_MapIcon"] = true }
local function path(o) return valid(o) and (o:GetFullName():gsub("^%S+ ", "")) or "" end
local function mat(o) local p = path(o); return DEFAULT_MAT[p] and "" or p end
local function eachIcon(fn)
    for _, c in ipairs(FindAllOf("MapIconComponent") or {}) do
        if valid(c) and not proxyOf[c:GetFullName()] then
            local t = c.IconTexture
            if not SKIP[valid(t) and t:GetFName():ToString() or "?"] then fn(c) end
        end
    end
end
local function hostList()
    local L = {}
    eachIcon(function(c)
        if c:IsIconVisible() and not c:GetFullName():find("/Engine/Transient", 1, true) then
            local l = c:K2_GetComponentLocation()
            local function add(tex, col, size, z)
                L[#L + 1] = table.concat({ path(tex), mat(c.IconMaterial_UMG), mat(c.IconMaterial_Canvas),
                    string.format("%.0f|%.0f|%.0f|%.0f|%d|%d|%.2f|%.2f|%.2f|%.2f|%s|%.0f|%d", l.X, l.Y, l.Z, size, c.IconSizeUnit,
                        z, col.R, col.G, col.B, col.A, tostring(c.bIconRotates), c:K2_GetComponentRotation().Yaw, c.IconFogInteraction) }, "|")
            end
            add(c.IconTexture, c.IconDrawColor, c.IconSize, c.IconZOrder)
            for i = 0, c:GetIconLayerCount() - 1 do
                local t = c:GetIconTextureForLayer(i)
                if c:IsIconVisibleForLayer(i) and valid(t) then
                    add(t, c:GetIconDrawColorForLayer(i), c.IconSize * c:GetIconScaleForLayer(i).X, c.IconZOrder + i + 1)
                end
            end
        end
    end)
    table.sort(L)
    return table.concat(L, "\n")
end
local function asset(p)
    if p == "" or missing[p] then return nil end
    local o = StaticFindObject(p)
    if not o:IsValid() then pcall(LoadAsset, p); o = StaticFindObject(p) end
    if not o:IsValid() then missing[p] = true; return nil end
    return o
end
local function proxy(i)
    if valid(proxies[i]) then return proxies[i] end
    if not valid(holder) then holder = FindFirstOf("BP_GobblerMapBounds_C") end
    if not valid(holder) then return nil end
    local c = holder:AddComponentByClass(class(ICON), true, XF, false)
    proxies[i], proxyOf[c:GetFullName()] = c, true
    return c
end
local function applyIcons()
    local i = 0
    for line in (hostIcons .. "\n"):gmatch("(.-)\n") do
        local f = {}
        for x in (line .. "|"):gmatch("(.-)|") do f[#f + 1] = x end
        if #f >= 16 then
            local c = proxy(i + 1)
            if not c then return false end
            i = i + 1
            local tex, mu, mc = asset(f[1]), asset(f[2]), asset(f[3])
            if tex then c:SetIconTexture(tex) end
            if mu then c:SetIconMaterialForUMG(mu) else c:ResetIconMaterialForUMG() end
            if mc then c:SetIconMaterialForCanvas(mc) else c:ResetIconMaterialForCanvas() end
            c:K2_SetWorldLocationAndRotation({ X = tonumber(f[4]), Y = tonumber(f[5]), Z = tonumber(f[6]) }, { Pitch = 0, Yaw = tonumber(f[15]), Roll = 0 }, false, {}, true)
            c:SetIconSize(tonumber(f[7]), tonumber(f[8]))
            c:SetIconZOrder(tonumber(f[9]))
            c:SetIconDrawColor({ R = tonumber(f[10]), G = tonumber(f[11]), B = tonumber(f[12]), A = tonumber(f[13]) })
            c:SetIconRotates(f[14] == "true")
            c:SetIconFogInteraction(tonumber(f[16]))
            c:SetIconVisible(true)
        end
    end
    for j = i + 1, #proxies do if valid(proxies[j]) then proxies[j]:SetIconVisible(false) end end
    log("PT|mapmark guest map draws %d host icons", i)
    return true
end
local function restoreIcons()
    for _, c in pairs(hid) do if valid(c) then c:SetIconVisible(true) end end
    for _, c in ipairs(proxies) do if valid(c) then c:SetIconVisible(false) end end
    hid = {}
end
local function iconTick()
    if not safety.active() then
        if next(hid) then restoreIcons() end
        hostIcons, applied, sentIcons = nil, nil, nil
        return
    end
    if not safety.guest() then
        local msg = hostList()
        if msg ~= sentIcons or os.clock() - (sentAt or 0) >= 10 then sentIcons, sentAt = msg, os.clock(); net.toGuests("g.map.icons", msg) end
        return
    end
    if not hostIcons then return end
    eachIcon(function(c) if c:IsIconVisible() then c:SetIconVisible(false); hid[c:GetFullName()] = c end end)
    if hostIcons ~= applied and applyIcons() then applied = hostIcons end
end
net.on("g.map.icons", function(_, msg) if safety.guest() then hostIcons = msg end end)
if os.getenv("PT_MUTATE") ~= "noicons" then
    LoopInGameThreadWithDelay(2000, function()
        local ok, err = pcall(iconTick)
        if not ok then log("PT|error mapmark icons %s", tostring(err)) end
    end)
end

RegisterLoadMapPreHook(function()
    marks, captureSeen, captureDone = {}, nil, 0
    wp.sent, wp.got, wp.pending, pins = nil, nil, {}, {}
    guestSlots, guestSlotCount = {}, 0
    hostIcons, applied, sentIcons, proxies, holder, hid = nil, nil, nil, {}, nil, {}
    proxyOf = {}
end)

LoopInGameThreadWithDelay(250, function()
    local ok, err = pcall(update)
    if not ok then log("PT|error mapmark %s", tostring(err)) end
end)
LoopInGameThreadWithDelay(1000, function()
    if not safety.guest() or captureDone >= #RECAPTURE then return end
    local ok, err = pcall(function()
        local b = FindFirstOf("BP_GobblerMapBounds_C")
        if not (b and b:IsValid()) then return end
        captureSeen = captureSeen or os.clock()
        if os.clock() - captureSeen >= RECAPTURE[captureDone + 1] then
            captureDone = captureDone + 1
            b:RecaptureMinimap()
            log("PT|mapmark guest map recaptured n=%d", captureDone)
        end
    end)
    if not ok then log("PT|error mapmark recapture %s", tostring(err)) end
end)

return M
