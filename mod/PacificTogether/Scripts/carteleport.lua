-- Car teleportation (T hold) visual & action sync:
-- When either player holds T to teleport the car, BP_CarResetDirector spawns local BP_CarTeleportDestination_C
-- (the holographic wireframe preview) and BP_CarTeleportOrigin_C (the car wrap/lightning VFX). Neither replicates,
-- so the other player saw nothing until the car suddenly vanished. Detect local VFX actors directly (never relying
-- on FindFirstOf(BP_CarResetDirector_C), which can return the CDO), stream their transform + SetOK state via
-- net.send("g.car.tpfx") and mirror both actors. Car movement remains on the existing authority stream.
local UEHelpers = require("UEHelpers")
local common = require("common")
local net = require("net")
local log = common.log

local M = {}
if os.getenv("PT_MUTATE") == "nocarteleport" then return M end

local DEST_CLS = "/Game/VFX/Gameplay/CarReset/BP_CarTeleportDestination.BP_CarTeleportDestination_C"
local ORIG_CLS = "/Game/VFX/Gameplay/CarReset/BP_CarTeleportOrigin.BP_CarTeleportOrigin_C"
local DIR_CLS  = "/Game/Systems/Directors/BP_CarResetDirector.BP_CarResetDirector_C"

local function valid(o) return common.identity(o) ~= nil end
local function inWorld(o)
    return valid(o) and not o:GetFullName():find("Default__", 1, true)
        and common.identity(o:GetWorld()) == common.identity(UEHelpers.GetWorld())
end
local function kml() return StaticFindObject("/Script/Engine.Default__KismetMathLibrary") end

local classCache = {}
local function loadClass(path)
    local c = classCache[path]
    if valid(c) then return c end
    c = StaticFindObject(path)
    if not valid(c) then pcall(LoadAsset, path); c = StaticFindObject(path) end
    if valid(c) then classCache[path] = c; return c end
    return nil
end

local function xform(x, y, z, pitch, yaw, roll)
    local sp, cp = math.sin(math.rad(pitch or 0) / 2), math.cos(math.rad(pitch or 0) / 2)
    local sy, cy = math.sin(math.rad(yaw or 0) / 2), math.cos(math.rad(yaw or 0) / 2)
    local sr, cr = math.sin(math.rad(roll or 0) / 2), math.cos(math.rad(roll or 0) / 2)
    return {
        Rotation = {
            X = cr * sp * sy - sr * cp * cy,
            Y = -cr * sp * cy - sr * cp * sy,
            Z = cr * cp * sy - sr * sp * cy,
            W = cr * cp * cy + sr * sp * sy,
        },
        Translation = { X = x, Y = y, Z = z },
        Scale3D = { X = 1, Y = 1, Z = 1 },
    }
end

local function spawnActor(path, x, y, z, pitch, yaw, roll)
    local cls, w, gs = loadClass(path), UEHelpers.GetWorld(), UEHelpers.GetGameplayStatics()
    if not (cls and valid(w) and valid(gs)) then return nil end
    local xf = xform(x, y, z, pitch, yaw, roll)
    local ok, a = pcall(function()
        local deferred = gs:BeginDeferredActorSpawnFromClass(w, cls, xf, 1, nil)
        if not valid(deferred) then return nil end
        return gs:FinishSpawningActor(deferred, xf)
    end)
    return (ok and valid(a)) and a or nil
end

local mirrors = {}    -- sender PlayerId string -> { destLease, origLease, ok, dl, dr, ol, orot, at }
local ourMirrors = {} -- actor address -> true (never mistake a mirrored FX for our own local VFX)
local localDestLease, localOrigLease = nil, nil
local localActive, localOk, sentAt, lastOkSent = false, true, 0, nil
local finishedDestination, attempt
local hooks = {}

local function findLive(className)
    for _, a in ipairs(FindAllOf(className) or {}) do
        if inWorld(a) and not ourMirrors[a:GetAddress()] and common.identity(a) ~= finishedDestination then return a end
    end
    return nil
