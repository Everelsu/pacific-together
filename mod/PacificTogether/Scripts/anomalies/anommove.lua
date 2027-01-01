-- Moving & roaming anomalies sync: SawBlade, Abductor (PhysicsGrabber), Pickpocket (PartStealer),
-- Flying/Crawling roamers, Swarmers, CarSeekers, Bouncers, Leeches, BombRocks, LootCreatures, AcidGlobs & AcidSqualls.
-- Persistent integer IDs (hostIds[addr] -> id) + 30 Hz binary UDP poses (PTNative_EntityMotionStage/Sample)
-- + 5 Hz metadata (g.anom.move) + 60 FPS smooth interpolation on Guest.
-- Inert outside a session (Q7). Mutation noanommove switches the module off.
local UEHelpers = require("UEHelpers")
local common = require("common")
local net = require("net")
local safety = require("safety")
local log = common.log

local M = { enabled = os.getenv("PT_MUTATE") ~= "noanommove", homeKey = os.getenv("PT_MUTATE") ~= "anomrootkey" }
local SAW = "BP_Hazard_SawBlade_C"
local GRAB = "BP_Hazard_PhysicsGrabber_C"
local PICK = "BP_Hazard_PartStealer_C"
local ROAM_CLASSES = {
    "BP_Hazard_Base_Flying_C",
    "BP_Hazard_Base_Crawling_C",
    "BP_Hazard_Swarmer_Base_C",
    "BP_Hazard_CarSeeker_C",
    "BP_Hazard_Bouncing_Base_C",
    "BP_Hazard_Leech_C",
    "BP_Hazard_BombRock_C",
    "BP_Boon_LootCreature_C",
    "BP_Hazard_AcidGlob_C",
    "BP_AcidSquall_Helper_C",
}
local OWNED_CLASS_SET = { [SAW] = true, [GRAB] = true, [PICK] = true }
for _, c in ipairs(ROAM_CLASSES) do OWNED_CLASS_SET[c] = true end
local NEAR = 18000 -- uu from any player

local function live(o)
    return o ~= nil and o:IsValid() and not o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill)
        and not o:GetFullName():find("Default__", 1, true)
        and not o:GetFullName():find("/Engine/Transient", 1, true)
