-- M3 car (C1-C4, C7). Only the car's transform replicates, so:
--   guest: its own copy of the car (Role 3) is destroyed once the host's replicated car is there; the replicated car is
--          kinematic and moved every frame by Hermite interpolation of host-timed snapshots (legacy: ReplicatedMovement); the game's
--          door interaction (BP_CarPart_Door_Base:EnterCar) is turned into an intent, the host seats the guest in the
--          mirrored passenger seat and the guest holds the seat (X8); the host's car state (parts, health, fuel, battery,
--          ignition, gear, lights, doors, handbrake) arrives as a message and is applied to the guest's own car inventory.
--   host:  seats/unseats the guest on intent and broadcasts the state; the ARC is moved between the seats (D12).
-- Only the garage/run car BP_PlayerCarNew_C (not the intro car). Single player: nothing here runs unless this is a client, or a listening host with a guest.
local UEHelpers = require("UEHelpers")
local common = require("common")
local safety = require("safety")
local net = require("net")
local log = common.log
local ov = require("overlay")

local nativePassenger = require("passenger")
local beginPassengerView, endPassengerView
local M = {}
local proxyInput
function M.physicalProxyActive()
    return common.netMode() == "client" and net.hostSupports("physical-car") and proxyInput ~= nil and os.clock() - proxyInput.at < 1
end
if os.getenv("PT_MUTATE") == "nocarsync" then
    log("PT|car disabled (mutation nocarsync)")
    return M
end

local NONE = FName("None")
local PREFIX = "/Game/Gameplay/Inventory/Items/"
local COMP = "/Game/Gameplay/Inventory/GenericItemProperties/Components/"
local PASSENGER = { X = 46.2, Y = 45.8, Z = -12.3 } -- X8: the driver's seat mirrored across the car's centre line
local ARC_SHIFT = { X = -70, Y = 0 } -- both ARC slots, car-local: behind the seats (the old X8 spot between them hid the starter key)
if os.getenv("PT_MUTATE") == "arcold" then ARC_SHIFT = { X = 0, Y = -42.5 } end -- test mutation: the old spot

-- helpers -------------------------------------------------------------------------------------------------------------

local function valid(o) return o ~= nil and o:IsValid() and not o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) end
local function fname(o) return valid(o) and o:GetFullName() or "none" end
local function same(a, b) return valid(a) and valid(b) and a:GetFullName() == b:GetFullName() end
local function world() return UEHelpers.GetWorld() end
local function inWorld(o) return valid(o) and valid(o:GetWorld()) and same(o:GetWorld(), world()) end
local function now()
    local s, p = {}, {}
    UEHelpers.GetGameplayStatics():GetAccurateRealTime(s, p)
    return s.Seconds + p.PartialSeconds
end
local function vec(x, y, z) return { X = x, Y = y, Z = z } end
local function dist(a, b) return math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2) end
local function kml() return StaticFindObject("/Script/Engine.Default__KismetMathLibrary") end
local function toLocal(car, p) return kml():InverseTransformLocation(car:GetTransform(), p) end
local function toWorld(car, p) return kml():TransformLocation(car:GetTransform(), p) end
local first = common.first
local function localPC()
    local c = UEHelpers.GetPlayerController() -- cached (common.lua): this ran FindAllOf per frame, 1.2 s a minute (playtest 2026-10-31)
    if inWorld(c) and c:IsLocalController() then return c end
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        if inWorld(pc) and pc:IsLocalController() then return pc end
    end
end

-- a destroyed car stays IsValid until GC and then sits at exactly 0,0,0 (X7)
local function gone(c)
    if not valid(c) or not valid(c.RootComponent) then return true end
    local p = c:K2_GetActorLocation()
    return p.X == 0 and p.Y == 0 and p.Z == 0
end
-- read several times per tick by several modules (665 lookups a minute on a guest, PT|perf 2026-10-22): reused for 100 ms,
-- each car is still checked on every call
local carList, carAt = {}, -1
RegisterLoadMapPreHook(function() carList, carAt = {}, -1 end)
local function cars()
    if os.clock() - carAt > 0.1 then carList, carAt = FindAllOf("BP_PlayerCarNew_C") or {}, os.clock() end
    local r = {}
    for _, c in ipairs(carList) do
        if inWorld(c) and not gone(c) then r[#r + 1] = c end
    end
    return r
end
-- the host's car: on the host its only car; on the guest the replicated one (Role 3 = the guest's own copy)
local function theCar(isHost)
    for _, c in ipairs(cars()) do
        if isHost or c.Role ~= 3 then return c end
    end