end

local function liveDirector()
    for _, d in ipairs(FindAllOf("BP_CarResetDirector_C") or {}) do
        if inWorld(d) then return d end
    end
    return nil
end

local function destroyMirror(m, success)
    if not m then return end
    local dest = common.resolve(m.destLease)
    local orig = common.resolve(m.origLease)
    if success then
        if dest then pcall(function() dest:endTeleport() end) end
        if orig then pcall(function() orig:TeleportEnd() end) end
        local dl, ol = m.destLease, m.origLease
        common.defer(3500, function()
            local d = common.resolve(dl)
            if d then ourMirrors[d:GetAddress()] = nil; pcall(function() d:K2_DestroyActor() end) end
            local o = common.resolve(ol)
            if o then ourMirrors[o:GetAddress()] = nil; pcall(function() o:K2_DestroyActor() end) end
        end)
    else
        if dest then
            local address = dest:GetAddress()
            pcall(function() dest:KillCurrentFx() end)
            pcall(function() dest:K2_DestroyActor() end)
            ourMirrors[address] = nil
        end
        if orig then
            ourMirrors[orig:GetAddress()] = nil
            pcall(function() orig:K2_DestroyActor() end)
        end
    end
end

local function clearAll()
    for pid, m in pairs(mirrors) do
        destroyMirror(m, false)
        mirrors[pid] = nil
    end
    ourMirrors = {}
    localDestLease, localOrigLease = nil, nil
    localActive, localOk, lastOkSent, finishedDestination, attempt = false, true, nil, nil, nil
end

RegisterLoadMapPreHook(function()
    clearAll()
    classCache = {}
end)

local function finish(success)
    if not localActive then return end
    finishedDestination = common.identity(common.resolve(localDestLease)) or finishedDestination
    localActive, localDestLease, localOrigLease, attempt = false, nil, nil, nil
    net.send("g.car.tpfx", success and "E|1" or "E|0")
    if success and PTNative_CarSyncRequestSnap then pcall(PTNative_CarSyncRequestSnap) end
    log("PT|carteleport local ended (success=%s)", tostring(success))
end

local function finishUnlessSuccessful(actor)
    local pending = attempt
    if not pending then return end
    finishedDestination = common.identity(actor)
    -- Blueprint cleanup also runs on cancellation. Give the director's success event the rest of this tick.
    common.defer(50, function() if attempt == pending then finish(false) end end)
end

local function tryHooks()
    if not hooks.destStart then
        hooks.destStart = pcall(RegisterHook, DEST_CLS .. ":startTeleport", function(self)
            pcall(function()
                local a = self:get()
                if not valid(a) or ourMirrors[a:GetAddress()] then return end
                finishedDestination = nil
                localDestLease = common.lease(a)
                log("PT|carteleport hook startTeleport %s", a:GetFName():ToString())
            end)
        end)
    end
    if not hooks.destOk then
        hooks.destOk = pcall(RegisterHook, DEST_CLS .. ":SetOK", function(self, okParam)
            pcall(function()
                local a = self:get()
                if not valid(a) or ourMirrors[a:GetAddress()] then return end
                localDestLease = common.lease(a)
                if okParam and okParam.get then localOk = okParam:get() == true end
            end)
        end)
    end
    if not hooks.destEnd then
        hooks.destEnd = pcall(RegisterHook, DEST_CLS .. ":endTeleport", function(self)
            pcall(function()
                local a = self:get()
                if not valid(a) or ourMirrors[a:GetAddress()] then return end
                finishUnlessSuccessful(a)
            end)
        end)
    end
    if not hooks.destKill then
        hooks.destKill = pcall(RegisterHook, DEST_CLS .. ":KillCurrentFx", function(self)
            pcall(function()
                local a = self:get()
                if not valid(a) or ourMirrors[a:GetAddress()] then return end
                finishUnlessSuccessful(a)
            end)
        end)
    end
    if not hooks.origWind then
        hooks.origWind = pcall(RegisterHook, ORIG_CLS .. ":TeleportOriginWindup", function(self)
            pcall(function()
                local a = self:get()
                if valid(a) and not ourMirrors[a:GetAddress()] then localOrigLease = common.lease(a) end
            end)
        end)
    end
    if not hooks.dirSucc then
        hooks.dirSucc = pcall(RegisterHook, DIR_CLS .. ":OnResetSuccessful", function()
            finish(true)
        end)
    end