end
local function try(what, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then log("PT|error anommove %s %s", what, tostring(err)) end
end
local function fetch(class)
    local r = {}
    for _, o in ipairs(FindAllOf(class) or {}) do if live(o) then r[#r + 1] = o end end
    return r
end
local function shortCls(o)
    local ok, n = pcall(function() return o:GetClass():GetFName():ToString() end)
    return ok and n or ""
end
local function shortName(o)
    local ok, n = pcall(function() return o:GetFName():ToString() end)
    return ok and n or ""
end
local function safeComp(o, field)
    local ok, c = pcall(function() return o[field] end)
    return (ok and c and c:IsValid()) and c or nil
end
local function angLerp(a, b, k)
    local d = ((b - a + 180) % 360) - 180
    return a + d * k
end

-- ---------------------------------------------------------------- host

local hostList, hostAt, sent, beat = {}, -99, {}, 0
local hostIds, nextHostId = {}, 1
local homes = {} -- kept only for backwards log compatibility
local target = {} -- guest: copy address -> state table
RegisterLoadMapPreHook(function()
    hostList, hostAt, sent, homes, hostIds, nextHostId = {}, -99, {}, {}, {}, 1
end)

local function idFor(o)
    local addr = o:GetAddress()
    local id = hostIds[addr]
    if not id then
        id = nextHostId
        nextHostId = nextHostId + 1
        hostIds[addr] = id
    end
    return id
end

local function players()
    local r = {}
    local pc = UEHelpers.GetPlayerController()
    if pc and pc:IsValid() and pc.Pawn:IsValid() then r[1] = pc.Pawn:K2_GetActorLocation() end
    for _, g in ipairs(net.guests()) do if g:IsValid() and g.Pawn:IsValid() then r[#r + 1] = g.Pawn:K2_GetActorLocation() end end
    return r
end
local function near(l, pts)
    for _, p in ipairs(pts) do if (l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2 < NEAR ^ 2 then return true end end
    return false
end
local function changed(a, b)
    if not a or #a ~= #b then return true end
    for i = 1, #b do
        if type(b[i]) == "number" and math.abs((a[i] or 0) - b[i]) > 1 then return true end
    end
    return false
end

local function sawRow(o)
    local m, r = o.Mount.RelativeLocation, o.StaticMesh.RelativeRotation
    return { m.X, m.Y, m.Z, r.Pitch, r.Yaw, r.Roll, o.StaticMesh:IsVisible() and 1 or 0 }
end
local function grabRow(o)
    local l, r = o:K2_GetActorLocation(), o:K2_GetActorRotation()
    local c, cr = o.CoreFloatingMesh:K2_GetComponentLocation(), o.CoreFloatingMesh:K2_GetComponentRotation()
    local g, gr = o.SM_PG_Magnet:K2_GetComponentLocation(), o.SM_PG_Magnet:K2_GetComponentRotation()
    return { l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll, c.X, c.Y, c.Z, cr.Pitch, cr.Yaw, cr.Roll, g.X, g.Y, g.Z, gr.Pitch, gr.Yaw, gr.Roll, o.armAnim or 0 }
end
local function pickRow(o)
    local l, r = o:K2_GetActorLocation(), o:K2_GetActorRotation()
    local coreC = safeComp(o, "CoreFloatingMesh")
    local cl, cr = coreC and coreC:K2_GetComponentLocation() or l, coreC and coreC:K2_GetComponentRotation() or r
    local hookC = safeComp(o, "Grabber") or safeComp(o, "SM_PS_Hook")
    local hl, hr = hookC and hookC:K2_GetComponentLocation() or l, hookC and hookC:K2_GetComponentRotation() or r
    return { l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll, cl.X, cl.Y, cl.Z, cr.Pitch, cr.Yaw, cr.Roll, hl.X, hl.Y, hl.Z, hr.Pitch, hr.Yaw, hr.Roll }
end
local function roamRow(o)
    local l, r = o:K2_GetActorLocation(), o:K2_GetActorRotation()
    local coreC = safeComp(o, "CoreFloatingMesh") or safeComp(o, "HiddenMover")
    if coreC then
        local cl, cr = coreC:K2_GetComponentLocation(), coreC:K2_GetComponentRotation()
        return { l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll, 1, cl.X, cl.Y, cl.Z, cr.Pitch, cr.Yaw, cr.Roll }
    end
    return { l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll, 0 }
end

local hostBinAt = 0
LoopInGameThreadWithDelay(33, function()
    if not (M.enabled and safety.active() and not safety.guest()) then return end
    try("host", function()
        if #net.guests() == 0 then return end
        local now = os.clock()
        if now - hostAt > 1.5 then
            hostList, hostAt = {}, now
            local seen = {}
            local function add(o, k, rowFn)
                local addr = o:GetAddress()
                if seen[addr] then return end
                seen[addr] = true
                hostList[#hostList + 1] = { o = o, id = idFor(o), k = k, cls = shortCls(o), fname = shortName(o), row = rowFn }
            end
            for _, o in ipairs(fetch(SAW)) do add(o, "S", sawRow) end
            for _, o in ipairs(fetch(GRAB)) do add(o, "G", grabRow) end
            for _, o in ipairs(fetch(PICK)) do add(o, "P", pickRow) end
            for _, cls in ipairs(ROAM_CLASSES) do
                for _, o in ipairs(fetch(cls)) do add(o, "R", roamRow) end
            end
        end
        if #hostList == 0 then return end
        local pts = players()
        if #pts == 0 then return end
        local useBin = PTNative_EntityMotionStage ~= nil and PTNative_EntityMotionFlush ~= nil
            and os.getenv("PT_MUTATE") ~= "nodgramlane" and os.getenv("PT_MUTATE") ~= "nobinmotion"
        local sendMeta = (now - hostBinAt) >= 0.20 -- 5 Hz metadata, 30 Hz binary UDP poses
        if sendMeta then hostBinAt = now; beat = beat + 1 end
        local L, staged = {}, false
        for _, h in ipairs(hostList) do
            if live(h.o) then
                local al = h.o:K2_GetActorLocation()
                if near(al, pts) then
                    local ok, row = pcall(h.row, h.o)
                    if ok and row then
                        local key = h.o:GetAddress()
                        local dirty = changed(sent[key], row)
                        local tag = "A:" .. h.id
                        if useBin and (dirty or sendMeta) then
                            if h.k == "S" then
                                if PTNative_EntityMotionStage(tag, row[1], row[2], row[3], row[4], row[5], row[6], 0, 0, 0) then staged = true end
                            elseif h.k == "G" or h.k == "P" then
                                if PTNative_EntityMotionStage(tag, row[1], row[2], row[3], row[4], row[5], row[6], 0, 0, 0) then staged = true end
                                if PTNative_EntityMotionStage(tag .. ":c", row[7], row[8], row[9], row[10], row[11], row[12], 0, 0, 0) then staged = true end
                                if PTNative_EntityMotionStage(tag .. ":m", row[13], row[14], row[15], row[16], row[17], row[18], 0, 0, 0) then staged = true end
                            else -- "R"
                                if PTNative_EntityMotionStage(tag, row[1], row[2], row[3], row[4], row[5], row[6], 0, 0, 0) then staged = true end
                                if row[7] == 1 then
                                    if PTNative_EntityMotionStage(tag .. ":c", row[8], row[9], row[10], row[11], row[12], row[13], 0, 0, 0) then staged = true end
                                end
                            end
                        end
                        if sendMeta and (beat % 5 == 0 or dirty) then
                            sent[key] = row
                            local f = {}
                            for i, v in ipairs(row) do f[i] = string.format("%.1f", v) end
                            L[#L + 1] = string.format("%s\t%d\t%s\t%s\t%s", h.k, h.id, h.cls, h.fname, table.concat(f, "\t"))
                        end
                    end
                end
            end
        end
        if staged then PTNative_EntityMotionFlush(net.worldToken()) end
        if #L > 0 then
            local chunk, size = {}, 0
            for _, line in ipairs(L) do
                chunk[#chunk + 1] = line; size = size + #line + 1
                if size > 1200 then
                    net.toGuests("g.anom.move", table.concat(chunk, "\n"))
                    chunk, size = {}, 0
                end
            end
            if #chunk > 0 then net.toGuests("g.anom.move", table.concat(chunk, "\n")) end
            M.sent = (M.sent or 0) + #L
        end
    end)
end)

-- Host Logic Driver fallback for SawBlade (network config 0 = client only in listen session)
local still = {}
LoopInGameThreadWithDelay(500, function()
    if not (M.enabled and M.drive ~= false and safety.active() and not safety.guest()) or #net.guests() == 0 then return end
    try("drive", function()
        local now = os.clock()
        for _, h in ipairs(hostList) do
            local o = h.o
            if h.k == "S" and live(o) and o.DataBlock_PlayerInRange then
                local st = o.SawbladeState
                local busy = o.PreMoveTimeline:IsPlaying() or o.MovingTimeline:IsPlaying() or o.EndMoveTimeline:IsPlaying() or o.Timeline_0:IsPlaying()
                local sig, key = st .. (busy and "b" or "i"), o:GetAddress()
                local s = still[key]
                if busy or not s or s.sig ~= sig then still[key] = { sig = sig, since = now }
                elseif now - s.since > 2.5 then
                    s.since = now
                    if st == 0 then o:StartPreMove() elseif st == 1 then o:OnMoveStart() else o:OnEndMove() end
                    M.driven = (M.driven or 0) + 1
                end
            end
        end
    end)
end)

-- Host Logic Driver fallback for Abductor car hunts (when smhost.lua could not un-freeze its machine)
local SMC = StaticFindObject("/Script/SMSystem.SMStateMachineComponent")
local function machineRuns(o)
    local c = o:GetComponentByClass(SMC)
    local i = c:IsValid() and c.R_Instance
    return i and i:IsValid() and i.bCanEvaluateTransitionsLocally
end
local DRIVE = { [1] = { "StartMoveToGrabCar", "TICK_MoveToGrabCar" }, [2] = { "StartStartAttack" }, [3] = { "StartAttacking", "AttackingStateTick" } }
local drv = {}
LoopInGameThreadWithDelay(33, function()
    if not (M.enabled and M.drive ~= false and safety.active() and not safety.guest()) or #net.guests() == 0 then return end
    try("drivegrab", function()
        for _, h in ipairs(hostList) do
            local o = h.o
            if h.k == "G" and live(o) and not machineRuns(o) then
                local key, st = o:GetAddress(), o.CurrentPatStealerState
                local d = DRIVE[st]
                if d then
                    if drv[key] ~= st then drv[key] = st; o[d[1]](o); M.grabs = (M.grabs or 0) + 1; log("PT|anommove grabber state %d", st) end
                    if d[2] and o.CurrentPatStealerState == st then o[d[2]](o) end
                else drv[key] = nil end
            end
        end
    end)
end)

-- ---------------------------------------------------------------- guest

local copiesByCls, copiesAt = {}, -99
local claim, claimedAddr = {}, {} -- claim[hostId] = copy, claimedAddr[copyAddr] = hostId
RegisterLoadMapPostHook(function()
    copiesByCls, copiesAt, target, claim, claimedAddr = {}, -99, {}, {}, {}
end)

local function refreshCopies()
    copiesByCls, copiesAt = {}, os.clock()
    for _, cls in ipairs({ SAW, GRAB, PICK }) do
        copiesByCls[cls] = fetch(cls)
    end
    for _, cls in ipairs(ROAM_CLASSES) do
        if not copiesByCls[cls] then copiesByCls[cls] = fetch(cls) end
    end
end

local function isMeshComp(c)
    local ok, n = pcall(function() return c:GetClass():GetFName():ToString() end)
    return ok and n and n:find("MeshComponent", 1, true) ~= nil
end

local function findCopy(id, cls, fname, x, y, z)
    local c = claim[id]
    if c then
        if live(c) then return c end
        claim[id] = nil
    end
    if os.clock() - copiesAt > 1.0 or not copiesByCls[cls] then refreshCopies() end
    local list = copiesByCls[cls]
    if not list then
        list = fetch(cls)
        copiesByCls[cls] = list
    end
    -- 1) Exact FName match (same class, Role == 1 or unclaimed)
    for _, o in ipairs(list) do
        if live(o) and not claimedAddr[o:GetAddress()] and shortName(o) == fname then
            claim[id], claimedAddr[o:GetAddress()] = o, id
            return o
        end
    end
    -- 2) Nearest unclaimed same-class copy within 200 uu
    local best, bd = nil, 200 ^ 2
    for _, o in ipairs(list) do
        if live(o) and not claimedAddr[o:GetAddress()] then
            local l = o:K2_GetActorLocation()
            local d = (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2
            if d < bd then best, bd = o, d end
        end
    end
    if best then
        claim[id], claimedAddr[best:GetAddress()] = best, id
        return best
    end
    -- 3) Nearest unclaimed same-class copy within 2500 uu (roaming spawned actor drift)
    bd = 2500 ^ 2
    for _, o in ipairs(list) do
        if live(o) and not claimedAddr[o:GetAddress()] then
            local l = o:K2_GetActorLocation()
            local d = (l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2
            if d < bd then best, bd = o, d end
        end
    end
    if best then
        claim[id], claimedAddr[best:GetAddress()] = best, id
        return best
    end
    return nil
end

local function disablePhysicsOnGuest(o, k)
    pcall(function()
        local rc = o:K2_GetRootComponent()
        if rc and rc:IsValid() and isMeshComp(rc) then
            local okS, sim = pcall(function() return rc.BodyInstance.bSimulatePhysics end)
            if okS and sim then pcall(rc.SetSimulatePhysics, rc, false) end
        end
        if k == "G" then
            local coreC, magC = safeComp(o, "CoreFloatingMesh"), safeComp(o, "SM_PG_Magnet")
            if coreC then pcall(coreC.SetSimulatePhysics, coreC, false) end
            if magC then pcall(magC.SetSimulatePhysics, magC, false) end
        elseif k == "P" then
            local coreC, hookC = safeComp(o, "CoreFloatingMesh"), safeComp(o, "Grabber") or safeComp(o, "SM_PS_Hook")
            if coreC then pcall(coreC.SetSimulatePhysics, coreC, false) end
            if hookC then pcall(hookC.SetSimulatePhysics, hookC, false) end
        elseif k == "R" then
            local coreC = safeComp(o, "CoreFloatingMesh") or safeComp(o, "HiddenMover")
            if coreC then pcall(coreC.SetSimulatePhysics, coreC, false) end
        end
    end)
end

-- Check whether anommove.lua owns root/core motion for this actor (so world.lua / anomvis.lua do not fight us!)
function M.owns(o)
    if not (M.enabled and safety.guest() and live(o)) then return false end
    if target[o:GetAddress()] then return true end
    local okR, role = pcall(function() return o.Role end)
    if okR and role == 1 then
        if OWNED_CLASS_SET[shortCls(o)] then return true end
    end
    return false
end

net.on("g.anom.move", function(_, data)
    if not (M.enabled and safety.guest()) then return end
    try("recv", function()
        for line in data:gmatch("[^\n]+") do
            local f = {}
            for s in line:gmatch("[^\t]+") do f[#f + 1] = s end
            if #f >= 5 then
                local k, id, cls, fname = f[1], tonumber(f[2]), f[3], f[4]
                if id and (k == "S" or k == "G" or k == "P" or k == "R") then
                    local v = {}
                    for i = 5, #f do v[#v + 1] = tonumber(f[i]) or 0 end
                    local rx, ry, rz = (k == "S") and 0 or (v[1] or 0), (k == "S") and 0 or (v[2] or 0), (k == "S") and 0 or (v[3] or 0)
                    local o = findCopy(id, cls, fname, rx, ry, rz)
                    if o then
                        local key = o:GetAddress()
                        local t = target[key]
                        if not t then
                            t = { o = o, k = k, id = id }
                            target[key] = t
                        end
                        t.v, t.t, t.id, t.k = v, os.clock(), id, k
                        M.applied = (M.applied or 0) + 1
                    end
                end
            end
        end
    end)
end)

local function vec(a, i) return { X = a[i], Y = a[i + 1], Z = a[i + 2] } end
local function glide(cur, to, k) return { X = cur.X + (to.X - cur.X) * k, Y = cur.Y + (to.Y - cur.Y) * k, Z = cur.Z + (to.Z - cur.Z) * k } end

local lastFrame = os.clock()
LoopInGameThreadWithDelay(16, function()
    if not (M.enabled and safety.guest() and next(target)) then lastFrame = os.clock(); return end
    local now = os.clock()
    local dt = math.min(0.05, now - lastFrame)
    local k = math.min(1, dt / 0.08)
    lastFrame = now
    local useBin = PTNative_EntityMotionSample ~= nil and net.hostSupports("entity-motion-bin")
    for key, t in pairs(target) do
        try("frame", function()
            local o, v = t.o, t.v
            if not live(o) or now - t.t > 5 then
                if t.id then claim[t.id] = nil end
                claimedAddr[key] = nil
                target[key] = nil
                return
            end
            if not t.off then
                t.off = true
                disablePhysicsOnGuest(o, t.k)
            end
            local tag = "A:" .. t.id
            local function putComp(c, i, suffix)
                if not c then return end
                if useBin then
                    local bx, by, bz, bp, byaw, br = PTNative_EntityMotionSample(tag .. suffix)
                    if bx then
                        c:K2_SetWorldLocationAndRotation({ X = bx, Y = by, Z = bz }, { Pitch = bp, Yaw = byaw, Roll = br }, false, {}, true)
                        return
                    end
                end
                local cur, to = c:K2_GetComponentLocation(), vec(v, i)
                local d2 = (cur.X - to.X) ^ 2 + (cur.Y - to.Y) ^ 2 + (cur.Z - to.Z) ^ 2
                local cr = c:K2_GetComponentRotation()
                local rot = d2 > 3000 ^ 2 and { Pitch = v[i + 3], Yaw = v[i + 4], Roll = v[i + 5] }
                    or { Pitch = angLerp(cr.Pitch, v[i + 3], k), Yaw = angLerp(cr.Yaw, v[i + 4], k), Roll = angLerp(cr.Roll, v[i + 5], k) }
                c:K2_SetWorldLocationAndRotation(d2 > 3000 ^ 2 and to or glide(cur, to, k), rot, false, {}, true)
            end
            local function putRoot()
                if useBin then
                    local bx, by, bz, bp, byaw, br = PTNative_EntityMotionSample(tag)
                    if bx then
                        o:K2_SetActorLocationAndRotation({ X = bx, Y = by, Z = bz }, { Pitch = bp, Yaw = byaw, Roll = br }, false, {}, true)
                        return
                    end
                end
                local cur, to = o:K2_GetActorLocation(), vec(v, 1)
                local d2 = (cur.X - to.X) ^ 2 + (cur.Y - to.Y) ^ 2 + (cur.Z - to.Z) ^ 2
                if d2 > 1 then
                    o:K2_SetActorLocation(d2 > 3000 ^ 2 and to or glide(cur, to, k), false, {}, true)
                end
                local cr = o:K2_GetActorRotation()
                if math.abs(cr.Pitch - v[4]) + math.abs(cr.Yaw - v[5]) + math.abs(cr.Roll - v[6]) > 0.3 then
                    o:K2_SetActorRotation({ Pitch = angLerp(cr.Pitch, v[4], k), Yaw = angLerp(cr.Yaw, v[5], k), Roll = angLerp(cr.Roll, v[6], k) }, false)
                end
            end

            if t.k == "S" then
                local m = o.Mount
                local bx, by, bz, bp, byaw, br = useBin and PTNative_EntityMotionSample(tag)
                if bx then
                    m:K2_SetRelativeLocation({ X = bx, Y = by, Z = bz }, false, {}, true)
                    o.StaticMesh:K2_SetRelativeRotation({ Pitch = bp, Yaw = byaw, Roll = br }, false, {}, true)
                else
                    local cur, to = m.RelativeLocation, vec(v, 1)
                    local d2 = (cur.X - to.X) ^ 2 + (cur.Y - to.Y) ^ 2 + (cur.Z - to.Z) ^ 2
                    m:K2_SetRelativeLocation(d2 > 1500 ^ 2 and to or glide(cur, to, k), false, {}, true)
                    o.StaticMesh:K2_SetRelativeRotation({ Pitch = v[4], Yaw = v[5], Roll = v[6] }, false, {}, true)
                end
                local vis = v[7] == 1
                if t.vis ~= vis then t.vis = vis; o.StaticMesh:SetVisibility(vis, false) end
            elseif t.k == "G" then
                putRoot()
                putComp(safeComp(o, "CoreFloatingMesh"), 7, ":c")
                putComp(safeComp(o, "SM_PG_Magnet"), 13, ":m")
                if t.arm ~= v[19] then t.arm = v[19]; pcall(function() o:AnimateArm(v[19]) end) end
                pcall(function() o:UpdateCableMesh() end)
            elseif t.k == "P" then
                putRoot()
                putComp(safeComp(o, "CoreFloatingMesh"), 7, ":c")
                putComp(safeComp(o, "Grabber") or safeComp(o, "SM_PS_Hook"), 13, ":m")
            else -- "R"
                putRoot()
                if v[7] == 1 then
                    putComp(safeComp(o, "CoreFloatingMesh") or safeComp(o, "HiddenMover"), 8, ":c")
                end
            end
            M.shown = (M.shown or 0) + 1
        end)
    end
end)

return M
