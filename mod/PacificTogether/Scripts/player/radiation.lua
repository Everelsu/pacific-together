-- Radiation Sync v3 (player/radiation.lua):
--   1. Zone & world radiation volumes (BP_VolCascade_Radiation_C):
--      * Uses deferred spawning (BeginDeferredActorSpawnFromClass -> set Radius/Falloff/MaxLocalRadiation/Shape ->
--        FinishSpawningActor -> UpdateInfluenceZone + UpdateDecal(false) + Update Point Light) so BP_HazardManager
--        registers the influence immediately AND the green radiation light uses the native FC_RadVFX_LightIntensity curve
--        (no blinding green wash on the car roof!).
--      * Loads BP_VolCascade_Radiation_C via LoadAsset when not yet resident (fixes RB_Garage completely!).
--   2. Held Anchor radiation (BOTH ways, 5 Hz / 200 ms):
--      * NEVER zeroes out the guest's OWN held BP_HandManifestation_Anchor_C's attached RadActor!
--      * Host streams its held anchor's RadActor at 5 Hz (g.rad.held) so walking near Guest immediately irradiates Guest.
--      * Guest streams its held anchor's RadActor at 5 Hz (g.rad.held) so Host (and other guests) immediately get
--        irradiated when Guest carries a hot anchor nearby!
-- Inert outside a session (Q7). Mutation norad switches the module off.
local UEHelpers = require("UEHelpers")
local common = require("common")
local net = require("net")
local safety = require("safety")
local log = common.log

local M = { enabled = os.getenv("PT_MUTATE") ~= "norad" }
local CLS = "/Game/Systems/VolumeCascade/BP_VolCascade_Radiation.BP_VolCascade_Radiation_C"
local function valid(o) return o ~= nil and o:IsValid() and not o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) end

local radClsCache = nil
local function radClass()
    if valid(radClsCache) then return radClsCache end
    local c = StaticFindObject(CLS)
    if not valid(c) then pcall(LoadAsset, CLS); c = StaticFindObject(CLS) end
    if valid(c) then radClsCache = c; return c end
    return nil
end

local function isLocalHeldAnchorVol(o)
    local ok, par = pcall(function() return o:GetAttachParentActor() end)
    return ok and valid(par) and par:GetClass():GetFName():ToString() == "BP_HandManifestation_Anchor_C"
end

local function isWorldAnchorVol(o)
    local ok, par = pcall(function() return o:GetAttachParentActor() end)
    return ok and valid(par) and par:GetClass():GetFName():ToString() == "BP_WorldManifestation_Anchor_C"
end

local function activateVolume(a, radius, falloff, maxRad)
    if not valid(a) then return end
    pcall(function()
        if radius then a.Radius = radius end
        if falloff then a["Falloff Size"] = falloff end
        if maxRad then a["Max Local Radiation"] = maxRad end
        a:Construct(false)
        local inf = a.Influence_LocalRadiation
        if valid(inf) then
            a:UpdateInfluenceZone(inf)
            inf.MaxEffect = a["Max Local Radiation"] or 0
            inf:SetUnscaledRadius(a.Radius or 250.0, a["Falloff Size"] or 50.0)
            inf:SetActive(true, false)
            if inf.SetCollisionEnabled then pcall(function() inf:SetCollisionEnabled(1) end) end
        end
        a:UpdateDecal(false)
        a["Update Point Light"](a)
    end)
end

local mine = {}       -- addr -> true for world volumes spawned by g.rad.vols
local heldUntil = {}
local remoteHeld = {} -- pidStr -> BP_VolCascade_Radiation_C spawned for a remote player's carried anchor
RegisterLoadMapPreHook(function() mine, remoteHeld, heldUntil, radClsCache = {}, {}, {}, nil end)

local function isRemoteHeldVol(o)
    local addr = o:GetAddress()
    for _, v in pairs(remoteHeld) do
        if valid(v) and v:GetAddress() == addr then return true end
    end
    return false
end