end
local function localCopies()
    local r = {}
    for _, c in ipairs(cars()) do if c.Role == 3 then r[#r + 1] = c end end
    return r
end
local function carManager() return first("BP_CarManager_C") end

-- the car's equipped container: one slot per car slot tag, one ItemInstance per installed part
local function equipped()
    local im = first("BP_InventoryManager_C")
    if not im then return end
    local box = {}
    im:GetCarEquippedContainer(box)
    local c = box.Inventory_CarEquipped
    return valid(c) and c or nil
end
local function itemOf(slot)
    local it
    slot.Items:ForEach(function(_, e) it = e:get() end)
    return valid(it) and it or nil
end
local function slotName(slot) return (slot.SlotName:ToString():gsub("^Car%.Equip%.", "")) end
local function archPath(it)
    local p = it.Archetype:GetFullName():match("^%S+ ([^%.]+)")
    return p and (p:sub(1, #PREFIX) == PREFIX and p:sub(#PREFIX + 1) or p) or "?"
end
local function archObject(p)
    if p:sub(1, 1) ~= "/" then p = PREFIX .. p end
    local full = p .. "." .. p:match("([^/]+)$")
    local o = StaticFindObject(full)
    if not valid(o) then o = LoadAsset(full) end
    return valid(o) and o or nil
end
local function manifestation(cm, name)
    local r, r2 = {}, {}
    cm:GetItemManifestationEquippedInSlot({ TagName = FName("Car.Equip." .. name) }, r, r2)
    local m = r.Manifestation
    return valid(m) and m or nil
end

-- property components of a part (health, fuel, battery), cached per manifestation
local classes, compCache = nil, {}
RegisterLoadMapPreHook(function() classes, compCache = nil, {} end)
local function propComps(m)
    classes = classes or {
        h = StaticFindObject(COMP .. "BP_HealthComponent.BP_HealthComponent_C"),
        f = StaticFindObject(COMP .. "BP_FuelableComponent.BP_FuelableComponent_C"),
        b = StaticFindObject(COMP .. "BP_BatteryComponent.BP_BatteryComponent_C"),
    }
    local key = m:GetAddress()
    local c = compCache[key]
    if c and common.resolve(c.lease) then
        local live = true
        for _, lease in pairs(c.components) do if not common.resolve(lease) then live = false; break end end
        if live then return c end
    end
    c = { owner = m:GetFullName(), lease = common.lease(m), components = {} }
    for k, cls in pairs(classes) do
        for _, x in ipairs(m:K2_GetComponentsByClass(cls)) do
            local comp = x:get()
            -- the gas cap and the charge port pass fuel and charge through; the tanks and batteries own it
            local n = comp:GetClass():GetFName():ToString()
            if not n:find("GasCap", 1, true) and not n:find("ChargePort", 1, true) then c[k], c.components[k] = comp, common.lease(comp); break end
        end
    end
    compCache[key] = c
    return c
end
local function readPart(c)
    local h, f, b
    if c.h and valid(c.h) then
        local t = { {}, {}, {}, {}, {}, {}, {}, {} }
        c.h:GetHealth(t[1], t[2], t[3], t[4], t[5], t[6], t[7], t[8])
        h = t[1].Health
    end
    if c.f and valid(c.f) then
        local t = { {}, {}, {}, {}, {}, {}, {} }
        c.f:GetFuelStatus(t[1], t[2], t[3], t[4], t[5], t[6], t[7])
        f = t[1].Fuel
    end
    if c.b and valid(c.b) then
        local t = { {}, {}, {}, {}, {} }
        c.b:GetBatteryStatus(t[1], t[2], t[3], t[4], t[5])
        b = t[1].BATTERY
    end
    return h, f, b
end
local function num(v) return v and string.format("%.1f", v) or "-" end

-- ARC (D12): both of its slots slide between the seats; nothing about it replicates, each side moves its own pair
local arcDone = {}
local arcAt = {} -- car address -> os.clock() of the next look (two FindAllOf scans every 250 ms before, on both sides)
local function moveArc(car)
    local k = car:GetAddress()
    if (arcAt[k] or 0) > os.clock() then return end
    arcAt[k] = os.clock() + 5 -- a re-installed ARC part is moved within 5 s
    for _, class in ipairs({ "BP_Carpart_Internal_Gobbler_C", "BP_Carpart_Internal_GobblerScreen_C" }) do
        for _, a in ipairs(FindAllOf(class) or {}) do
            if inWorld(a) and same(a:GetAttachParentActor(), car) then
                local slot = a.RootComponent:GetAttachParent()
                if valid(slot) and not arcDone[slot:GetFullName()] then
                    local r = slot.RelativeLocation
                    -- not yet moved: the slot is still on the near side of the half-way point along the shift
                    if r.X * ARC_SHIFT.X + r.Y * ARC_SHIFT.Y < (ARC_SHIFT.X ^ 2 + ARC_SHIFT.Y ^ 2) / 2 then
                        slot:K2_SetRelativeLocation(vec(r.X + ARC_SHIFT.X, r.Y + ARC_SHIFT.Y, r.Z), false, {}, true)
                        log("PT|car arc slot moved %s", slot:GetFullName())
                    end
                    arcDone[slot:GetFullName()] = true
                end
            end
        end
    end
end

-- doors and the rear hatch (BP_CarPart_Door_Base on SLOT_*Door / Slot_Trunk): slot name -> part
-- Opening only unlatches one; its mesh then swings on physics. The guest's copy stayed shut (no physics there), and the
-- host's door-state sync closed the guest's own opening 1-2 s later (hand playtest 2026-10-23).
local DOOR = "BP_CarPart_Door_Base_C"
local HOOD = "BP_Panel_Base_C"
local function guardReplicaDoor(door)
    if common.netMode()~='client'or os.getenv('PT_MUTATE')=='localdoorbreak'or not PTNative_Mute then return end
    if not(valid(door)and same(door:GetAttachParentActor(),theCar(false)))then return end
    PTNative_Mute(door:GetAddress(),'OnConstraintBroken_Event_0|BreakEvent')
    if valid(door.PhysicsConstraint)then door.PhysicsConstraint:SetAngularBreakable(false,0)end
end
local function doorParts(car)
    local r, list = {}, {}
    pcall(function() car:GetAttachedActors(list, true) end)
    for _, e in ipairs(list) do
        local a = e:get()
        if valid(a) and (a:GetClass():GetFName():ToString() == DOOR or a:GetClass():GetFName():ToString() == HOOD) then
            local ok, slot = pcall(function() return a.RootComponent.AttachParent:GetFName():ToString() end)
            if ok and (a:GetClass():GetFName():ToString() == DOOR or slot == "SLOT_Hood") then r[slot] = a end
        end
    end
    return r
end
local doorHold = 0 -- guest: until then its own door move (sent to the host) is not overridden
local entryDoor -- host: the door a guest opened last { part, at }; shut once they are seated (the game's entry does it itself)
local doorHeld -- guest: the host's last state during the hold, applied when it ends (else a shut showed only 3 s later)
local doorRest, doorSwung = {}, {} -- guest: part address -> the mesh's shut pose on its part; parts we posed open
local doorTargets = {}
RegisterLoadMapPreHook(function() doorTargets = {} end)

-- host -------------------------------------------------------------------------------------------------------------------

-- the car's door parts, kept 2 s (the 50 ms swing loop and every 250 ms sample walked its attached actors)
local doorCache, doorCacheAt, doorCacheCar = {}, -10, nil
local function doorsOf(car)
    local addr = car:GetAddress()
    local ok = doorCacheCar == addr and os.clock() - doorCacheAt < 2
    if ok then for _, d in pairs(doorCache) do if not valid(d) then ok = false; break end end end
    if not ok then doorCache, doorCacheAt, doorCacheCar = doorParts(car), os.clock(), addr end
    return doorCache
end
-- host: the parts lines of the last sample (see sample); the list of doors shut or open last time starts the swing watcher
local partLines, partCount, partsAt, partsCar = {}, 0, -1, nil
local swingUntil, lastDoorBits = 0, nil
local function swingFor(s) swingUntil = os.clock() + (s or 6) end
RegisterLoadMapPreHook(function() doorCache, doorCacheCar, partsAt, partsCar = {}, nil, -1, nil end)
-- a guest's part work (heal, damage, swap, fuel ...) is applied on the host first: a cached line would send the old state back
-- for up to 1 s and the guest's repair flickered away (guestparts "door stays repaired" broke)
net.tap = function(kind) if kind:find("^g%.parts%.") or kind:find("^g%.act%.") or kind:find("^g%.swap%.") then partsAt = -1 end end

local function sample(car, cm)
    local cont = equipped()
    if not cont then return end
    local ign = cm.CarIgnitionState
    local doors = 0
    for d = 0, 5 do
        local o = {}
        cm:GetDoorState(d, o)
        if o.Open then doors = doors | (1 << d) end
    end
    if doors ~= lastDoorBits then lastDoorBits = doors; swingFor() end
    local hb = false
    pcall(function() hb = car.VehicleController:GetParkingBrakeActive() end)
    local lines = { string.format("H\t%d\t%d\t%d\t%d\t%d", ign, cm.MyCarGearBox, cm.CarLightsOn and 1 or 0, hb and 1 or 0, doors) }
    lines[#lines + 1] = "C\t" .. car:GetFName():ToString()
    -- the part lines (about 30 slots, ~100 UE calls) are rebuilt at 1 Hz, or at once after a UpdatedCarEquip; the H and R lines
    -- stay at the tick's rate (health, fuel and battery drift slowly: the guest sees them 1 s late at most)
    if partsAt < 0 or os.clock() - partsAt > 1 or partsCar ~= car:GetAddress() then
        local n = 0
        local pl = {}
        cont.Slots:ForEach(function(_, e)
            local slot = e:get()
            local it = itemOf(slot)
            if it then
                local name = slotName(slot)
                local h, f, b
                local m = manifestation(cm, name)
                if m then h, f, b = readPart(propComps(m)) end
                n = n + 1
                pl[#pl + 1] = string.format("P\t%s\t%s\t%s\t%s\t%s", name, archPath(it), num(h), num(f), num(b))
            end
        end)
        partLines, partCount, partsAt, partsCar = pl, n, os.clock(), car:GetAddress()
    end
    for _, l in ipairs(partLines) do lines[#lines + 1] = l end
    local n = partCount
    -- an open door's mesh simulates physics, which detaches it (its "relative" transform is then the world's): its pose
    -- goes in the car's own space
    local ct = car:GetTransform()
    for slot, d in pairs(doorsOf(car)) do
        pcall(function()
            local m = d.MainMesh
            if not m:IsSimulatingPhysics(FName("None")) then return end
            local l = kml():InverseTransformLocation(ct, m:K2_GetComponentLocation())
            local r = kml():InverseTransformRotation(ct, m:K2_GetComponentRotation())
            lines[#lines + 1] = string.format("R\t%s\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f", slot, l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll)
        end)
    end
    lines[#lines + 1] = "E\t" .. n
    return table.concat(lines, "\n")
end

-- host hooks (listen only): a door verb or knock starts the swing watcher, a changed car loadout rebuilds the part lines.
-- Each keeps its slow timer fallback (the 2 s swing pass, the 1 s part lines); first fires are logged as PT|probe.
local DOORBP = "/Game/Gameplay/Inventory/Items/Car/Doors/BP_CarPart_Door_Base.BP_CarPart_Door_Base_C:"
local HOODBP = "/Game/Gameplay/Inventory/Items/Car/Panels/BP_Panel_Base.BP_Panel_Base_C:"
local hostHooked, probeN = false, {}
local healthDirty=false
local probeOk, probeLogged = {}, {} -- hook name -> registered; -> failure logged once
local function probe(name, fn)
    if probeOk[name] then return true end
    local ok, err = pcall(RegisterHook, name, function(...)
        if common.netMode() ~= "listen" then return end
        probeN[name] = (probeN[name] or 0) + 1
        if probeN[name] <= 3 then log("PT|probe car hook %s n=%d", name:match("[^:/%.]+$"), probeN[name]) end
        fn(...)
    end)
    if not ok and not probeLogged[name] then
        probeLogged[name] = true
        log("PT|probe car hook %s not registered: %s", name:match("[^:/%.]+$"), tostring(err))
    end
    probeOk[name] = ok
    return ok
end
local function hostHooks()
    if hostHooked then return end
    -- retried until all register: on the first listen tick the Blueprint classes may not be loaded yet
    local all = true
    for _, fn in ipairs({ "AttemptOpen", "AttemptShut", "ObjectKicked", "OnConstraintBroken_Event_0" }) do
        all = probe(DOORBP .. fn, function() swingFor() end) and all
    end
    for _, fn in ipairs({ "AttemptOpen", "AttemptShut", "OnConstraintBroken_Event_0" }) do
        all = probe(HOODBP .. fn, function() swingFor() end) and all
    end
    all = probe("/Game/Systems/Managers/BP_CarManager.BP_CarManager_C:UpdatedCarEquip", function() partsAt = -1 end) and all
    for _,fn in ipairs({'SetHealth','ModifyHealth'})do
        all=probe(COMP..'BP_HealthComponent.BP_HealthComponent_C:'..fn,function(self)
            if common.netMode()~='listen' then return end
            local owner=self:get():GetOwner()
            if valid(owner) and same(owner:GetAttachParentActor(),theCar(true))then partsAt=-1;healthDirty=true end
        end) and all
    end
    hostHooked = all
end

local lastSent, lastAt, lastGuests, lastH = nil, 0, 0, nil
local arcAt = -10
local function hostTick()
    hostHooks()
    local guests = net.guests()
    if #guests == 0 then lastSent, lastGuests = nil, 0; return end
    local car, cm = theCar(true), carManager()
    if not car or not cm then return end
    -- past the default 150 m net cull (from the guest's camera, which rides the guest's copy) the car stopped replicating: frozen in
    -- the garage while the host drove off, and in a zone the guest's world never streamed in around the real car (fell through)
    if os.getenv("PT_MUTATE") ~= "norelevant" and not car.bAlwaysRelevant then
        car.bAlwaysRelevant = true
        log("PT|car always relevant for the guest")
    end
    if os.clock() - arcAt > 5 then arcAt = os.clock(); moveArc(car) end -- a slot is moved once
    local s = sample(car, cm)
    if not s then return end
    local t = now()
    -- the whole state (~5 KB: every part with its asset path) went out whenever a number drifted: 52 KB/s of the guest's 100 KB/s
    -- while driving, and the guest's own pawn waited minutes for room (hand play 2026-10-24). Ignition, gear, lights, handbrake and
    -- doors (the H line) still go at once; the rest at most twice a second.
    local h = s:match("^[^\n]*")
    if #guests ~= lastGuests or h ~= lastH or (s ~= lastSent and (healthDirty or t - lastAt >= 0.5)) or t - lastAt > 3 then
        net.toGuests("g.car.s", s)
        lastSent, lastAt, lastGuests, lastH = s, t, #guests, h
        healthDirty=false
    end
end

-- Native wheel phase and steering travel separately, on an independent snapshot clock.
local wheelMotion = require("wheelmotion")
local wheelCar, wheelMeshes, wheelBodies, wheelBuffer = nil, {}, {}, {}
local wheelLast, wheelSentAt, wheelHostKey, wheelCarLease = nil, 0, nil, nil
local WHEEL_NAMES = { "FrontLeftWheel", "FrontRightWheel", "RearLeftWheel", "RearRightWheel" }
local function wheelMeshesOf(car)
    if not common.resolve(wheelCarLease) or not same(wheelCar, car) then
        wheelCarLease = common.lease(car)
        wheelCar, wheelMeshes, wheelBodies, wheelBuffer, wheelLast = car, {}, {}, {}, nil
        for _, wrapped in ipairs(car:K2_GetComponentsByClass(StaticFindObject("/Script/Engine.SceneComponent"))) do
            local c = wrapped:get()
            for i, name in ipairs(WHEEL_NAMES) do
                if c:GetFName():ToString() == name .. "_Mesh" then wheelMeshes[i] = c
                elseif c:GetFName():ToString() == name then wheelBodies[i] = c end
            end
        end
    end
    return wheelMeshes
end
RegisterLoadMapPreHook(function() wheelCar, wheelMeshes, wheelBodies, wheelBuffer, wheelHostKey = nil, {}, {}, {}, nil end)
net.on("g.motion.wheels", function(_, data)
    if common.netMode() ~= "client" then return end
    local car = theCar(false)
    if not car then return end
    wheelMeshesOf(car)
    local key, timestamp, rows = data:match("^([%w_]+)|([^\n]+)\n(.*)$")
    if not wheelHostKey or key ~= wheelHostKey then return end
    timestamp = tonumber(timestamp)
    if not timestamp or timestamp ~= timestamp or math.abs(timestamp) > 1e12 then return end
    local snapshot = { t = timestamp, at = os.clock(), wheels = {} }
    for line in rows:gmatch("[^\n]+") do
        local f = {}
        for token in (line .. ","):gmatch("([^,]*),") do
            local v = tonumber(token)
            if not v or v ~= v or math.abs(v) > 1e7 then return end
            f[#f + 1] = v
        end
        if #f ~= 9 or not wheelMeshes[f[1]] then return end
        snapshot.wheels[f[1]] = { p = vec(f[2], f[3], f[4]), r = { Pitch = f[5], Yaw = f[6], Roll = f[7] }, phase = f[8], omega = f[9] }
    end
    if not (snapshot.wheels[1] and snapshot.wheels[2] and snapshot.wheels[3] and snapshot.wheels[4]) then return end
    wheelMotion.push(wheelBuffer, snapshot)
end)
LoopInGameThreadWithDelay(50, function()
    if common.netMode() ~= "listen" or #net.guests() == 0 then return end
    local car = theCar(true)
    if not car then return end
    local lines, ct = {}, car:GetTransform()
    for i, mesh in ipairs(wheelMeshesOf(car)) do
        local wheel = wheelBodies[i]
        if not (valid(mesh) and valid(wheel)) then return end
        local p = toLocal(car, mesh:K2_GetComponentLocation())
        local r = kml():InverseTransformRotation(ct, mesh:K2_GetComponentRotation())
        local phase, omega = wheel:GetAngularPosition(), wheel:GetAngularVelocity()
        local steering = kml():ComposeRotators({ Pitch = math.deg(phase), Yaw = 0, Roll = 0 }, r)
        lines[#lines + 1] = string.format("%d,%.2f,%.2f,%.2f,%.3f,%.3f,%.3f,%.6f,%.6f", i, p.X, p.Y, p.Z, steering.Pitch, steering.Yaw, steering.Roll, phase, omega)
    end
    local rows = table.concat(lines, "\n")
    if rows ~= wheelLast or os.clock() - wheelSentAt > 1 then
        local data = string.format("%s|%.6f\n%s", car:GetFName():ToString(), os.clock(), rows)
        net.toGuests("g.motion.wheels", data)
        wheelLast, wheelSentAt = rows, os.clock()
    end
end)
LoopInGameThreadWithDelay(16, function()
    if common.netMode() ~= "client" or not valid(wheelCar) then return end
    if M.physicalProxyActive() then return end
    local a, b, u, extrapolate = wheelMotion.sample(wheelBuffer, os.clock())
    if not a then return end
    local ct = wheelCar:GetTransform()
    for i, target in pairs(b.wheels) do
        local from, mesh = a.wheels[i] or target, wheelMeshes[i]
        if valid(mesh) then
            local function lerp(x, y) return x + (y - x) * u end
            local p = vec(lerp(from.p.X, target.p.X), lerp(from.p.Y, target.p.Y), lerp(from.p.Z, target.p.Z))
            local steering = kml():RLerp(from.r, target.r, u, true)
            local rolling = { Pitch = -math.deg(wheelMotion.phase(from, target, u, extrapolate)), Yaw = 0, Roll = 0 }
            mesh:K2_SetWorldLocation(kml():TransformLocation(ct, p), false, {}, true)
            mesh:K2_SetWorldRotation(kml():TransformRotation(ct, kml():ComposeRotators(rolling, steering)), false, {}, true)
        end
    end
end)

-- C1: seat the guest at the mirrored seat and attach it (movement and collision off on both sides)
-- Steam playtest #12: a seated guest body stands at seat height, its legs hang under the car. The game has no sitting pose (its own
-- driver's body is never shown; ALS_MovementMode 5 changes nothing visible), so the legs are hidden while the guest sits.
local LEG_BONES = { "thigh_l", "thigh_r" }
local function sitPose(char, on)
    if os.getenv("PT_MUTATE") == "nosit" then return end
    -- Native driver mode suppresses the walking rotation solver without possessing the car.
    char['Set ALS_MovementMode Event'](char,on and 5 or 1)
    char.PercentInCar=on and 1 or 0
    local ok, sv = pcall(require, "survivor")
    if ok then sv.sit(char, on) end
    pcall(function()
        for _, b in ipairs(LEG_BONES) do
            if on then char.Mesh:HideBoneByName(FName(b), 0) else char.Mesh:UnHideBoneByName(FName(b)) end
        end
    end)
end
local seated = {} -- host: guest character full name -> true while our seat() holds it (the game attaches a new character as DRIVER, playtest 2026-10-23)
local function seatRotationError(char)
    local r=char.RootComponent.RelativeRotation
    return math.abs((r.Pitch+180)%360-180)+math.abs((r.Yaw+180)%360-180)+math.abs((r.Roll+180)%360-180)
end
-- what is under a spot on this side: "z=<impact z>" or "none" (diagnostic for the guest falling through the map after leaving the car)
local function groundAt(who, p)
    local ok, r = pcall(function()
        local hit = {}
        local KSL = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        local got = KSL:LineTraceSingle(who, vec(p.X, p.Y, p.Z + 50), vec(p.X, p.Y, p.Z - 3000), 0, false, { who }, 0, hit, true, {}, {}, 0)
        local h = hit.OutHit or hit
        return got and string.format("z=%.0f", h.ImpactPoint.Z) or "none"
    end)
    return ok and r or ("err " .. tostring(r))
end

local function seat(char, car)
    seated[char:GetFullName()] = true
    local lp = PASSENGER
    pcall(function()
        local t = {}
        local f = StaticFindObject(char:GetClass():GetFullName():match("^%S+ (.+)$") .. ":GetCarAttachTransformForCharacter")
        f(char, t)
        local d = toLocal(car, t.Translation)
        lp = vec(d.X, -d.Y, d.Z)
    end)
    -- the game's transform once came out 18 uu high (head in the roof, garage play 2026-10-24): only small corrections are kept
    if dist(lp, PASSENGER) > 8 then lp = PASSENGER end
    pcall(function() char.CharacterMovement:DisableMovement() end)
    char:SetActorEnableCollision(false)
    local r = car:K2_GetActorRotation()
    char:K2_SetActorLocationAndRotation(toWorld(car, lp), r, false, {}, true)
    char:K2_AttachToActor(car, NONE, 1, 1, 1, false)
    sitPose(char, true)
    -- tell the guest at once: the engine's attachment replication reached it 4-14 s later (it stood frozen by the shut door)
    if os.getenv("PT_MUTATE") ~= "noseatmsg" then pcall(function() net.toGuest(char.Controller, "g.car.seat", string.format("%.1f,%.1f,%.1f", lp.X, lp.Y, lp.Z)) end) end
    log("PT|car seated %s at %.1f,%.1f,%.1f", char:GetFullName(), lp.X, lp.Y, lp.Z)
end

local function guestChar(pc)
    local c = pc.Pawn
    return valid(c) and c:IsA(StaticFindObject("/Script/PenDriverPro.BaseCharacter")) and c or nil
end

-- Passenger transitions sample the game's own driver timelines; no global possession callbacks run.
local glides = {}
local exiting
local function noGlide() return os.getenv("PT_MUTATE") == "noglide" end
local function gliding(a) return valid(a) and (glides[a:GetFullName()]~=nil or(exiting~=nil and same(a,common.resolve(exiting))))end
M.gliding = gliding
local function stopGlide(a) if valid(a) then glides[a:GetFullName()] = nil end end
local function glideFlags(char, on)
    char.CharacterMovement.bIgnoreClientMovementErrorChecksAndCorrection = on
    char.CharacterMovement:SetComponentTickEnabled(not on)
    if on then
        char.CharacterMovement:StopMovementImmediately()
        char.CharacterMovement:DisableMovement()
        char:SetActorEnableCollision(false)
    end
end
local function upsideDown(car)
    local result={};car:IsUpsideDown(result)
    return result.Result
end
local function fade(char,from,to)
    local pc=localPC()
    if pc and same(pc.Pawn,char) then pc.PlayerCameraManager:StartCameraFade(from,to,0.15,{R=0,G=0,B=0,A=1},false,false) end
end
local function transition(char,car,entering,target,door,after)
    stopGlide(char)
    glideFlags(char,true)
    local profile=nativePassenger.timeline(char,entering)
    local g={a=char,car=car,actorLease=common.lease(char),carLease=common.lease(car),
        profile=profile,t0=UEHelpers.GetGameplayStatics():GetTimeSeconds(car:GetWorld()),from=toLocal(car,char:K2_GetActorLocation()),to=target,
        rotation=kml():InverseTransformRotation(car:GetTransform(),char:K2_GetActorRotation()),
        door=door,after=after,events={}}
    if valid(char.Controller)then g.controller=common.lease(char.Controller)end
    glides[char:GetFullName()]=g
    if same(localPC()and localPC().Pawn,char)then
        localPC():SetIgnoreMoveInput(true);localPC():SetIgnoreLookInput(true)
    end
    return g
end
LoopInGameThreadWithDelay(16,function()
    for key,g in pairs(glides)do
        local controller=g.controller and common.resolve(g.controller)
        if not (common.resolve(g.actorLease)and common.resolve(g.carLease))or(g.controller and not(controller and same(controller.Pawn,g.a)))then
            glides[key]=nil
            if common.netMode()=='client'then endPassengerView(g.a)end
        else
            local ok,err=pcall(function()
                local t=UEHelpers.GetGameplayStatics():GetTimeSeconds(g.car:GetWorld())-g.t0
                local values=nativePassenger.sample(g.profile,t)
                local point,percent=nativePassenger.position(kml(),g.profile,values,g.from,g.entryPoint or g.from,g.to)
                local alpha=g.profile.entering and percent or 1-percent
                local target=g.profile.entering and {Pitch=0,Yaw=0,Roll=0}or
                    kml():InverseTransformRotation(g.car:GetTransform(),{Pitch=0,Yaw=g.car:K2_GetActorRotation().Yaw+90,Roll=0})
                g.a:K2_SetActorLocationAndRotation(toWorld(g.car,point),kml():TransformRotation(g.car:GetTransform(),kml():RLerp(g.rotation,target,alpha,true)),false,{},true)
                g.a.PercentInCar=percent
                for event,at in pairs(g.profile.data.events)do
                    if t>=at and not g.events[event]then
                        g.events[event]=true
                        if event=='CameraBlendTrigger'and common.netMode()=='client'then beginPassengerView(g.a,g.car,1)end
                        if event=='TransitionBacktoPlayer'and common.netMode()=='client'then endPassengerView()end
                        if (event=='DoorShutNotify'or event=='DoorShut')and common.netMode()=='listen'then
                            local d=common.resolve(g.door);if d then d:AttemptShut()end
                        end
                    end
                end
                if t>=g.profile.data.length then
                    glides[key]=nil
                    local pc=localPC()
                    if pc and same(pc.Pawn,g.a)then pc:ResetIgnoreInputFlags()end
                    if g.after then g.after()end
                end
            end)
            if not ok then glides[key]=nil;log('PT|error native passenger transition %s',tostring(err))end
        end
    end
end)
RegisterLoadMapPreHook(function()glides={};exiting=nil end)
-- the front doors' entry points (EntranceLogicPoint arrows on the door part), car-local: the one nearest to p
local function doorPoint(car, p)
    local best, bd
    local arrow = StaticFindObject("/Script/Engine.ArrowComponent")
    for slot, d in pairs(doorParts(car)) do
        if slot == "SLOT_FrontRightDoor" then
            for _, c in ipairs(d:K2_GetComponentsByClass(arrow) or {}) do
                local o = c.get and c:get() or c
                if valid(o) and o:GetFName():ToString():find("EntranceLogicPoint", 1, true) then
                    local l = toLocal(car, o:K2_GetComponentLocation())
                    local dd = (l.X - p.X) ^ 2 + (l.Y - p.Y) ^ 2
                    if not bd or dd < bd then best, bd = l, dd end
                end
            end
        end
    end
    return best
end
local function glideIn(char,car,seatLocal,after)
    local door=doorParts(car).SLOT_FrontRightDoor
    local from=toLocal(car,char:K2_GetActorLocation())
    local point=doorPoint(car,from)or from
    -- Native entry offsets the door arrow by 75 cm in world Z.
    local w=toWorld(car,point);w.Z=w.Z-75
    local g=transition(char,car,true,seatLocal,valid(door)and common.lease(door),after)
    g.entryPoint=toLocal(car,w)
end

net.on("g.car.enter", function(pc)
    if not safety.active() or common.netMode() ~= "listen" then return end
    local char, car = guestChar(pc), theCar(true)
    if not char or not car then return end
    if same(char:GetAttachParentActor(), car) or gliding(char) then return end
    -- shortcut: no reach check (a client-side teleport did not move the guest on the host); add one when doors are real input
    log("PT|car enter from %.0f uu", dist(char:K2_GetActorLocation(), car:K2_GetActorLocation()))
    local function sit()
        if not (valid(char) and valid(car)) then return end
        glideFlags(char, false)
        seat(char, car)
        ov.post(ov.other() .. " entered the car")
    end
    -- far from the car (the host has the guest elsewhere: a client-side move, carsync's 87 m) there is no door to walk past
    local door=doorParts(car).SLOT_FrontRightDoor
    if valid(door) then door:AttemptOpen()end
    if noGlide() or upsideDown(car) or dist(char:K2_GetActorLocation(), car:K2_GetActorLocation())>600 then sit()
    else glideIn(char,car,PASSENGER,sit)end
end)

-- the car radio (its power button is the driver's highlight too) and the shifter: the parts attached to the car, looked up every 2 s
local parts, partsAt = {}, -99
local function carPart(car, class)
    if os.clock() - partsAt > 2 then parts, partsAt = {}, os.clock() end
    if parts[class] == nil then
        parts[class] = false
        for _, r in ipairs(FindAllOf(class) or {}) do
            if valid(r) and same(r:GetAttachParentActor(), car) then parts[class] = common.lease(r); break end
        end
    end
    local part = common.resolve(parts[class] or nil)
    return part and same(part:GetAttachParentActor(), car) and part or nil
end
local function carRadio(car) return carPart(car, "BP_CarPart_Internal_Radio_C") end

-- the seated guest turned the key or moved the shifter (P <-> D; P holds the parking brake): the host's own setters, then
-- the H line shows it on both sides. No key animation or failed-start chance (ManualSetIgnition_NoAnim: 0 off, 2 running).
net.on("g.car.ctl", function(pc, what)
    if common.netMode() ~= "listen" or os.getenv("PT_MUTATE") == "noguestctl" then return end
    local char, car, cm = guestChar(pc), theCar(true), carManager()
    if not (char and car and cm and same(char:GetAttachParentActor(), car)) then return end
    if what == "ign" then
        local to = cm.CarIgnitionState == 0 and 2 or 0
        pcall(function() car:ManualSetIgnition_NoAnim(to) end)
        log("PT|car ctl ign -> %d now %d", to, cm.CarIgnitionState)
    elseif what == "radio" then
        local r = carRadio(car)
        pcall(function() r.BP_RadioComponent:TogglePlayback() end)
        log("PT|car ctl radio toggled")
    elseif what == "radio_next" or what == "radio_prev" or what == "radio_louder" or what == "radio_quieter" then
        local r = carRadio(car)
        if not r then return end
        local rc = r.BP_RadioComponent
        if what == "radio_next" then rc:ChangeChannel(1)
        elseif what == "radio_prev" then rc:ChangeChannel(-1)
        elseif what == "radio_louder" then rc:VolUp()
        else rc:VolDown() end
    elseif what == "gear" then
        local to = cm.MyCarGearBox == 1 and 0 or 1
        pcall(function() car:ManualActivate_Gearbox(to, true) end)
        log("PT|car ctl gear -> %d now %d", to, cm.MyCarGearBox)
    end
end)

net.on("g.car.exit", function(pc)
    if common.netMode() ~= "listen" then return end
    local char, car = guestChar(pc), theCar(true)
    if not char or not car or not same(char:GetAttachParentActor(), car) then return end
    if gliding(char)then return end
    local result,safetyExit=nativePassenger.exit(car,kml())
    local p=result.Translation
    if not p or p.X~=p.X or p.Y~=p.Y or p.Z~=p.Z or dist(p,car:K2_GetActorLocation())>1500 then return end
    local target=toLocal(car,p)
    local door=doorParts(car).SLOT_FrontRightDoor
    if valid(door)then door:AttemptOpen()end
    local function finished()
        if not (valid(char)and valid(car)and valid(pc)and same(pc.Pawn,char))then return end
        seated[char:GetFullName()]=nil
        char:K2_DetachFromActor(1,1,1)
        local out=toWorld(car,target)
        char:K2_SetActorLocationAndRotation(out,{Pitch=0,Yaw=car:K2_GetActorRotation().Yaw+90,Roll=0},false,{},true)
        sitPose(char,false)
        glideFlags(char,false)
        char:SetActorEnableCollision(true)
        char.CharacterMovement:SetMovementMode(1,0)
        net.toGuest(pc,'g.car.out',string.format('%.2f|%.2f|%.2f',out.X,out.Y,out.Z))
        -- The guest sends no moves while seated, so the server's forced updates move its clock for the guest on and every move
        -- after the exit was dropped for about as long as the ride (frozen on the host, 2026-10-23). Unpossess resets the
        -- server's prediction data, Possess makes the client reset its own (proven live: moves accepted at once).
        -- The possess runs the game's single-player possession, which sees "the player is in the car" (the HOST, driving) and freezes
        -- the guest again: movement off, collision off; on the guest's side it fell through the road on its first jump (hand play
        -- 2026-10-24, host showed MOVE_None and no collision). Walking and collision go back on right after, and once more later.
        local function walk()
            if os.getenv("PT_MUTATE") == "noexitwalk" then return end
            if valid(char) and not valid(char:GetAttachParentActor()) then
                char:SetActorEnableCollision(true)
                -- the game puts a guest who joins while the host drives in the car with its capsule's own collision off (NoCollision,
                -- profile Custom): with the actor's collision back on it still fell through the ground on the host (zoneexit)
                if char.CapsuleComponent:GetCollisionEnabled() == 0 then char.CapsuleComponent:SetCollisionEnabled(3) end -- QueryAndPhysics
                char.CharacterMovement:SetMovementMode(1, 0)
                sitPose(char,false) -- possession can restore the driver's animation mode after the first exit reset
            end
        end
        common.defer(150, function()
            if os.getenv("PT_MUTATE") ~= "nostaleactions" and not (valid(pc) and same(pc.Pawn, char)) then return end
            local ok, e = pcall(function() if valid(pc) and valid(char) then pc:UnPossess(); pc:Possess(char); walk() end end)
            if not ok then log("PT|error car repossess %s", tostring(e)) end
            common.defer(500, function()
                if os.getenv("PT_MUTATE") ~= "nostaleactions" and not (valid(pc) and same(pc.Pawn, char)) then return end
                pcall(walk)
                pcall(function()
                    local cap = char.CapsuleComponent
                    log("PT|car guest after exit: mode=%d collision=%s capsule=%d static=%d dynamic=%d profile=%s", char.CharacterMovement.MovementMode,
                        tostring(char:GetActorEnableCollision()), cap:GetCollisionEnabled(), cap:GetCollisionResponseToChannel(0), cap:GetCollisionResponseToChannel(1),
                        cap:GetCollisionProfileName():ToString())
                end)
            end)
        end)
        log("PT|car guest left the car")
        ov.post(ov.other() .. " left the car")
    end
    if net.peerSupports(pc,'native-passenger')then
        net.toGuest(pc,'g.car.transition',string.format('%s|exit|%.3f|%.3f|%.3f|%d',net.worldToken(),target.X,target.Y,target.Z,(safetyExit or upsideDown(car))and 1 or 0))
    end
    if noGlide()or safetyExit or upsideDown(car)then finished()
    else transition(char,car,false,target,valid(door)and common.lease(door),finished)end
end)

net.on("g.car.hello", function() lastSent = nil end)

-- A character spawned while the host drives is attached by the game to the DRIVER's seat (stuck there, X dropped it through the
-- ground, once launched the car; Steam playtest 2026-10-23 #3, #17). Not seated by us: move it to the passenger seat. Checked every
-- frame: within the old 250 ms a guest respawned into the car body tore off doors, a panel and a wheel (hand play 2026-10-24).
LoopInGameThreadWithDelay(16, function()
    if not safety.active() or common.netMode() ~= "listen" or os.getenv("PT_MUTATE") == "nozonefix" then return end
    pcall(function()
        local car = theCar(true)
        if not car then return end
        for _, pc in ipairs(net.guests()) do
            local char = guestChar(pc)
            local on = char and same(char:GetAttachParentActor(), car)
            if char and not on then seated[char:GetFullName()] = nil end -- left by any path (death, unstick, the game's exit)
            if on and not seated[char:GetFullName()] then
                log("PT|car guest attached by the game, moved to the passenger seat")
                seat(char, car)
            end
            if on and not gliding(char)and seatRotationError(char)>0.1 then char:K2_SetActorRelativeRotation({Pitch=0,Yaw=0,Roll=0},false,{},true) end
        end
    end)
end)

-- guest ------------------------------------------------------------------------------------------------------------------

-- X7: chassis kinematic, vehicle controller off, placed every frame by motion-time Hermite interpolation of the replicated
-- transform (ported from the carride scenario's carlib.lua, mode "motion")
local function wrap(a) return (a + 180) % 360 - 180 end
local function hermite(a, b, s, k)
    local h = b[k] - a[k]
    local s2, s3 = s * s, s * s * s
    local h00, h10, h01, h11 = 2 * s3 - 3 * s2 + 1, s3 - 2 * s2 + s, -2 * s3 + 3 * s2, s3 - s2
    local function ax(c, vk) return h00 * a[c] + h10 * h * a[vk] + h01 * b[c] + h11 * h * b[vk] end
    -- Quaternion interpolation keeps a rollover continuous through Euler's pitch singularity.
    local rot = kml():RLerp({Pitch=a.pitch,Yaw=a.yaw,Roll=a.roll}, {Pitch=b.pitch,Yaw=b.yaw,Roll=b.roll}, s, true)
    return vec(ax("x", "vx"), ax("y", "vy"), ax("z", "vz")), rot
end
local function sample_at(buf, r, k)
    local n = #buf
    if n == 0 then return end
    for i = n - 1, 1, -1 do
        local a, b = buf[i], buf[i + 1]
        if a[k] <= r and r < b[k] then return hermite(a, b, (r - a[k]) / (b[k] - a[k]), k) end
    end
    local z = buf[n]
    if r < buf[1][k] then z = buf[1] end
    local dt = math.max(0, math.min(r - z[k], 0.25))
    return vec(z.x + z.vx * dt, z.y + z.vy * dt, z.z + z.vz * dt), { Pitch = z.pitch, Yaw = z.yaw, Roll = z.roll }
end
-- a motion time is the previous one plus the time the car needed for the distance at its replicated speed, pulled 10 %
-- per snapshot towards the arrival time so it cannot drift
local function motionTime(prev, t, p, v)
    if not prev then return t end
    local h = t - prev.t
    local sp = (math.sqrt(v.X ^ 2 + v.Y ^ 2 + v.Z ^ 2) + math.sqrt(prev.vx ^ 2 + prev.vy ^ 2 + prev.vz ^ 2)) / 2
    if sp > 50 then
        local d = math.sqrt((p.X - prev.x) ^ 2 + (p.Y - prev.y) ^ 2 + (p.Z - prev.z) ^ 2)
        h = math.max(0.3 * h, math.min(3 * h, d / sp))
    end
    local tm = prev.tm + h
    return tm + 0.1 * (t - tm)
end

-- Keep the host's sample times: packet arrival gaps are not the car's travel time.
local carMotion,carClock
local carPending = {}
RegisterLoadMapPreHook(function()carMotion,carClock=nil,nil;carPending={} end)
net.on("g.motion.car",function(_,data)
    if common.netMode()~="client" or not net.hostSupports("car-motion") or #data>1024 then return end
    local fields={}
    for f in data:gmatch('[^|]+')do fields[#fields+1]=f end
    if #fields~=11 or fields[1]~=net.worldToken() then return end
    for i=2,11 do
        fields[i]=tonumber(fields[i])
        if not fields[i] or fields[i]~=fields[i] or math.abs(fields[i])>1e9 then return end
    end
    if carMotion and fields[2]<=carMotion.source then return end
    local t=os.clock();local offset=t-fields[2]
    if not carClock then log('PT|car host-timed motion active') end
    -- Follow clock drift slowly; a delayed packet must not move the presentation clock abruptly.
    carClock=carClock and carClock+math.max(-0.0005,math.min(0.0005,(offset-carClock)*0.01)) or offset
    carMotion={source=fields[2],tm=fields[2]+carClock,t=t,
        p=vec(fields[3],fields[4],fields[5]),r={Pitch=fields[6],Yaw=fields[7],Roll=fields[8]},v=vec(fields[9],fields[10],fields[11])}
    carPending[#carPending+1] = carMotion
    if #carPending > 64 then table.remove(carPending, 1) end
end)
LoopInGameThreadWithDelay(50,function()
    if common.netMode()~="listen" then return end
    local guests=net.guests();local wanted=false
    for _,pc in ipairs(guests)do if net.peerSupports(pc,"car-motion")then wanted=true;break end end
    if not wanted then return end
    local car=theCar(true);if not car then return end
    local p,r,v=car:K2_GetActorLocation(),car:K2_GetActorRotation(),car:GetVelocity()
    local data=string.format('%s|%.6f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f',net.worldToken(),os.clock(),p.X,p.Y,p.Z,r.Pitch,r.Yaw,r.Roll,v.X,v.Y,v.Z)
    for _,pc in ipairs(guests)do if net.peerSupports(pc,"car-motion")then net.toGuest(pc,"g.motion.car",data)end end
end)

-- The guest's camera is set after the actors tick; a car placed from the UE4SS loop came after it, so the view lagged the car one
-- frame and the interior shook against it at speed (POV in car space p5-p95 ~8 uu, 2026-10-30). The car's own ReceiveTick runs in
-- the actor ticks, before the camera: the step runs there, the loop only stands in when the tick stops (mutation nocartick: loop only).
local TICK = os.getenv("PT_MUTATE") ~= "nocartick"
local LOOK = os.getenv("PT_MUTATE") ~= "nocarlook"
local passengerView
local function updatePassengerView()
    local v=passengerView;if not v then return end
    local car,pc=common.resolve(v.car),localPC()
    local char=common.resolve(v.char)
    if not(car and pc and char and same(pc.Pawn,char))then endPassengerView();return end
    local r=pc:GetControlRotation()
    local function clamp(a,lo,hi)return math.max(lo,math.min(hi,(a+180)%360-180))end
    car.CameraControllerRotation_Target={Pitch=clamp(r.Pitch,car.CameraPitchMinMaxAngles.X,car.CameraPitchMinMaxAngles.Y),
        Yaw=clamp(r.Yaw,car.CameraYawMinMaxAngles.X,car.CameraYawMinMaxAngles.Y),Roll=0}
end
beginPassengerView=function(char,car,blend)
    if passengerView or not LOOK then return end
    local pc=localPC();if not(pc and same(pc.Pawn,char))then return end
    local camera=car.FirstPersonCamera
    local loc=camera.RelativeLocation
    local base=toLocal(car,car.Socket_Camera:K2_GetComponentLocation())
    passengerView={char=common.lease(char),car=common.lease(car),location=vec(loc.X,loc.Y,loc.Z)}
    camera:K2_SetRelativeLocation(vec(loc.X,loc.Y-2*base.Y,loc.Z),false,{},true)
    local look=kml():InverseTransformRotation(car:GetTransform(),pc.PlayerCameraManager:GetCameraRotation())
    pc:SetControlRotation({Pitch=look.Pitch,Yaw=look.Yaw,Roll=0})
    car.CameraControllerRotation_Current={Pitch=look.Pitch,Yaw=look.Yaw,Roll=0}
    car['Car Actor Rotation Current']=car:K2_GetActorRotation()
    updatePassengerView()
    pc:SetViewTargetWithBlend(car,blend or 0,4,2,false)
end
endPassengerView=function(only)
    local v=passengerView
    if only and v and not same(common.resolve(v.char),only)then return end
    passengerView=nil
    local pc=localPC();if not v then return end
    local char,car=common.resolve(v.char),common.resolve(v.car)
    if pc and char and same(pc.Pawn,char)then
        local look=pc.PlayerCameraManager:GetCameraRotation()
        pc:SetViewTargetWithBlend(char,0,0,0,false)
        pc:SetControlRotation({Pitch=look.Pitch,Yaw=look.Yaw,Roll=0})
    end
    if car then
        local p=car.FirstPersonCamera.RelativeLocation
        car.FirstPersonCamera:K2_SetRelativeLocation(vec(v.location.X,v.location.Y,p.Z),false,{},true)
    end
end
RegisterLoadMapPreHook(function()passengerView=nil end)
local followed, followLoop, followUnmute = nil, nil, nil
local tickStep, tickAt, tickHooked = nil, 0, false
local function hookTick(car)
    if tickHooked or not TICK then return end
    tickHooked = pcall(RegisterHook, car:GetClass():GetFullName():gsub("^%S+ ", "") .. ":ReceiveTick", function(self)
        if tickStep and self:get():GetFullName() == followed then tickAt = os.clock(); updatePassengerView(); tickStep() end
    end)
    log("PT|car follow on the car's tick: %s", tostring(tickHooked))
end

-- Cosmetic constraints are created before the guest's local car is replaced by the host replica.
local cosmeticBindings,cosmeticBodies={},{}
RegisterLoadMapPreHook(function()cosmeticBindings,cosmeticBodies={},{} end)
LoopInGameThreadWithDelay(500,function()
    local mode=common.netMode();if mode~='client'and mode~='listen'then return end
    local car=theCar(mode=='listen');if not car or not valid(car.Chassis)then return end
    local keyBody=car.SM_Wagon_01_KeyPhysics
    if valid(keyBody)then
        local key=common.identity(car)..':key'
        cosmeticBodies[key]={body=common.lease(keyBody),car=common.lease(car),part=common.lease(car),kind='SM_Wagon_01_KeyPhysics',class=car:GetClass():GetFName():ToString()}
    end
    for _,entry in ipairs({{'BP_CarPart_Cosmetic_Bobble_Base_C','PhysicsConstraint','BobbleTop'},
                          {'BP_CarPart_Hanging_Base_C','PhysicsConstraint_Tree','HangingMesh'},
                          {'BP_CarPart_Cosmetic_Antenna_Base_C','PhysicsConstraint_Antenae','AntenaeDummyActor','Chassis'}})do
        for _,part in ipairs(FindAllOf(entry[1])or{})do
            if valid(part)and same(part:GetAttachParentActor(),car)and not(entry[3]=='AntenaeDummyActor'and os.getenv('PT_MUTATE')=='noantennamotion')then
                local key=common.identity(part)
                if key and cosmeticBindings[key]~=common.identity(car)then
                    local constraint,body=part[entry[2]],part[entry[3]]
                    if valid(constraint)and valid(body)then
                        if mode=="client"then constraint:SetConstrainedComponents(body,entry[4]and FName(entry[4])or NONE,car.Chassis,NONE)end
                        cosmeticBindings[key]=common.identity(car)
                        cosmeticBodies[key]={body=common.lease(body),car=common.lease(car),part=common.lease(part),kind=entry[3],class=part:GetClass():GetFName():ToString()}
                    end
                end
            end
        end
    end
end)
local cosmeticMotion=require('itemmotion')
local cosmeticBuffers,cosmeticSerial={},0
local cosmeticStream={BobbleTop='b',HangingMesh='h',SM_Wagon_01_KeyPhysics='k',AntenaeDummyActor='a'}
RegisterLoadMapPreHook(function()cosmeticBuffers,cosmeticSerial={},0 end)
LoopInGameThreadWithDelay(50,function()
    if common.netMode()~='listen'then return end
    local guests=net.guests();if #guests==0 then return end
    for _,entry in pairs(cosmeticBodies)do
        local body,part=common.resolve(entry.body),common.resolve(entry.part)
        if body and part then
            local xf=part:GetTransform()
            local p=kml():InverseTransformLocation(xf,body:K2_GetComponentLocation())
            local r=kml():InverseTransformRotation(xf,body:K2_GetComponentRotation())
            cosmeticSerial=cosmeticSerial+1
            local data=string.format('%s|%d|%s|%s|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f',net.worldToken(),cosmeticSerial,entry.kind,entry.class,p.X,p.Y,p.Z,r.Pitch,r.Yaw,r.Roll)
            local feature=entry.kind=='AntenaeDummyActor'and 'antenna-motion'or 'cosmetic-motion'
            for _,pc in ipairs(guests)do if net.peerSupports(pc,feature)then net.toGuest(pc,'g.motion.cosmetic.'..cosmeticStream[entry.kind],data)end end
        end
    end
end)
local function receiveCosmetic(_,data)
    if common.netMode()~='client'or #data>512 then return end
    local f={};for v in data:gmatch('[^|]+')do f[#f+1]=v end
    if #f~=10 or f[1]~=net.worldToken()or not cosmeticStream[f[3]]or not f[4]:match('^[%w_]+$')then return end
    if not net.hostSupports(f[3]=='AntenaeDummyActor'and 'antenna-motion'or 'cosmetic-motion')then return end
    for i=5,10 do f[i]=tonumber(f[i]);if not f[i]or f[i]~=f[i]or math.abs(f[i])>500 then return end end
    local serial=tonumber(f[2]);if not serial or serial%1~=0 or serial<0 or serial>1e9 then return end
    local b=cosmeticBuffers[f[3]]
    if b and (serial<=b.serial or b.class~=f[4])then if serial<=b.serial then return end;b=nil end
    if not b then b={class=f[4]};cosmeticBuffers[f[3]]=b end
    b.serial,b.at=serial,os.clock()
    local p,r=vec(f[5],f[6],f[7]),{Pitch=f[8],Yaw=f[9],Roll=f[10]}
    local last=b[#b];cosmeticMotion.push(b,p,r,b.at,last and last.p or p,last and last.r or r)
end
for _,suffix in pairs(cosmeticStream)do net.on('g.motion.cosmetic.'..suffix,receiveCosmetic)end
local function renderCosmetics()
    for _,entry in pairs(cosmeticBodies)do
        local b=cosmeticBuffers[entry.kind]
        local body,part=common.resolve(entry.body),common.resolve(entry.part)
        if b and b.class==entry.class and body and part then
            local a,z,u=cosmeticMotion.sample(b,os.clock())
            if a then
                if body:IsSimulatingPhysics(NONE)then body:SetSimulatePhysics(false)end
                local p=vec(a.p.X+(z.p.X-a.p.X)*u,a.p.Y+(z.p.Y-a.p.Y)*u,a.p.Z+(z.p.Z-a.p.Z)*u)
                local r={};for _,k in ipairs({'Pitch','Yaw','Roll'})do r[k]=a.r[k]+wrap(z.r[k]-a.r[k])*u end
                body:K2_SetWorldLocationAndRotation(kml():TransformLocation(part:GetTransform(),p),kml():TransformRotation(part:GetTransform(),r),false,{},true)
                -- Antenna sway is a material offset computed from this dummy's world position.
                if entry.kind=='AntenaeDummyActor'then part:UpdateAntennaPhysics()end
            end
        end
    end
end
-- Experimental proxy: the host remains authoritative; controls are presentation input on the guest.
RegisterLoadMapPreHook(function() proxyInput = nil end)
net.on("g.motion.physicalcar", function(_, data)
    if common.netMode() ~= "client" or not net.hostSupports("physical-car") then return end
    local epoch, th, brake, steer = data:match("^([^|]+)|([^|]+)|([^|]+)|([^|]+)$")
    th, brake, steer = tonumber(th), tonumber(brake), tonumber(steer)
    if epoch ~= net.worldToken() or not th or not brake or not steer or th ~= th or brake ~= brake or steer ~= steer
        or math.abs(th) > 1 or math.abs(brake) > 1 or math.abs(steer) > 1 then return end
    proxyInput = {th=th, brake=brake, steer=steer, at=os.clock()}
end)
LoopInGameThreadWithDelay(50, function()
    if common.netMode() ~= "listen" then return end
    local guests, car = net.guests(), theCar(true)
    if #guests == 0 or not car then return end
    local ok, data = pcall(function()
        local v = car.VehicleController
        return string.format("%s|%.3f|%.3f|%.3f", net.worldToken(), v.ThrottleInput, v.BrakeInput, v.SteerInput)
    end)
    if ok then for _, pc in ipairs(guests) do if net.peerSupports(pc, "physical-car") then net.toGuest(pc, "g.motion.physicalcar", data) end end end
end)

local function follow(car)
    if followLoop then CancelDelayedAction(followLoop) end
    if followUnmute then followUnmute() end
    pcall(function() car.Chassis:SetSimulatePhysics(false) end)
    pcall(function() car.VehicleController:SetComponentTickEnabled(false) end)
    local buf, gaps, last, delay, target = {}, {}, nil, 0.1, 0.1
    -- placed on the last sample's end point: nothing to do until the host's car moves again (a parked car cost the guest this
    -- loop's full price every frame, ~0.5 ms; part of 1-4 s a minute in the rendered profile, 2026-10-24)
    local settled = false
    local renderAt
    local name = car:GetFullName()
    log("PT|car follow %s", name)
    followed = name
    local physical, previousAt, stoppedAt, poseMuted = false, os.clock(), nil, false
    local carAddress=car:GetAddress()
    followUnmute=function() if poseMuted then PTNative_Unmute(carAddress);poseMuted=false end end
    local function step()
        local ok, err = pcall(function()
            local t, rm = os.clock(), car.ReplicatedMovement -- os.clock: wall time on Windows, no engine call each frame
            local dt = math.min(0.1, math.max(0, t - previousAt)); previousAt = t
            local enabled = M.physicalProxyActive()
            if enabled ~= physical then
                physical = enabled
                car.Chassis:SetSimulatePhysics(physical)
                car.VehicleController:SetComponentTickEnabled(physical)
                log("PT|car experimental physical proxy=%s", tostring(physical))
            end
            if physical then
                local vc = car.VehicleController
                vc.ThrottleInput, vc.BrakeInput, vc.SteerInput = proxyInput.th, proxyInput.brake, proxyInput.steer
                local v = rm.LinearVelocity
                if math.abs(proxyInput.th) < 0.01 and v.X^2 + v.Y^2 + v.Z^2 < 25 then
                    stoppedAt = stoppedAt or t
                    if t - stoppedAt >= 1 and os.getenv("PT_MUTATE") ~= "nostationaryguard" then
                        car.Chassis:SetPhysicsLinearVelocity(vec(0, 0, 0), false, NONE)
                        car.Chassis:SetPhysicsAngularVelocityInDegrees(vec(0, 0, 0), false, NONE)
                    end
                else stoppedAt = nil end
            else
                stoppedAt = nil
            end
            local motion=net.hostSupports("car-motion") and carMotion or nil
            -- Only the negotiated visual follower owns this car's pose; raw OnRep writes bypass its buffer.
            if motion and not physical and not poseMuted and PTNative_Mute and os.getenv('PT_MUTATE')~='nativecarpose' then
                poseMuted=PTNative_Mute(carAddress,'OnRep_ReplicatedMovement')
            elseif physical and poseMuted then
                PTNative_Unmute(car:GetAddress());poseMuted=false
            end
            if motion and last and not last.source then buf,gaps,last={},{},nil end
            local p = motion and motion.p or rm.Location
            local fresh = not last or (motion and motion.source~=last.source) or (not motion and (p.X ~= last.x or p.Y ~= last.y or p.Z ~= last.z))
            if not fresh and settled and not physical then return end
            if fresh then
                settled = false
                local r, v = motion and motion.r or rm.Rotation, motion and motion.v or rm.LinearVelocity
                local tm = motion and motion.tm or motionTime(last, t, p, v)
                if last then
                    table.insert(gaps, t - last.t)
                    if #gaps > 60 then table.remove(gaps, 1) end
                    local s = {}
                    for i, g in ipairs(gaps) do s[i] = g end
                    table.sort(s)
                    target = math.max(0.1, math.min(0.5, 1.5 * s[math.ceil(#s * 0.95)] + 0.02))
                else
                    delay = target
                end
                last = { t = t, tm = tm, source=motion and motion.source, x = p.X, y = p.Y, z = p.Z, vx = v.X, vy = v.Y, vz = v.Z, pitch = r.Pitch, yaw = r.Yaw, roll = r.Roll }
                local pending = motion and carPending or { {p=p,r=r,v=v,tm=tm,t=t} }
                for _, m in ipairs(pending) do
                    buf[#buf+1] = {tm=m.tm,x=m.p.X,y=m.p.Y,z=m.p.Z,vx=m.v.X,vy=m.v.Y,vz=m.v.Z,pitch=m.r.Pitch,yaw=m.r.Yaw,roll=m.r.Roll}
                    if #buf>64 then table.remove(buf,1) end
                end
                if motion then carPending={} end
            end
            delay = delay + (target - delay) * math.min(1,dt*2)
            -- Never rewind the presentation clock when jitter makes the buffer grow.
            renderAt = renderAt and renderAt + dt * math.max(0.9,math.min(1.1,1+(t-delay-renderAt)*0.5)) or t-delay
            local to, rot = sample_at(buf, renderAt, "tm")
            if to then
                if physical then
                    to = kml():VInterpTo(car:K2_GetActorLocation(), to, dt, 10)
                    rot = kml():RInterpTo(car:K2_GetActorRotation(), rot, dt, 10)
                end
                local cosmeticPose={}
                if not physical and os.getenv('PT_MUTATE')~='nocosmeticcarry'then
                    local before=car:GetTransform()
                    for key,entry in pairs(cosmeticBodies)do
                        local body=common.resolve(entry.body)
                        if not body or not common.resolve(entry.car)then cosmeticBodies[key]=nil
                        elseif same(common.resolve(entry.car),car) and not cosmeticBuffers[entry.kind]then
                            cosmeticPose[#cosmeticPose+1]={body=body,relative=kml():MakeRelativeTransform(body:K2_GetComponentToWorld(),before)}
                        end
                    end
                end
                car:K2_SetActorLocationAndRotation(to, rot, false, {}, true)
                local after=#cosmeticPose>0 and car:GetTransform()
                for _,entry in ipairs(cosmeticPose)do
                    entry.body:K2_SetWorldTransform(kml():ComposeTransforms(entry.relative,after),false,{},true)
                end
                updatePassengerView()
            end
            -- past the last sample by more than sample_at's 0.25 s of extrapolation: the pose no longer changes
            if last and t - delay > last.tm + 0.3 then settled = true end
        end)
        if not ok then log("PT|error car follow %s", tostring(err)) end
        local okc,errc=pcall(renderCosmetics);if not okc then log("PT|error cosmetic render %s",tostring(errc))end
    end
    tickStep = step
    hookTick(car)
    followLoop = LoopInGameThreadWithDelay(1, function()
        if not valid(car) then followUnmute();followUnmute=nil;CancelDelayedAction(followLoop); followLoop, followed, tickStep = nil, nil, nil; return end
        if os.clock() - tickAt > 0.2 then step() end
    end)
end

-- the guest's own copy of the car and its part actors
local function dedupe(car)
    for _, c in ipairs(localCopies()) do
        local n = 0
        for _, a in ipairs(FindAllOf("Actor") or {}) do
            if valid(a) and same(a:GetAttachParentActor(), c) then a:K2_DestroyActor(); n = n + 1 end
        end
        log("PT|car destroying local copy %s (%d parts)", c:GetFullName(), n)
        c:K2_DestroyActor()
    end
    local cm = carManager()
    if cm and not same(cm.NewCarActor, car) then cm.NewCarActor = car end
end

-- X8: once the host attached us, hold the replicated offset; the pawn arrives attached but far off its seat
local riding = nil
if os.getenv("PT_MUTATE") ~= "noridefree" then RegisterLoadMapPreHook(function() if riding then CancelDelayedAction(riding.loop); riding = nil end end) end
local function seatErr(char, car, off)
    local o = char.AttachmentReplication.LocationOffset
    if off and not same(char.AttachmentReplication.AttachParent, car) then o = off end
    return dist(toLocal(car, char:K2_GetActorLocation()), vec(o.X, o.Y, o.Z))
end
local function stopRide(char)
    endPassengerView()
    if riding then CancelDelayedAction(riding.loop) end
    riding = nil
    if valid(char) then
        sitPose(char, false)
        pcall(function() char:SetActorEnableCollision(true) end)
        pcall(function() char.CharacterMovement:SetComponentTickEnabled(true); char.CharacterMovement:SetMovementMode(1, 0) end)
    end
end
local exitFaded=false
RegisterLoadMapPreHook(function()exitFaded=false end)
net.on('g.car.transition',function(_,data)
    if common.netMode()~='client'or not net.hostSupports('native-passenger')then return end
    local epoch,kind,x,y,z,teleport=data:match('^([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([01])$')
    x,y,z=tonumber(x),tonumber(y),tonumber(z)
    if epoch~=net.worldToken()or kind~='exit'or not(x and y and z)or x~=x or y~=y or z~=z or math.max(math.abs(x),math.abs(y),math.abs(z))>1500 then return end
    local pc=localPC();local me=pc and pc.Pawn;local car=theCar(false)
    if not(valid(me)and car)or gliding(me)then return end
    exiting=common.lease(me)
    if teleport=='1'then exitFaded=true;fade(me,0,1);return end
    if riding then CancelDelayedAction(riding.loop);riding=nil end
    transition(me,car,false,vec(x,y,z),nil,function()endPassengerView()end)
end)
net.on("g.car.out", function(_, data)
    if common.netMode() ~= "client" or os.getenv("PT_MUTATE") == "noexitfix" then return end
    local me = localPC() and localPC().Pawn
    local x, y, z = data:match("^([^|]*)|([^|]*)|(.*)$")
    if not valid(me) or not x then return end
    if exiting and not same(common.resolve(exiting),me)then exiting=nil;return end
    exiting=nil
    local spot, car = vec(tonumber(x), tonumber(y), tonumber(z)), theCar(false)
    stopGlide(me)
    pcall(function()me:K2_DetachFromActor(1,1,1)end)
    stopRide(me)
    me:K2_SetActorLocationAndRotation(spot,{Pitch=0,Yaw=me:K2_GetActorRotation().Yaw,Roll=0},false,{},true)
    glideFlags(me,false)
    sitPose(me,false)
    if exitFaded then exitFaded=false;fade(me,1,0)end
    -- the camera and the controls stayed with the car: camera frozen, no walking (local playtest 2026-10-22)
    local pc = localPC()
    pcall(function() pc:ResetIgnoreInputFlags() end)
    pcall(function() pc:SetIgnoreLookInput(false); pc:SetIgnoreMoveInput(false) end)
    pcall(function() pc:SetViewTargetWithBlend(me, 0, 0, 0, false) end)
    pcall(function() me:EnableInput(pc) end)
    pcall(function() StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):SetInputMode_GameOnly(pc) end)
    local okv, view = pcall(function() return pc:GetViewTarget():GetFName():ToString() end)
    log("PT|car guest placed outside at %s,%s,%s view=%s", x, y, z, okv and view or "?")
end)

local function ride(char, car, off)
    local cm = char.CharacterMovement
    pcall(function() cm:StopMovementImmediately(); cm:DisableMovement(); cm:SetComponentTickEnabled(false) end)
    pcall(function() char:SetActorEnableCollision(false) end)
    local function place()
        local o = char.AttachmentReplication.LocationOffset
        -- the host's seat message comes before the replicated offset: its offset until the replicated one arrives
        if off and not same(char.AttachmentReplication.AttachParent, car) then o = off end
        char:K2_SetActorRelativeLocation(vec(o.X, o.Y, o.Z), false, {}, true)
        char:K2_SetActorRelativeRotation({Pitch=0,Yaw=0,Roll=0}, false, {}, true)
    end
    place()
    beginPassengerView(char,car)
    local pc=localPC();if pc and same(pc.Pawn,char)then pc:ResetIgnoreInputFlags()end
    sitPose(char, true)
    local fixes = 0
    local loop
    loop = LoopInGameThreadWithDelay(1, function()
        -- the pawn and car of a world that was freed: reading them is an access violation pcall cannot catch (guest rejoin crash)
        if os.getenv("PT_MUTATE") ~= "noridefree" and not (valid(char) and valid(car)) then CancelDelayedAction(loop); endPassengerView(); riding = nil; return end
        local ok = pcall(function()
            if not same(char:GetAttachParentActor(), car) then
                log("PT|car left the seat (fixes=%d)", fixes)
                stopRide(char)
                return
            end
            if seatErr(char, car, off) > 1 or seatRotationError(char)>0.1 then
                fixes = fixes + 1
                if fixes <= 3 then log("PT|car seat guard n=%d", fixes) end
                place()
            end
        end)
        if not ok then CancelDelayedAction(loop); endPassengerView(); riding = nil end
    end)
    riding = { loop = loop, car = car:GetFullName() }
    log("PT|car riding %s offset=%.1f,%.1f,%.1f", car:GetFullName(), char.AttachmentReplication.LocationOffset.X,
        char.AttachmentReplication.LocationOffset.Y, char.AttachmentReplication.LocationOffset.Z)
end
-- the host seated us (g.car.seat, sent with its attach): attach here at once instead of waiting seconds for the replicated attachment
local function seatMe(me, car, off)
    stopGlide(me) -- our own entry glide ends here at the latest
    local r = car:K2_GetActorRotation()
    me:K2_SetActorRotation(r, true)
    me:K2_AttachToActor(car, NONE, 1, 1, 1, false)
    ride(me, car, off)
end
local seatConfirmedAt = -math.huge -- guest: now() of the host's last g.car.seat
net.on("g.car.seat", function(_, data)
    if common.netMode() ~= "client" then return end
    seatConfirmedAt = now()
    local x, y, z = data:match("^([^,]*),([^,]*),(.*)$")
    local me, car = localPC() and localPC().Pawn, theCar(false)
    if not (x and valid(me) and car) or same(me:GetAttachParentActor(), car) then return end -- already seated by our own prediction
    local off = vec(tonumber(x), tonumber(y), tonumber(z))
    seatMe(me, car, off)
    log("PT|car seated by the host message at %.1f,%.1f,%.1f", off.X, off.Y, off.Z)
end)

-- Prediction: the guest walks in and sits down at once, as the host does the same; the host's g.car.seat confirms it. Waiting for the
-- host's walk-in to end first made every entry take 2.1-2.3 s on the guest's screen (friend session 2026-11-01). No confirmation
-- 4 s after we sat (the host refused: car gone, guest elsewhere on the host): stand up by the door again.
local function predictEnter(me, car)
    if noGlide() or os.getenv("PT_MUTATE") == "nopredict" or not (valid(me) and car) or riding or gliding(me) or valid(me:GetAttachParentActor()) then return end
    local t0 = now()
    local meLease, carLease = common.lease(me), common.lease(car)
    local function entered()
        if not (common.resolve(meLease) and common.resolve(carLease)) then return end
        if os.getenv("PT_MUTATE") ~= "nopredictseat" and seatConfirmedAt < t0 and not valid(me:GetAttachParentActor()) then
            seatMe(me, car, PASSENGER)
            log("PT|car seated by prediction")
        end
        common.defer(4000, function() pcall(function()
            if seatConfirmedAt >= t0 or not (common.resolve(meLease) and common.resolve(carLease))
                or not same(localPC() and localPC().Pawn, me)
                or (not net.hostSupports('intents') and same(me.AttachmentReplication.AttachParent, car)) then return end
            if same(me:GetAttachParentActor(), car) then pcall(function() me:K2_DetachFromActor(1, 1, 1) end) end
            stopRide(me)
            local d = doorPoint(car, PASSENGER)
            if d then me:K2_SetActorLocation(toWorld(car, vec(d.X, d.Y, d.Z + 20)), false, {}, true) end
            me:SetActorEnableCollision(true); me.CharacterMovement:SetMovementMode(1, 0)
            log("PT|car seat not confirmed by the host: standing up again")
        end) end)
    end
    if upsideDown(car)then
        fade(me,0,1)
        common.defer(150,function()if common.resolve(meLease)and common.resolve(carLease)then entered();fade(me,1,0)end end)
    else glideIn(me,car,PASSENGER,entered)end
end

-- Keep a short-lived target while the installed part's component is being created.
local healthTargets = {}
RegisterLoadMapPreHook(function() healthTargets = {} end)
local function retryHealth(name, arch, value)
    local target = { arch = arch, value = value, tries = 0 }
    healthTargets[name] = target
    local function retry()
        if healthTargets[name] ~= target or common.netMode() ~= "client" then return end
        target.tries = target.tries + 1
        local cm, cont = carManager(), equipped()
        local item
        if cont then cont.Slots:ForEach(function(_, e)
            local slot = e:get()
            if slotName(slot) == name then item = itemOf(slot) end
        end) end
        if item and archPath(item) ~= arch then healthTargets[name] = nil; return end
        if not (M.holdSlot and M.holdSlot(name)) and item and cm then
            local m = manifestation(cm, name)
            local c = m and propComps(m)
            local h = c and readPart(c)
            if h and math.abs(h - value) <= 0.05 then healthTargets[name] = nil; return end
            if h and valid(c.h) then c.h:SetHealth(value) end
        end
        if target.tries < 12 then common.defer(250, retry) else healthTargets[name] = nil end
    end
    common.defer(250, retry)
end

-- apply the host's state to our own car inventory (the manifestations on the replicated car follow it)
local function applyState(data)
    local cm, cont = carManager(), equipped()
    if not cm or not cont then return end
    local car = theCar(false)
    local head, parts, count, n, swing, hostKey = nil, {}, 0, nil, {}, nil
    for line in data:gmatch("[^\n]+") do
        local f = {}
        for x in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = x end
        if f[1] == "H" then head = f
        elseif f[1] == "C" then hostKey = f[2]
        elseif f[1] == "P" then parts[f[2]] = { arch = f[3], h = tonumber(f[4]), f = tonumber(f[5]), b = tonumber(f[6]) }; count = count + 1
        elseif f[1] == "R" then swing[f[2]] = { vec(tonumber(f[3]), tonumber(f[4]), tonumber(f[5])), { Pitch = tonumber(f[6]), Yaw = tonumber(f[7]), Roll = tonumber(f[8]) } }
        elseif f[1] == "E" then n = tonumber(f[2]) end
    end
    -- a truncated message must never look like "the host has no parts"
    if not head or n ~= count then log("PT|error car state message incomplete"); return end
    if hostKey and hostKey ~= wheelHostKey then wheelHostKey, wheelBuffer = hostKey, {} end
    local changed = 0
    cont.Slots:ForEach(function(_, e)
        local slot = e:get()
        local name = slotName(slot)
        local want, it = parts[name], itemOf(slot)
        if M.holdSlot and M.holdSlot(name) then return end -- the guest just swapped this part itself (guestswap.lua)
        if not want then
            healthTargets[name] = nil
            if it then slot:RemoveAllItems({}); changed = changed + 1; log("PT|car part removed %s", name); if ov.settled() then ov.post("%d car part{s} changed by the host", "info", "carpart") end end
            return
        end
        if not it or archPath(it) ~= want.arch then
            local arch = archObject(want.arch)
            if not arch then log("PT|error car archetype not found %s", want.arch); return end
            if it then slot:RemoveAllItems({}) end
            slot:SetItem(arch:CreateInstance(UEHelpers.GetWorldContextObject(), 0), {})
            changed = changed + 1
            log("PT|car part installed %s %s", name, want.arch)
            if ov.settled() then ov.post("%d car part{s} changed by the host", "info", "carpart") end
        end
        if want.h or want.f or want.b then
            local m = manifestation(cm, name)
            if m then
                local c = propComps(m)
                local h, f, b = readPart(c)
                if want.h and (not h or math.abs(h - want.h) > 0.05) then
                    if h and os.getenv("PT_MUTATE") ~= "healthretryonly" then c.h:SetHealth(want.h); changed = changed + 1 end
                    retryHealth(name, want.arch, want.h)
                else healthTargets[name] = nil end
                if want.f and f and math.abs(f - want.f) > 0.05 then c.f["Set Fuel"](c.f, want.f); changed = changed + 1 end
                if want.b and b and math.abs(b - want.b) > 0.05 then c.b["Set Battery"](c.b, want.b); changed = changed + 1 end
            elseif want.h then retryHealth(name, want.arch, want.h) end
        else healthTargets[name] = nil end
    end)
    if changed > 0 then
        pcall(function() cm:UpdateAggregateFuel() end)
        pcall(function() cm:UpdateAggregateBattery() end)
    end
    -- car-level state
    local ign, gear, lights, hb, doors = tonumber(head[2]), tonumber(head[3]), head[4] == "1", head[5] == "1", tonumber(head[6])
    if car then
        if cm.CarIgnitionState ~= ign then pcall(function() car:ManualSetIgnition_NoAnim(ign) end) end
        if cm.MyCarGearBox ~= gear then pcall(function() car:ManualActivate_Gearbox(gear, true) end) end
        pcall(function()
            if car.VehicleController:GetParkingBrakeActive() ~= hb then car.VehicleController:SetParkingBrakeActive(hb) end
        end)
    end
    if cm.CarLightsOn ~= lights then pcall(function() cm:SetCarLightsOn(lights) end) end
    if now() < doorHold then doorHeld = data; return end
    doorHeld = nil
    for d = 0, 5 do
        local o = {}
        cm:GetDoorState(d, o)
        local want = (doors >> d) & 1 == 1
        if o.Open ~= want then pcall(function() cm:SetDoorState(d, want) end) end
    end
    if not car then return end
    local ct = car:GetTransform()
    for slot, part in pairs(doorParts(car)) do
        pcall(function()
            local m = part.MainMesh
            local key = part:GetAddress()
            -- the shut pose: where the mesh sits on its part before anything swung it
            if not doorRest[key] and not swing[slot] and not m:IsSimulatingPhysics(FName("None")) then
                local l, r = m.RelativeLocation, m.RelativeRotation
                doorRest[key] = { parent = m.AttachParent, loc = vec(l.X, l.Y, l.Z), rot = { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll } }
            end
            local want = swing[slot]
            if want then
                if net.hostSupports("door-motion") then return end
                if m:IsSimulatingPhysics(FName("None")) then m:SetSimulatePhysics(false) end
                m:K2_SetWorldLocationAndRotation(kml():TransformLocation(ct, want[1]), kml():TransformRotation(ct, want[2]), false, {}, true)
                doorSwung[key] = true
            elseif doorSwung[key] and doorRest[key] then
                local rest = doorRest[key]
                if m:IsSimulatingPhysics(FName("None")) then m:SetSimulatePhysics(false) end
                if valid(rest.parent) then m:K2_AttachToComponent(rest.parent, FName("None"), 0, 0, 0, false) end
                m:K2_SetRelativeLocationAndRotation(rest.loc, rest.rot, false, {}, true)
                doorSwung[key] = nil
            end
        end)
    end
    net.baselineComplete("car")
end

-- guest: its own open/close of the host's car door goes to the host, which runs the same AttemptOpen on its part;
-- the result comes back with the car state
net.on("g.car.door", function(pc, data)
    if common.netMode() ~= "listen" then return end
    local slot, verb = data:match("^([^|]*)|?(.*)$")
    local pawn = valid(pc) and pc.Pawn
    if slot == "SLOT_Hood" and valid(pawn) and same(pawn:GetAttachParentActor(), theCar(true)) then return end
    local shut = verb == "shut"
    local car = theCar(true)
    local part = car and doorParts(car)[slot]
    if not valid(part) then log("PT|car door intent: no door at %s", tostring(slot)); return end
    pcall(function() if shut then part:AttemptShut() else part:AttemptOpen() end end)
    entryDoor = not shut and slot == "SLOT_FrontRightDoor" and { part = part, at = now() } or nil
    log("PT|car door intent %s %s applied", slot, shut and "shut" or "open")
end)

net.on("g.car.s", function(_, data)
    if common.netMode() ~= "client" then return end
    local ok, err = pcall(applyState, data)
    if not ok then log("PT|error car apply %s", tostring(err)) end
end)

-- C1: the game's door interaction ends in the door's EnterCar, then a broadcast of CommandEnterCar to every character of
-- this process, ours included (muted below). The intent goes to the host.
local pendingEnter
RegisterLoadMapPreHook(function()pendingEnter=nil end)
local function sendEnter()
    local char = localPC() and localPC().Pawn
    if not valid(char)or gliding(char)or valid(char:GetAttachParentActor())then return end
    if net.lifecycle()~='active' then
        local car=theCar(false)
        if not pendingEnter and valid(char) and car then
            local request={char=common.lease(char),car=common.lease(car),at=os.clock()}
            pendingEnter=request
            log('PT|car enter waiting for baseline')
            local function retry()
                if pendingEnter~=request then return end
                local me,c=common.resolve(request.char),common.resolve(request.car)
                if not (me and c and common.netMode()=='client' and same(localPC()and localPC().Pawn,me))
                    or os.clock()-request.at>180 or dist(me:K2_GetActorLocation(),c:K2_GetActorLocation())>600 then pendingEnter=nil;return end
                if net.lifecycle()~='active' then common.defer(100,retry);return end
                pendingEnter=nil
                if not valid(me:GetAttachParentActor()) then sendEnter();predictEnter(me,c) end
            end
            common.defer(100,retry)
        end
        return
    end
    log("PT|car enter intent sent=%s", tostring(net.toHost("g.car.enter")))
    return char
end
local function sendExit()
    local pc=localPC();if not(pc and riding)or gliding(pc.Pawn)then return end
    log("PT|car exit intent sent=%s", tostring(net.toHost("g.car.exit")))
end

local hooked, ctlWanted, aimed = false, false, nil
local doorHooks={}
local function hookAll()
    local init=DOORBP..'InitializePhysicsConstraint'
    if not doorHooks[init]and valid(StaticFindObject(init))then
        doorHooks[init]=pcall(RegisterHook,init,function(self)
            local door=self:get();guardReplicaDoor(door)
            if common.netMode()=='client'and same(door:GetAttachParentActor(),theCar(false))then door.MainMesh:SetSimulatePhysics(false)end
        end)
    end
    -- shutting too: a door the host opened is posed on the guest with its physics off, so a local shut did nothing (2026-10-23)
    for fn, suffix in pairs({ AttemptOpen = "", AttemptShut = "|shut" }) do
        for _, path in ipairs({DOORBP, HOODBP}) do
        local id=path..fn
        local f=StaticFindObject(id)
        if not doorHooks[id]and valid(f)then
        local okd, errd = pcall(RegisterHook, id, function(self)
            pcall(function()
                if common.netMode() ~= "client" then return end
                local part, car = self:get(), theCar(false)
                if not (valid(part) and car and same(part:GetAttachParentActor(), car)) then return end
                local slot = part.RootComponent.AttachParent:GetFName():ToString()
                if path == HOODBP and slot ~= "SLOT_Hood" then return end
                if slot == "SLOT_Hood" and riding then return end
                -- only our own physics swing needs protecting; a door the host opened is posed here, its shut animates from the host
                if suffix == "" or part.MainMesh:IsSimulatingPhysics(FName("None")) then doorHold = now() + 1.5 end
                log("PT|car door intent %s%s sent=%s", slot, suffix, tostring(net.toHost("g.car.door", slot .. suffix)))
                -- E opening the passenger's door from outside gets the guest in, as the driver's door does for the driver (the game
                -- itself only enters through the driver's door: the guest walked round to it and sat down on the other side)
                local me = localPC() and localPC().Pawn
                if slot == "SLOT_FrontRightDoor" and riding and os.getenv("PT_MUTATE") ~= "nopassdoorexit" then
                    sendExit()
                    return
                end
                if suffix == "" and slot == "SLOT_FrontRightDoor" and not riding and valid(me) and not gliding(me)
                    and not valid(me:GetAttachParentActor()) and os.getenv("PT_MUTATE") ~= "nopassdoor" then
                    local ready=sendEnter()
                    if ready then predictEnter(ready, car) end
                end
            end)
        end)
        doorHooks[id]=okd
        if not okd then log("PT|error car hook %s %s",fn,tostring(errd))end
        end
        end
    end
    if hooked then return end
    if not valid(StaticFindObject('/Game/Gameplay/Inventory/Items/Car/Doors/BP_CarPart_Door_Base.BP_CarPart_Door_Base_C:EnterCar'))then return end
    local ok, err = pcall(RegisterHook, "/Game/Gameplay/Inventory/Items/Car/Doors/BP_CarPart_Door_Base.BP_CarPart_Door_Base_C:EnterCar", function(self)
        local okc, e = pcall(function()
            if common.netMode() ~= "client" then return end
            local me = sendEnter()
            pcall(predictEnter, me, theCar(false))
            -- the door flow set this and waits for the (muted) enter to end it
            local door = self:get() -- a hook parameter must not outlive the callback
            common.defer(500, function() pcall(function() if valid(door) then door.PlayerStartedEnteringCar = false end end) end)
        end)
        if not okc then log("PT|error car door hook %s", tostring(e)) end
    end)
    if not ok then log("PT|error car hook EnterCar %s", tostring(err)); return end
    hooked = true
    -- The native interact command respects keyboard/controller bindings; dispatch it on the next tick.
    RegisterHook('/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C:Command Interact',function(self,pressed)
        if common.netMode()=='client'and riding and pressed:get()and same(self:get(),localPC()and localPC().Pawn)then ctlWanted=true end
    end)
end

-- Use the game's current action mappings for passenger radio controls, including controller bindings.
local radioActions = { ToggleRadio = "radio", Radio_ChannelUp = "radio_next", Radio_ChannelDown = "radio_prev", Radio_VolumeUp = "radio_louder", Radio_VolumeDown = "radio_quieter" }
StaticFindObject("/Script/Engine.Default__InputSettings").ActionMappings:ForEach(function(_, wrapped)
    local binding = wrapped:get()
    local action, key = radioActions[binding.ActionName:ToString()], binding.Key.KeyName:ToString()
    if action then
        common.onKey(key, function()
            if common.netMode() ~= "client" or not riding then return end
            local hm = first("BP_HighlightManager_C")
            if not (hm and hm.Enabled) then return end
            net.toHost("g.car.ctl", action)
        end)
    end
end)

-- The guest remains a character, so enable the dashboard's native highlights for that state; E is applied by the host.
local AIM_DEG, AIM_REACH = 12, 200
local controlHighlights = {}
local function aimAt(pc)
    local cam = pc.PlayerCameraManager
    local from, fwd = cam:GetCameraLocation(), kml():GetForwardVector(cam:GetCameraRotation())
    local best, bestCos = nil, math.cos(math.rad(AIM_DEG))
    for what, h in pairs(controlHighlights) do
        local comp = valid(h) and h.HighlightCollision:GetArrayNum() > 0 and h.HighlightCollision[1]
        if valid(comp) then
            local p = comp:K2_GetComponentLocation()
            local d = { X = p.X - from.X, Y = p.Y - from.Y, Z = p.Z - from.Z }
            local len = math.sqrt(d.X * d.X + d.Y * d.Y + d.Z * d.Z)
            local c = len > 1 and (d.X * fwd.X + d.Y * fwd.Y + d.Z * fwd.Z) / len or -1
            if len < AIM_REACH and c > bestCos then best, bestCos = what, c end
        end
    end
    return best
end

-- F8 on the guest: log what holds the controls, then give them back (camera and walking stayed locked after an exit,
-- local playtest 2026-10-22, cause not found yet)
local unstickWanted = false
common.onKey("F8", function() unstickWanted = true end)
local function unstick()
    local pc = localPC()
    local me = pc and pc.Pawn
    if not valid(me) then return end
    local s = {}
    local function probe(k, f) local ok, v = pcall(f); s[#s + 1] = k .. "=" .. (ok and tostring(v) or "?") end
    probe("look", function() return pc:IsLookInputIgnored() end)
    probe("move", function() return pc:IsMoveInputIgnored() end)
    probe("view", function() return pc:GetViewTarget():GetFName():ToString() end)
    probe("mode", function() return me.CharacterMovement.MovementMode end)
    probe("tick", function() return me.CharacterMovement:IsComponentTickEnabled() end)
    probe("parent", function() local p = me:GetAttachParentActor(); return p:IsValid() and p:GetFName():ToString() or "none" end)
    probe("riding", function() return riding ~= nil end)
    log("PT|car unstick %s", table.concat(s, " "))
    -- seated, it also gets out: the passenger door is the only other way since X went, and a door can be removed or broken off
    if riding and common.netMode() == "client" then sendExit() end
    -- the controller looked normal when stuck (2026-10-22): dump the game's own car/seat/input state on the character and its manager
    local function dump(tag, o)
        if not valid(o) then return end
        local out = {}
        pcall(function()
            local cls = o:GetClass()
            while cls and cls:IsValid() do
                cls:ForEachProperty(function(p)
                    local n = p:GetFName():ToString()
                    if n:find("Car") or n:find("Seat") or n:find("Driv") or n:find("Input") or n:find("Camera") or n:find("State") or n:find("Mode") or n:find("Lock") then
                        local ok, v = pcall(function() return o[n] end)
                        if ok and type(v) ~= "userdata" then out[#out + 1] = n .. "=" .. tostring(v)
                        elseif ok and v and v.IsValid and v:IsValid() and v.GetFName then out[#out + 1] = n .. "=" .. v:GetFName():ToString() end
                    end
                end)
                cls = cls:GetSuperStruct()
            end
        end)
        log("PT|car unstick %s %s", tag, table.concat(out, " "))
    end
    dump("char", me)
    dump("manager", FindFirstOf("BP_MainCharacterManager_C"))
    if riding and not same(me:GetAttachParentActor(), theCar(false)) then stopRide(me) end
    if not riding then
        pcall(function() me:K2_DetachFromActor(1, 1, 1) end)
        stopRide(me)
    end
    pcall(function() pc:ResetIgnoreInputFlags() end)
    pcall(function() pc:SetViewTargetWithBlend(me, 0, 0, 0, false) end)
    pcall(function() me:EnableInput(pc) end)
    pcall(function() StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):SetInputMode_GameOnly(pc) end)
end

local helloFor = nil
local function guestTick()
    if doorHeld and now() >= doorHold then
        local held = doorHeld
        doorHeld = nil
        local ok, err = pcall(applyState, held)
        if not ok then log("PT|error car apply %s", tostring(err)) end
    end
    if unstickWanted then
        unstickWanted = false
        local ok, err = pcall(unstick)
        if not ok then log("PT|error car unstick %s", tostring(err)) end
        if ok then ov.post("Controls reset", "info", "unstick") end
    end
    local car = theCar(false)
    if not car then return end
    hookAll()
    if os.getenv('PT_MUTATE')~='localdoorbreak'then
        for _,door in pairs(doorParts(car))do
            -- A replica's hinge must never spawn a loose part; the host alone owns breakage and loot.
            if door:GetClass():GetFName():ToString()==DOOR and PTNative_Mute then
                guardReplicaDoor(door)
            end
        end
    end
    local c0 = #localCopies()
    if c0 > 0 then dedupe(car) end
    if followed ~= car:GetFullName() then follow(car) end
    moveArc(car)
    local pc = localPC()
    local me = pc and pc.Pawn
    if valid(me) then
        -- our own enter and exit must not run locally; they are the host's job (a local exit crashed AC_CarAudio's tick, 2026-10-23)
        if PTNative_Mute then PTNative_Mute(me:GetAddress(), "CommandEnterCar|Exit Car") end
        if same(me:GetAttachParentActor(), car) then
            if not gliding(me)and(not riding or riding.car ~= car:GetFullName())then ride(me,car)end
        elseif riding and not gliding(me)then
            stopRide(me)
        end
    end
    if helloFor ~= car:GetFullName() then
        helloFor = car:GetFullName()
        net.toHost("g.car.hello")
    end
end

local controlCar, controlData, controlRetryAt = nil, {}, 0
local exitRig = {}
local function restoreControls()
    for _,e in ipairs(exitRig)do
        local component=common.resolve(e.component)
        if component then component:K2_SetRelativeTransform(e.transform,false,{},true)end
    end
    exitRig={}
    for h, saved in pairs(controlData) do
        if valid(h) then
            if saved.inside ~= nil and valid(h.ExtraData) then h.ExtraData.IsInside = saved.inside end
            if PTNative_Unmute then PTNative_Unmute(h:GetAddress()) end
        end
    end
    controlCar, controlData, controlHighlights = nil, {}, {}
end
RegisterLoadMapPreHook(function() controlCar, controlData, controlHighlights, aimed, ctlWanted = nil, {}, {}, nil, false end)
RegisterHook("/Script/PenDriverPro.BaseHighlightManager:PassesFilter", function(_, highlight)
    if common.netMode() ~= "client" then return end
    local pc=localPC()
    if pc and gliding(pc.Pawn)then return false end
    if not riding then return end
    local h = highlight:get()
    if not valid(h) then return end
    local owner = h:GetOwner()
    if not valid(owner) then return end
    local cls=owner:GetClass():GetFName():ToString()
    if cls==DOOR then return false end
    if cls ~= "BP_CarPart_Interactive_C" and cls ~= HOOD then return end
    if cls == "BP_CarPart_Interactive_C" then
        local slot = {}; owner:GetSlotComponent(slot)
        if valid(slot.SlotSceneComponent) then
            local name = slot.SlotSceneComponent:GetFName():ToString()
            if name == "SLOT_Windshield" or name == "SLOT_Hood" then return false end
        end
    end
    local parent=valid(owner.RootComponent)and owner.RootComponent.AttachParent
    if valid(parent) then
        local name=parent:GetFName():ToString()
        if name=="SLOT_Windshield" or name=="SLOT_Hood" then return false end
    end
end)
local function highlightControl(hm)
    if not aimed or not controlCar or os.getenv("PT_MUTATE") == "nopasshighlight" then return end
    local h = controlHighlights[aimed]
    if valid(h) and not same(hm.CurrentHighlight, h) then
        hm:SetHighlight(h)
    end
end
LoopInGameThreadWithDelay(16, function()
    if common.netMode() ~= "client" or not riding then
        aimed, ctlWanted = nil, false
        if controlCar then restoreControls() end
        return
    end
    local car, pc, hm = theCar(false), localPC(), first("BP_HighlightManager_C")
    if not (car and pc and hm) then return end
    if not same(controlCar, car) or (not valid(controlHighlights.gear) and os.clock() >= controlRetryAt) then
        restoreControls()
        controlCar = car
        controlRetryAt = os.clock() + 1
        controlHighlights.ign = car.Highlight_Key
        controlHighlights.exit = car.Highlight_ExitDoor
        for _,name in ipairs({'UICollision_ExitHandle','UICollision_ExitHandle2','DoorInteriorHighlightMesh'})do
            local c=car[name]
            if valid(c)then
                exitRig[#exitRig+1]={component=common.lease(c),transform=kml():MakeRelativeTransform(c:K2_GetComponentToWorld(),c.AttachParent:K2_GetComponentToWorld())}
                local p=c.RelativeLocation
                c:K2_SetRelativeLocation(vec(p.X,-p.Y,p.Z),false,{},true)
                if name=='DoorInteriorHighlightMesh'then local scale=c.RelativeScale3D;c:SetRelativeScale3D(vec(scale.X,-scale.Y,scale.Z))end
            end
        end
        -- Cosmetic shifters own their collision and mesh; the old car.Highlight_GearBox contains null references.
        for _, a in ipairs(FindAllOf("BP_Carpart_Shifter_Base_C") or {}) do
            if valid(a) and same(a:GetAttachParentActor(), car) then
                controlHighlights.gear = a.Highlight
                break
            end
        end
        local radio = carRadio(car)
        controlHighlights.radio = radio and radio.Highlight1 or nil -- a car without a radio (DLC zone, 2026-11-04): not false
        for what, h in pairs(controlHighlights) do
            if valid(h) then
                local saved = {}
                -- the radio too: left inside, the guest got no outline and no radio panel (live 2026-11-04)
                if valid(h.ExtraData) and os.getenv("PT_MUTATE") ~= "nopasshighlight" then
                    saved.inside = h.ExtraData.IsInside
                    h.ExtraData.IsInside = false -- the passenger remains a character, outside the native driver state
                end
                controlData[h] = saved
                if PTNative_Mute then PTNative_Mute(h:GetAddress(), "InteractPressed|InteractReleased") end
            end
        end
    end
    aimed = hm.Enabled and aimAt(pc) or nil
    highlightControl(hm) -- dashboard controls win over the ARC's broad selection volume
    if ctlWanted and aimed then
        if aimed=='exit'then sendExit()
        else log("PT|car ctl %s sent=%s",aimed,tostring(net.toHost("g.car.ctl",aimed)))end
    end
    ctlWanted = false
end)

LoopInGameThreadWithDelay(250, function()
    local mode = common.netMode()
    local ok, err
    if mode == "client" then ok, err = pcall(guestTick)
    elseif mode == "listen" then ok, err = pcall(hostTick)
    else
        riding, helloFor, followed = nil, nil, nil
        return
    end
    if not ok then log("PT|error car tick %s", tostring(err)) end
end)
-- host: while a door swings the state goes out at 20 Hz, at 4 Hz the guest saw its swing "like 3 fps" (hand playtest 2026-10-23).
-- The loop read every door's physics 20 times a second; it now works while swingUntil is ahead (set by the door hooks and by
-- a door bit change in the 4 Hz sample) and, in case a hook did not fire, once every 2 s.
local swingFallbackAt = 0
net.on("g.motion.doors", function(_, data)
    if common.netMode() ~= "client" or not net.hostSupports("door-motion") then return end
    local epoch, identity, rows = data:match("^([^\n]+)\n([^\n]+)\n(.*)$")
    if epoch ~= net.worldToken() or identity ~= wheelHostKey then return end
    local targets = {}
    for row in rows:gmatch("[^\n]+") do
        local f={};for v in row:gmatch("[^|]+") do f[#f+1]=v end
        if #f~=7 then return end
        for i=2,7 do local n=tonumber(f[i]);if not n or n~=n or math.abs(n)>1e7 then return end;f[i]=n end
        targets[f[1]]={p=vec(f[2],f[3],f[4]),r={Pitch=f[5],Yaw=f[6],Roll=f[7]}}
    end
    local t=os.clock()
    for slot, target in pairs(targets) do
        local old=doorTargets[slot]
        target.fromP,target.fromR,target.at=old and old.shownP or target.p,old and old.shownR or target.r,t
    end
    doorTargets=targets
end)
LoopInGameThreadWithDelay(16,function()
    if common.netMode()~="client" or os.clock()<doorHold then return end
    local car=theCar(false);if not car then return end
    local ct=car:GetTransform()
    for slot,part in pairs(doorsOf(car)) do
        local m=doorTargets[slot]
        if m and valid(part.MainMesh) then
            local u=math.min(1,(os.clock()-m.at)/0.075)
            m.shownP=kml():VLerp(m.fromP,m.p,u);m.shownR=kml():RLerp(m.fromR,m.r,u,true)
            local mesh=part.MainMesh
            mesh:SetSimulatePhysics(false)
            mesh:K2_SetWorldLocationAndRotation(kml():TransformLocation(ct,m.shownP),kml():TransformRotation(ct,m.shownR),false,{},true)
            doorSwung[part:GetAddress()]=true
        end
    end
end)
M.swingWork = 0 -- debug counter for scenarios: passes that read door physics
LoopInGameThreadWithDelay(50, function()
    if os.clock() >= swingUntil then
        if os.clock() - swingFallbackAt < 2 then return end
        swingFallbackAt = os.clock()
    end
    if common.netMode() ~= "listen" or #net.guests() == 0 then return end
    local ok, err = pcall(function()
        local car = theCar(true)
        if not car then return end
        M.swingWork = M.swingWork + 1
        local rows,ct={},car:GetTransform()
        for slot,d in pairs(doorsOf(car)) do
            local mesh=d.MainMesh
            if valid(mesh) and mesh:IsSimulatingPhysics(FName("None")) then
                local p=kml():InverseTransformLocation(ct,mesh:K2_GetComponentLocation())
                local r=kml():InverseTransformRotation(ct,mesh:K2_GetComponentRotation())
                rows[#rows+1]=string.format("%s|%.1f|%.1f|%.1f|%.1f|%.1f|%.1f",slot,p.X,p.Y,p.Z,r.Pitch,r.Yaw,r.Roll)
            end
        end
        for _,pc in ipairs(net.guests()) do
            if net.peerSupports(pc,"door-motion") then net.toGuest(pc,"g.motion.doors",net.worldToken().."\n"..car:GetFName():ToString().."\n"..table.concat(rows,"\n")) end
        end
        for _, d in pairs(doorsOf(car)) do
            local m = valid(d) and d.MainMesh
            if m and m:IsSimulatingPhysics(FName("None")) then
                local a = m:GetPhysicsAngularVelocityInDegrees(FName("None"))
                if a.X * a.X + a.Y * a.Y + a.Z * a.Z > 25 then swingFor(2); return hostTick() end
            end
        end
    end)
    if not ok then log("PT|error car door tick %s", tostring(err)) end
end)

M.exit = sendExit
M.unstick = function() unstickWanted = true end -- guestui.lua: second key and console command
-- for guestact.lua (the guest's car work and ARC)
M.theCar, M.carManager, M.equipped, M.itemOf, M.slotName = theCar, carManager, equipped, itemOf, slotName
M.manifestation, M.propComps, M.readPart = manifestation, propComps, readPart
return M