end

-- Sender loop: poll cheaply when idle (hook + 200 ms scan fallback), stream at 10 Hz while active
local scanAt, hookAt = 0, 0
LoopInGameThreadWithDelay(33, function()
    local mode = common.netMode()
    if mode ~= "listen" and mode ~= "client" then
        if next(mirrors) or localActive then clearAll() end
        return
    end
    local t = os.clock()
    if t - hookAt >= 2.0 and not (hooks.destStart and hooks.destOk and hooks.destEnd and hooks.origWind and hooks.dirSucc) then
        hookAt = t
        tryHooks()
    end

    local dfx = common.resolve(localDestLease)
    if not dfx and t - scanAt >= 0.5 then
        scanAt = t
        dfx = findLive("BP_CarTeleportDestination_C")
        if dfx then localDestLease = common.lease(dfx) end
    end

    if dfx and common.identity(dfx) == finishedDestination then return end
    if dfx and not ourMirrors[dfx:GetAddress()] then
        local ofx = common.resolve(localOrigLease)
        if not ofx then
            ofx = findLive("BP_CarTeleportOrigin_C")
            if ofx then localOrigLease = common.lease(ofx) end
        end
        -- Also read IsValidLocation from the live (non-CDO) director if available
        local dir = liveDirector()
        if dir then
            local okDir, v = pcall(function() return dir.IsValidLocation end)
            if okDir and type(v) == "boolean" then localOk = v end
        end
        local okV = localOk and 1 or 0
        local dl, dr = dfx:K2_GetActorLocation(), dfx:K2_GetActorRotation()
        if not localActive or okV ~= lastOkSent or t - sentAt >= 0.10 then
            local ol, orot = dl, dr
            if ofx then
                ol, orot = ofx:K2_GetActorLocation(), ofx:K2_GetActorRotation()
            else
                local carMod = package.loaded.car
                local c = carMod and carMod.theCar and carMod.theCar(mode == "listen")
                if valid(c) then ol, orot = c:K2_GetActorLocation(), c:K2_GetActorRotation() end
            end
            if not localActive then
                log("PT|carteleport local active (orig=%s ok=%d)", tostring(ofx ~= nil), okV)
            end
            attempt = attempt or {}
            localActive, lastOkSent, sentAt = true, okV, t
            net.send("g.car.tpfx", string.format(
                "U|%.1f|%.1f|%.1f|%.1f|%.1f|%.1f|%d|%.1f|%.1f|%.1f|%.1f|%.1f|%.1f",
                dl.X, dl.Y, dl.Z, dr.Pitch, dr.Yaw, dr.Roll, okV,
                ol.X, ol.Y, ol.Z, orot.Pitch, orot.Yaw, orot.Roll
            ))
        end
    elseif localActive then
        finish(false)
    end
end)