local function worldVolumes()
    local r = {}
    for _, o in ipairs(FindAllOf("BP_VolCascade_Radiation_C") or {}) do
        if valid(o) and (o["Max Local Radiation"] or 0) > 0
            and not isLocalHeldAnchorVol(o) and not isRemoteHeldVol(o) then
            r[#r + 1] = o
        end
    end
    return r
end

local function localHeldAnchorVol()
    for _, a in ipairs(FindAllOf("BP_HandManifestation_Anchor_C") or {}) do
        if valid(a) and not a:GetFullName():find("/Engine/Transient", 1, true) then
            local ok, r = pcall(function() return a.RadActor end)
            if ok and valid(r) and (r["Max Local Radiation"] or 0) > 0 then return r end
        end
    end
    return nil
end

local function spawnDeferred(cls, world, x, y, z, yaw, radius, falloff, maxRad, shape, bx, by, bz, fx, fy, fz, isAnchor)
    local gs = UEHelpers.GetGameplayStatics()
    if not (valid(cls) and valid(world) and valid(gs)) then return nil end
    local xf = {
        Rotation = { X = 0, Y = 0, Z = math.sin(math.rad(yaw or 0) * 0.5), W = math.cos(math.rad(yaw or 0) * 0.5) },
        Translation = { X = x, Y = y, Z = z },
        Scale3D = { X = 1, Y = 1, Z = 1 },
    }
    local a = nil
    local ok = pcall(function()
        a = gs:BeginDeferredActorSpawnFromClass(world, cls, xf, 1, nil)
        if not valid(a) then return end
        a.Radius = radius or 350.0
        a["Falloff Size"] = falloff or 50.0
        a["Max Local Radiation"] = maxRad or 0.25
        a.Shape = shape or 0
        if bx then a.BoxShapeSize = { X = bx, Y = by, Z = bz } end
        if fx then a.BoxShapeFalloff = { X = fx, Y = fy, Z = fz } end
        gs:FinishSpawningActor(a, xf)
    end)
    if not (ok and valid(a)) then
        -- Fallback to standard SpawnActor if deferred spawn unavailable
        a = world:SpawnActor(cls, { X = x, Y = y, Z = z }, { Pitch = 0, Yaw = yaw or 0, Roll = 0 })
        if not valid(a) then return nil end
        a.Radius = radius or 350.0
        a["Falloff Size"] = falloff or 50.0
        a["Max Local Radiation"] = maxRad or 0.25
        a.Shape = shape or 0
        if bx then a.BoxShapeSize = { X = bx, Y = by, Z = bz } end
        if fx then a.BoxShapeFalloff = { X = fx, Y = fy, Z = fz } end
    end
    activateVolume(a, radius or 350.0, falloff or 50.0, maxRad or 0.25)
    if isAnchor then
        pcall(function() a["Remove Spawned Scan Colliders"](a) end)
        -- Carried anchors use their own warm/red/purple PointLight (BP_HandManifestation_Anchor); keep rad point light off!
        pcall(function()
            if valid(a.PointLight) then a.PointLight:SetIntensity(0.0); a.PointLight:SetVisibility(false, false) end
        end)
    end
    return a
end

-- ---------------------------------------------------------------- 1) World / Zone radiation volumes (Host -> Guests)

local function describeWorld()
    local list = {}
    for _, o in ipairs(worldVolumes()) do
        local l, rot, b, f = o:K2_GetActorLocation(), o:K2_GetActorRotation(), o.BoxShapeSize, o.BoxShapeFalloff
        list[#list + 1] = string.format("%.0f %.0f %.0f %.1f %.1f %.1f %.4f %d %.1f %.1f %.1f %.1f %.1f %.1f", l.X, l.Y, l.Z, rot.Yaw,
            o.Radius, o["Falloff Size"], o["Max Local Radiation"], o.Shape, b.X, b.Y, b.Z, f.X, f.Y, f.Z)
    end
    return table.concat(list, ";")
end

net.on("g.rad.vols", function(_, data)
    if not (M.enabled and safety.guest()) then return end
    local cls, hm = radClass(), FindFirstOf("BP_HazardManager_C")
    if not (valid(cls) and valid(hm)) then return end
    local have, matched, missing = worldVolumes(), {}, {}
    local locs = {}
    for i, o in ipairs(have) do locs[i] = o:K2_GetActorLocation() end
    for entry in (data or ""):gmatch("[^;]+") do
        local n = {}
        for v in entry:gmatch("%S+") do n[#n + 1] = tonumber(v) end
        if #n >= 14 then
            local known = false
            for i, l in ipairs(locs) do
                if math.abs(l.X - n[1]) < 100 and math.abs(l.Y - n[2]) < 100 and math.abs(l.Z - n[3]) < 100 then
                    known = true; matched[i] = true
                    -- Keep intensity/radius & InfluenceShapeComponent active if host volume changed or influence drifted
                    local o = have[i]
                    local infMax = -1
                    pcall(function() if valid(o.Influence_LocalRadiation) then infMax = o.Influence_LocalRadiation.MaxEffect or -1 end end)
                    if math.abs((o.Radius or 0) - n[5]) > 20 or math.abs((o["Max Local Radiation"] or 0) - n[7]) > 0.01 or math.abs(infMax - n[7]) > 0.01 then
                        activateVolume(o, n[5], n[6], n[7])
                    end
                    break
                end
            end
            if not known then missing[#missing + 1] = n end
        end
    end
    for _, n in ipairs(missing) do
        local moved = false
        for i, o in ipairs(have) do
            if not matched[i] and mine[o:GetAddress()] and math.abs((o.Radius or 0) - n[5]) < 15 and math.abs((o["Max Local Radiation"] or 0) - n[7]) < 0.01 then
                matched[i], moved = true, pcall(function()
                    o:K2_SetActorLocation({ X = n[1], Y = n[2], Z = n[3] }, false, {}, true)
                    o:UpdateInfluenceZone(o.Influence_LocalRadiation)
                    o["Update Point Light"](o)
                end)
                break
            end
        end
        if not moved then
            local a = spawnDeferred(cls, hm:GetWorld(), n[1], n[2], n[3], n[4], n[5], n[6], n[7], n[8], n[9], n[10], n[11], n[12], n[13], n[14], false)
            if valid(a) then
                mine[a:GetAddress()] = true
                log("PT|radiation guest volume at %.0f %.0f %.0f r=%.0f max=%.2f", n[1], n[2], n[3], n[5], n[7])
            end
        end
    end
    for i, o in ipairs(have) do
        if not matched[i] then
            local l = locs[i]
            if mine[o:GetAddress()] then
                mine[o:GetAddress()] = nil
                pcall(function() o["Max Local Radiation"] = 0; o:UpdateInfluenceZone(o.Influence_LocalRadiation); o:K2_DestroyActor() end)
                log("PT|radiation guest volume off at %.0f %.0f %.0f (not on the host)", l.X, l.Y, l.Z)
            elseif not isWorldAnchorVol(o) then
                pcall(function() o["Max Local Radiation"] = 0; o:UpdateInfluenceZone(o.Influence_LocalRadiation) end)
                log("PT|radiation guest volume off at %.0f %.0f %.0f (not on the host)", l.X, l.Y, l.Z)
            end
        end
    end
end)

-- ---------------------------------------------------------------- 2) Held Anchor radiation (5 Hz, BOTH ways Host <-> Guest!)

local function destroyRemoteHeld(pid)
    local a = remoteHeld[pid]
    remoteHeld[pid], heldUntil[pid] = nil, nil
    if valid(a) then
        pcall(function() a["Max Local Radiation"] = 0; a:UpdateInfluenceZone(a.Influence_LocalRadiation); a:K2_DestroyActor() end)
    end
end

local function applyRemoteHeld(pid, data)
    if data == "off" then destroyRemoteHeld(pid); return end
    local x, y, z, rad, fall, maxr = data:match("^([%d%.%-]+)|([%d%.%-]+)|([%d%.%-]+)|([%d%.%-]+)|([%d%.%-]+)|([%d%.%-]+)$")
    x, y, z, rad, fall, maxr = tonumber(x), tonumber(y), tonumber(z), tonumber(rad), tonumber(fall), tonumber(maxr)
    if not (x and y and z and rad and fall and maxr) then return end
    heldUntil[pid] = os.clock() + 6
    local a = remoteHeld[pid]
    if valid(a) then
        pcall(function()
            a:K2_SetActorLocation({ X = x, Y = y, Z = z }, false, {}, true)
            if math.abs((a.Radius or 0) - rad) > 1 or math.abs((a["Falloff Size"] or 0) - fall) > 1 or math.abs((a["Max Local Radiation"] or 0) - maxr) > 0.005 then
                a.Radius, a["Falloff Size"], a["Max Local Radiation"] = rad, fall or 50, maxr
            end
            a:UpdateInfluenceZone(a.Influence_LocalRadiation)
        end)
        return
    end
    local cls, w = radClass(), UEHelpers.GetWorld()
    if not (valid(cls) and valid(w)) then return end
    local created = spawnDeferred(cls, w, x, y, z, 0, rad, fall or 50, maxr, 0, 0, 0, 0, 0, 0, 0, true)
    if valid(created) then
        remoteHeld[pid] = created
        log("PT|radiation remote held anchor vol pid=%s at %.0f %.0f %.0f r=%.0f max=%.2f", pid, x, y, z, rad, maxr)
    end
end

net.on("g.rad.held", function(pc, data)
    if not (M.enabled and safety.active()) then return end
    local pid, body = data:match("^([^:]+):(.*)$")
    if not pid then pid, body = "host", data end
    if common.netMode() == "listen" then
        -- Guest sent its held anchor radiation -> apply on Host AND relay to other guests!
        local gpid = pc and tostring(pc:GetAddress()) or "guest"
        pcall(applyRemoteHeld, gpid, body)
        local relay = gpid .. ":" .. body
        for _, g in ipairs(net.guests()) do
            if not pc or g:GetAddress() ~= pc:GetAddress() then pcall(net.toGuest, g, "g.rad.held", relay) end
        end
    elseif safety.guest() then
        pcall(applyRemoteHeld, pid, body)
    end
end)

local lastSent, sentAt = nil, -99
local lastHeldSent, heldSentAt = nil, -99
local radDiagAt = -99
RegisterLoadMapPostHook(function() lastSent, lastHeldSent, radDiagAt = nil, nil, -99 end)

-- Fix UE4 NM_Client APlayerCameraManager ActorLocation lag:
-- UMG_PlayerStatus_Bar:BuildRadiationDangerAmount samples radiation at GetPlayerCameraManager(0):K2_GetActorLocation()
-- (NOT GetCameraLocation()!), which stays stuck at spawn/origin on clients -> Guest HUD always showed 0.0 even while
-- holding or standing next to a live 2.5 K Stable Anchor! Syncing both ActorLocation and TransformComponent using plain
-- vector tables fixes Guest radiation HUD natively!
local function syncCameraLoc(pcm, fallbackLoc)
    if not valid(pcm) then return end
    local pov
    pcall(function() pov = pcm:GetCameraLocation() end)
    local x, y, z
    if pov and (math.abs(pov.X) > 0.1 or math.abs(pov.Y) > 0.1 or math.abs(pov.Z) > 0.1) then
        x, y, z = pov.X, pov.Y, pov.Z
    elseif fallbackLoc then
        x, y, z = fallbackLoc.X, fallbackLoc.Y, fallbackLoc.Z
    else
        return
    end
    local cur
    pcall(function() cur = pcm:K2_GetActorLocation() end)
    if not cur or (x - cur.X) ^ 2 + (y - cur.Y) ^ 2 + (z - cur.Z) ^ 2 > 16.0 then
        local pt = { X = x, Y = y, Z = z }
        pcall(function() pcm.bReplicateMovement = false end)
        pcall(function()
            local tc = pcm.TransformComponent
            if valid(tc) then tc:K2_SetWorldLocation(pt, false, {}, true) end
        end)
        pcall(function() pcm:K2_SetActorLocation(pt, false, {}, true) end)
    end
end

local function diagGuestRad(refVol)
    if os.clock() - radDiagAt < 15 then return end
    radDiagAt = os.clock()
    pcall(function()
        local w = UEHelpers.GetWorld()
        local gs = UEHelpers.GetGameplayStatics()
        local pcm = valid(w) and valid(gs) and gs:GetPlayerCameraManager(w, 0) or nil
        local pc = UEHelpers.GetPlayerController()
        local pawn = valid(pc) and pc.Pawn or nil
        local hm = FindFirstOf("BP_HazardManager_C")
        local cm = FindFirstOf("BP_CarManager_C")
        local mcm = FindFirstOf("BP_MainCharacterManager_C")
        local camLoc = valid(pcm) and pcm:K2_GetActorLocation() or nil
        local pawnLoc = valid(pawn) and pawn:K2_GetActorLocation() or nil
        local camRad, pawnRad, radSafe = -1, -1, -1
        if valid(hm) and camLoc then
            local o1, o2, o3, o4, o5 = {}, {}, {}, {}, {}
            hm["Determine Ambient Radiation at Location"](hm, { X = camLoc.X, Y = camLoc.Y, Z = camLoc.Z }, o1, o2, o3, o4, o5)
            camRad = o3.NormalizedRadiation or -1
            radSafe = o5["Rad Safe"] or -1
        end
        if valid(hm) and pawnLoc then
            local o1, o2, o3, o4, o5 = {}, {}, {}, {}, {}
            hm["Determine Ambient Radiation at Location"](hm, { X = pawnLoc.X, Y = pawnLoc.Y, Z = pawnLoc.Z }, o1, o2, o3, o4, o5)
            pawnRad = o3.NormalizedRadiation or -1
        end
        local prot, invuln = "?", "?"
        if valid(cm) then local o = {}; cm:WillCarProtectPlayer(o); prot = tostring(o.Result) end
        if valid(mcm) then local o = {}; mcm:GetIsInvunerable(o); invuln = tostring(o.IsInvunerable) end
        local vl = valid(refVol) and refVol:K2_GetActorLocation() or { X = 0, Y = 0, Z = 0 }
        local infMax = -1
        pcall(function() if valid(refVol) and valid(refVol.Influence_LocalRadiation) then infMax = refVol.Influence_LocalRadiation.MaxEffect or -1 end end)
        log("PT|radiation guest diag cam=(%.0f,%.0f,%.0f) pawn=(%.0f,%.0f,%.0f) camRad=%.3f pawnRad=%.3f safe=%.2f prot=%s inv=%s vol=(%.0f,%.0f,%.0f r=%.0f max=%.2f inf=%.2f)",
            camLoc and camLoc.X or 0, camLoc and camLoc.Y or 0, camLoc and camLoc.Z or 0,
            pawnLoc and pawnLoc.X or 0, pawnLoc and pawnLoc.Y or 0, pawnLoc and pawnLoc.Z or 0,
            camRad, pawnRad, radSafe, prot, invuln, vl.X, vl.Y, vl.Z,
            valid(refVol) and (refVol.Radius or 0) or 0, valid(refVol) and (refVol["Max Local Radiation"] or 0) or 0, infMax)
    end)
end

LoopInGameThreadWithDelay(50, function()
    if not (M.enabled and safety.guest()) then return end
    pcall(function()
        local pc = UEHelpers.GetPlayerController()
        local pawn = valid(pc) and pc.Pawn or nil
        local ploc = valid(pawn) and pawn:K2_GetActorLocation() or nil
        local w = UEHelpers.GetWorld()
        local gs = UEHelpers.GetGameplayStatics()
        local pcm0 = valid(w) and valid(gs) and gs:GetPlayerCameraManager(w, 0) or nil
        if valid(pcm0) then syncCameraLoc(pcm0, ploc) end
        local pcm = valid(pc) and pc.PlayerCameraManager or nil
        if valid(pcm) and (not valid(pcm0) or pcm:GetAddress() ~= pcm0:GetAddress()) then
            syncCameraLoc(pcm, ploc)
        end
    end)
end)

-- Reconcile live dropped anchors on Guest so their attached RadActor stays aligned and active (2.5 K on the floor!)
LoopInGameThreadWithDelay(500, function()
    if not (M.enabled and safety.guest()) then return end
    pcall(function()
        local pc = UEHelpers.GetPlayerController()
        local pawn = valid(pc) and pc.Pawn or nil
        local ploc = valid(pawn) and pawn:K2_GetActorLocation() or nil
        for _, anc in ipairs(FindAllOf("BP_WorldManifestation_Anchor_C") or {}) do
            if valid(anc) and not anc:GetFullName():find("/Engine/Transient", 1, true) then
                local r = anc.RadActor
                if valid(r) then
                    local al = anc:K2_GetActorLocation()
                    local rl = r:K2_GetActorLocation()
                    local dx, dy, dz = al.X - rl.X, al.Y - rl.Y, al.Z - rl.Z
                    if dx * dx + dy * dy + dz * dz > 400.0 then
                        pcall(function() r:K2_SetActorLocation({ X = al.X, Y = al.Y, Z = al.Z }, false, {}, true) end)
                    end
                    local infMax = -1
                    pcall(function() if valid(r.Influence_LocalRadiation) then infMax = r.Influence_LocalRadiation.MaxEffect or -1 end end)
                    if (r["Max Local Radiation"] or 0) < 0.1 or infMax < 0.1 then
                        activateVolume(r, 250.0, 50.0, 0.25)
                    end
                    if ploc and (al.X - ploc.X) ^ 2 + (al.Y - ploc.Y) ^ 2 + (al.Z - ploc.Z) ^ 2 < 350 * 350 then
                        diagGuestRad(r)
                    end
                end
            end
        end
    end)
end)

-- 5 Hz held-anchor radiation stream (0 B/s when nobody is holding an anchor!)
LoopInGameThreadWithDelay(200, function()
    -- A disconnect has no final "off". Active anchors refresh at least every 1.5 s.
    for pid, deadline in pairs(heldUntil) do
        if os.clock() >= deadline then destroyRemoteHeld(pid) end
    end
    if not (M.enabled and safety.active()) then return end
    local isGuest = safety.guest()
    if not isGuest and #net.guests() == 0 then return end
    local ok, err = pcall(function()
        local v = localHeldAnchorVol()
        local msg
        if v then
            pcall(function()
                v:UpdateInfluenceZone(v.Influence_LocalRadiation)
                if valid(v.Influence_LocalRadiation) then v.Influence_LocalRadiation:SetActive(true, false) end
            end)
            if isGuest then diagGuestRad(v) end
            local l = v:K2_GetActorLocation()
            msg = string.format("%.0f|%.0f|%.0f|%.0f|%.0f|%.3f",
                l.X, l.Y, l.Z, v.Radius or 350, v["Falloff Size"] or 50, v["Max Local Radiation"] or 0.25)
        else
            msg = "off"
        end
        local now = os.clock()
        if msg ~= lastHeldSent or (msg ~= "off" and now - heldSentAt > 1.5) then
            lastHeldSent, heldSentAt = msg, now
            if isGuest then
                net.toHost("g.rad.held", "g:" .. msg)
            else
                net.toGuests("g.rad.held", "host:" .. msg)
            end
        end
    end)
    if not ok then log("PT|error radiation held %s", tostring(err)) end
end)

-- 1 Hz world/zone radiation volume sync (Host -> Guests)
local lastRadGuests = 0
RegisterLoadMapPreHook(function() lastRadGuests = 0 end)
LoopInGameThreadWithDelay(1000, function()
    if not (M.enabled and safety.active() and not safety.guest()) then lastRadGuests = 0; return end
    local gn = #net.guests()
    if gn == 0 then lastRadGuests = 0; return end
    local ok, err = pcall(function()
        local d = describeWorld()
        if d ~= lastSent or gn > lastRadGuests or os.clock() - sentAt > 30 then
            lastSent, sentAt, lastRadGuests = d, os.clock(), gn
            net.toGuests("g.rad.vols", d)
        else
            lastRadGuests = gn
        end
    end)
    if not ok then log("PT|error radiation %s", tostring(err)) end
end)

return M