-- Receiver: mirror remote player's holographic car destination & origin VFX
net.share("g.car.tpfx", function(_, body, pid)
    local mode = common.netMode()
    if mode ~= "listen" and mode ~= "client" then return end
    if not pid or pid < 0 or pid == net.myId() or #body > 256 then return end

    local kind = body:sub(1, 2)
    if body == "E|0" or body == "E|1" then
        local succ = body:sub(3, 3) == "1"
        local m = mirrors[pid]
        if m then
            mirrors[pid] = nil
            destroyMirror(m, succ)
            log("PT|carteleport mirror ended for peer %s (succ=%s)", pid, tostring(succ))
        end
        return
    end
    if kind ~= "U|" then return end

    local f = {}
    for v in (body:sub(3) .. "|"):gmatch("([^|]*)|") do
        local n = tonumber(v)
        if not n then return end
        f[#f + 1] = n
    end
    if #f ~= 13 or (f[7] ~= 0 and f[7] ~= 1) then return end
    for i = 1, 13 do
        if not f[i] or f[i] ~= f[i] or math.abs(f[i]) > 1e7 then return end
    end

    local dl = { X = f[1], Y = f[2], Z = f[3] }
    local dr = { Pitch = f[4], Yaw = f[5], Roll = f[6] }
    local okV = f[7] == 1
    local ol = { X = f[8], Y = f[9], Z = f[10] }
    local orot = { Pitch = f[11], Yaw = f[12], Roll = f[13] }

    local m = mirrors[pid]
    if not (m and common.resolve(m.destLease)) then
        if m then destroyMirror(m, false) end
        local dest = spawnActor(DEST_CLS, dl.X, dl.Y, dl.Z, dr.Pitch, dr.Yaw, dr.Roll)
        if not dest then log("PT|carteleport failed to spawn mirror dest"); return end
        local orig = spawnActor(ORIG_CLS, ol.X, ol.Y, ol.Z, orot.Pitch, orot.Yaw, orot.Roll)
        ourMirrors[dest:GetAddress()] = true
        if orig then ourMirrors[orig:GetAddress()] = true end
        pcall(function() dest:startTeleport() end)
        pcall(function() dest:SetOK(okV) end)
        if orig then
            pcall(function() orig:TeleportOriginWindup() end)
            pcall(function() orig:SetOK(okV) end)
        end
        m = {
            destLease = common.lease(dest),
            origLease = orig and common.lease(orig) or nil,
            ok = okV,
            dl = dl, dr = dr, ol = ol, orot = orot,
            at = os.clock(),
        }
        mirrors[pid] = m
        log("PT|carteleport mirror started for peer %s (orig=%s ok=%s)", pid, tostring(orig ~= nil), tostring(okV))
        return
    end

    m.dl, m.dr, m.ol, m.orot, m.at = dl, dr, ol, orot, os.clock()
    if m.ok ~= okV then
        m.ok = okV
        local dest = common.resolve(m.destLease)
        local orig = common.resolve(m.origLease)
        if dest then pcall(function() dest:SetOK(okV) end) end
        if orig then pcall(function() orig:SetOK(okV) end) end
    end
end, true)

-- Smooth 60 FPS interpolation of mirrored holographic car + stale timeout cleanup
LoopInGameThreadWithDelay(16, function()
    if not next(mirrors) then return end
    local now = os.clock()
    local k = kml()
    for pid, m in pairs(mirrors) do
        if now - m.at > 0.9 then
            mirrors[pid] = nil
            destroyMirror(m, false)
        else
            local dest = common.resolve(m.destLease)
            if dest and valid(k) then
                pcall(function()
                    local cl, cr = dest:K2_GetActorLocation(), dest:K2_GetActorRotation()
                    local dx, dy, dz = m.dl.X - cl.X, m.dl.Y - cl.Y, m.dl.Z - cl.Z
                    if dx * dx + dy * dy + dz * dz > 2000 * 2000 then
                        dest:K2_SetActorLocationAndRotation(m.dl, m.dr, false, {}, true)
                    else
                        dest:K2_SetActorLocationAndRotation(k:VLerp(cl, m.dl, 0.35), k:RLerp(cr, m.dr, 0.35, true), false, {}, true)
                    end
                end)
            end
            local orig = common.resolve(m.origLease)
            if orig then
                pcall(function() orig:K2_SetActorLocationAndRotation(m.ol, m.orot, false, {}, true) end)
            end
        end
    end
end)

return M
