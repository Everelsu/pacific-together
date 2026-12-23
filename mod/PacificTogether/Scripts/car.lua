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

local M = {}
-- PlayerCarState as the HOST's own state: 0 while we hold it at 1 for a guest driver (M.lift, see the junction lift below)
M.lift = false
function M.hs(cm) return M.lift and 0 or cm.PlayerCarState end
-- guestauth.lua's state (this chunk is at Lua's 200-locals limit): mine = the guest simulates the car it drives; host = the
-- host's car follows that guest's stream
M.ga = { mine = false, host = false }
local carView
function M.physicalProxyActive()
    local pi = carView and carView.getProxyInput() or nil
    return common.netMode() == "client" and net.hostSupports("physical-car") and pi ~= nil and os.clock() - pi.at < 1
end
if os.getenv("PT_MUTATE") == "nocarsync" then
    log("PT|car disabled (mutation nocarsync)")
    return M
end

local NONE = FName("None")
local PREFIX = "/Game/Gameplay/Inventory/Items/"
local COMP = "/Game/Gameplay/Inventory/GenericItemProperties/Components/"
-- P: X8, the driver's seat mirrored across the car's centre line
-- D: a guest at the wheel (guest driving, 2026-11-08)
-- a third player (D1, owner 2026-11-14): the rear seat behind the driver, the ARC body's spot mirrored; a fourth stays outside.
-- shortcut: X/Y from ARC_AT, Z the front seats' height, not measured in game; measure the rear bench if the body floats or sinks
local SPOTS = { D = { X = 46.2, Y = -45.8, Z = -12.3 }, P = { X = 46.2, Y = 45.8, Z = -12.3 }, R = { X = -45, Y = -43, Z = -12.3 } } -- one table: car.lua is at Lua's 200 locals
-- Fallback without the optional Navigator pak: car-local centre of collision bounds. The game puts both on the passenger seat (full ARC
-- body 74x80 cm centred 56,43; screen unit 36x48 cm centred 85,34): the guest sat inside them, also after the old fixed -70 shift
-- (measured 2026-11-09, friend's save). Screen: the gap between the front seats, behind the dash (X8's spot by the dash hid the
-- starter key); body (anchor slot): the rear seat behind the guest.
-- Screen Yaw 48: the game's focus camera hangs 73 uu off the screen; unturned it sat behind the driver's seat (car-local -6,-66) and
-- the seat back hid the screen; turned, it is at 53,-67 in front of the seat, facing the screen (measured 2026-11-16).
local ARC_AT = { BP_Carpart_Internal_GobblerScreen_C = { X = 25, Y = 0, Yaw = 48 }, BP_Carpart_Internal_Gobbler_C = { X = -45, Y = 43 } }
if os.getenv("PT_MUTATE") == "arcold" then -- test mutation: the old X8 spot by the dash
    ARC_AT = { BP_Carpart_Internal_GobblerScreen_C = { X = 85, Y = -8 }, BP_Carpart_Internal_Gobbler_C = { X = 56, Y = 0 } }
end

-- helpers -------------------------------------------------------------------------------------------------------------

local function valid(o) return o ~= nil and type(o) ~= "boolean" and o:IsValid() and not o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) end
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
-- each car is still checked on every call. 100 ms was still ~550 lookups a minute (rendered host 2026-11-12): 500 ms, sooner
-- when no live car is in the list (a car that just arrived)
local carList, carAt = {}, -1
RegisterLoadMapPreHook(function() carList, carAt = {}, -1 end)
local function cars()
    for pass = 1, 2 do
        if os.clock() - carAt > (pass == 1 and 0.5 or 0.1) then carList, carAt = FindAllOf("BP_PlayerCarNew_C") or {}, os.clock() end
        local r = {}
        for _, c in ipairs(carList) do
            if inWorld(c) and not gone(c) then r[#r + 1] = c end
        end
        if #r > 0 or pass == 2 then return r end
    end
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
    M.archCache = M.archCache or {}
    local cached = M.archCache[p]
    if valid(cached) then return cached end
    local full = p .. "." .. p:match("([^/]+)$")
    local o = StaticFindObject(full)
    if not valid(o) then o = LoadAsset(full) end
    if valid(o) then M.archCache[p] = o; return o end
    return nil
end
local function manifestation(cm, name)
    local r, r2 = {}, {}
    cm:GetItemManifestationEquippedInSlot({ TagName = FName("Car.Equip." .. name) }, r, r2)
    local m = r.Manifestation
    return valid(m) and m or nil
end

-- property components of a part (health, fuel, battery), cached per manifestation
local classes, compCache = nil, {}
RegisterLoadMapPreHook(function() classes, compCache, M.archCache, M.lastPartsSig, M.lastPartsCar, M.lastPartsMap, M.lastPartsAt = nil, {}, {}, nil, nil, nil, nil end)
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

-- ARC (D12): its parts are moved off the passenger seat (ARC_AT); nothing about it replicates, each side moves its own copies.
-- Placed by measured bounds, so both ARC versions (the story's early Doctor ARC sits in another slot) and a part re-installed or
-- swapped mid-session land on the same spot.
local arcAt = {} -- car address -> os.clock() of the next look (two FindAllOf scans every 250 ms before, on both sides)
local function moveArc(car)
    local k = car:GetAddress()
    if (arcAt[k] or 0) > os.clock() then return end
    arcAt[k] = os.clock() + 5 -- a re-installed ARC part is moved within 5 s
    for class, at in pairs(ARC_AT) do
        for _, a in ipairs(FindAllOf(class) or {}) do
            if inWorld(a) and same(a:GetAttachParentActor(), car) then
                local slot = a.RootComponent:GetAttachParent()
                if valid(slot) and os.getenv("PT_MUTATE") ~= "arcold" then
                    local ok, placed = pcall(require("navigator").place, car, a, slot, at.Yaw ~= nil)
                    if ok and placed then goto nextArc end
                    if not ok then log("PT|car navigator error %s", tostring(placed)) end
                end
                local r = valid(slot) and at.Yaw and slot.RelativeRotation
                local turned = r and math.abs(r.Yaw - at.Yaw) > 1
                if turned then -- turned about the slot's pivot; its bounds lag a frame, so it is placed at the next look 0.5 s on
                    slot:K2_SetRelativeRotation({ Pitch = r.Pitch, Yaw = at.Yaw, Roll = r.Roll }, false, {}, true)
                    arcAt[k] = os.clock() + 0.5
                end
                local o, e = {}, {}
                a:GetActorBounds(true, o, e, false)
                local c = toLocal(car, o)
                -- no collision yet (bounds empty): next look; within 2 cm: already there
                if not turned and valid(slot) and e.X > 1 and (math.abs(c.X - at.X) > 2 or math.abs(c.Y - at.Y) > 2) then
                    local w = toWorld(car, vec(at.X, at.Y, c.Z))
                    slot:K2_AddWorldOffset(vec(w.X - o.X, w.Y - o.Y, w.Z - o.Z), false, {}, true)
                    log("PT|car arc slot moved %s from %.0f,%.0f to %.0f,%.0f", slot:GetFullName(), c.X, c.Y, at.X, at.Y)
                    arcAt[k] = os.clock() + 1 -- bounds can lag the move: look again until it is within 2 cm
                end
                ::nextArc::
            end
        end
    end
end

-- doors and the rear hatch (BP_CarPart_Door_Base on SLOT_*Door / Slot_Trunk): slot name -> part
-- Opening only unlatches one; its mesh then swings on physics. The guest's copy stayed shut (no physics there), and the
-- host's door-state sync closed the guest's own opening 1-2 s later (hand playtest 2026-10-23).
local DOOR = "BP_CarPart_Door_Base_C"
local HOOD = "BP_Panel_Base_C"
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
M.dw = { ret = {}, last = {} } -- guest: ret = part address -> a door tweening back to its shut pose; sound() below
-- guest: the game's own door sounds, played on the door's audio component (the host's physics play them on its side only)
function M.dw.sound(part, slot, opened)
    if os.getenv("PT_MUTATE") == "nodoorvisual" then return end
    local k = tostring(slot) .. tostring(opened)
    if os.clock() - (M.dw.last[k] or -9) < 1.5 then return end -- a pose reset that repeats must not repeat the thud
    M.dw.last[k] = os.clock()
    local ok, err = pcall(function()
        -- no LoadAsset: loading a Wwise event here crashed the client (0x18); the trunk events are not always in memory, the side ones are
        local ev, n
        for _, kind in ipairs((slot:find("Trunk", 1, true) or slot == "SLOT_Hood") and { "trunk", "side" } or { "side" }) do
            n = "sfx_car_door_" .. kind .. (opened and "_opened_fully" or "_close_start")
            ev = StaticFindObject("/Game/WwiseAudio/Events/Vehicle/veh_incidentals/" .. n .. "." .. n)
            if valid(ev) then break end
        end
        local lib = StaticFindObject("/Game/Sound/Blueprints/BPFL_AudioFunctions.Default__BPFL_AudioFunctions_C")
        log("PT|car door sound %s ev=%s lib=%s", n, tostring(valid(ev)), tostring(valid(lib)))
        local at = valid(part.MainMesh) and part.MainMesh or part.RootComponent -- a hood panel has no MainMesh: a nil attach point crashed the client
        if valid(ev) and valid(lib) and valid(at) then lib:SpawnAndAttachOneShotAkComponent(at, ev, part, {}, {}) end
    end)
    if not ok then log("PT|error car door sound %s", tostring(err)) end
end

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

-- the car's per-slot interaction actors (BP_CarPart_Interactive_C), slot scene name -> actor, kept 5 s
local interCache, interAt, interCar = {}, -10, nil
local function interactives(car)
    if interCar == car:GetAddress() and os.clock() - interAt < 5 then return interCache end
    interCache, interAt, interCar = {}, os.clock(), car:GetAddress()
    for _, a in ipairs(FindAllOf("BP_CarPart_Interactive_C") or {}) do
        pcall(function()
            if not same(a:GetAttachParentActor(), car) then return end
            local s = {}; a:GetSlotComponent(s)
            if valid(s.SlotSceneComponent) and valid(a.Box) then interCache[s.SlotSceneComponent:GetFName():ToString()] = a end
        end)
    end
    return interCache
end
RegisterLoadMapPreHook(function() interCache, interCar = {}, nil end)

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
    -- the part lines (about 30 slots, ~100 UE calls) are rebuilt at 0.5 Hz when idle, or at once after UpdatedCarEquip / health change;
    -- the H and R lines stay at the tick's rate (fuel/battery drift slowly)
    if partsAt < 0 or os.clock() - partsAt > 2 or partsCar ~= car:GetAddress() then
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
        -- B: the slot boxes the host's game switched on. A rack attachment the host installed in the garage stayed without one
        -- on the guest (no outline, live 2026-11-09; the guest's game does not switch it on, also after a re-install)
        local on = {}
        for slot, a in pairs(interactives(car)) do
            pcall(function() local c = a.Box:GetCollisionEnabled(); if c ~= 0 then on[#on + 1] = slot .. "=" .. c end end)
        end
        table.sort(on)
        pl[#pl + 1] = "B\t" .. table.concat(on, ",")
        partLines, partCount, partsAt, partsCar = pl, n, os.clock(), car:GetAddress()
    end
    for _, l in ipairs(partLines) do lines[#lines + 1] = l end
    local n = partCount
    -- an open door's mesh simulates physics, which detaches it (its "relative" transform is then the world's): its pose
    -- goes in the car's own space. When every guest supports door-motion, car_doors.lua already streams 60 FPS door poses,
    -- so emit a constant presence marker to avoid resending the full 6 KB g.car.s state twice a second while a door sways.
    local allDoorMotion = true
    for _, g in ipairs(net.guests()) do
        if not net.peerSupports(g, "door-motion") then allDoorMotion = false; break end
    end
    local ct = not allDoorMotion and car:GetTransform() or nil
    for slot, d in pairs(doorsOf(car)) do
        pcall(function()
            local m = d.MainMesh
            if not m:IsSimulatingPhysics(FName("None")) then return end
            if allDoorMotion then
                lines[#lines + 1] = "R\t" .. slot .. "\t0\t0\t0\t0\t0\t0"
            else
                local l = kml():InverseTransformLocation(ct, m:K2_GetComponentLocation())
                local r = kml():InverseTransformRotation(ct, m:K2_GetComponentRotation())
                lines[#lines + 1] = string.format("R\t%s\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f", slot, l.X, l.Y, l.Z, r.Pitch, r.Yaw, r.Roll)
            end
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
    local ok, err = pcall(RegisterHook, name, function(self, ...)
        if common.netMode() ~= "listen" then return end
        probeN[name] = (probeN[name] or 0) + 1
        if probeN[name] <= 3 then log("PT|probe car hook %s n=%d", name:match("[^:/%.]+$"), probeN[name]) end
        fn(self, ...)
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
        all = probe(DOORBP .. fn, function(self)
            swingFor()
            if not M.localDoorAction then
                if fn == "AttemptOpen" and M.onHostDoorAction then M.onHostDoorAction(self, false)
                elseif fn == "AttemptShut" and M.onHostDoorAction then M.onHostDoorAction(self, true) end
            end
        end) and all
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

local protectCarDoors, softenCarInteraction -- defined below with collision helpers
local hostRiding, driverGuest, gliding, boarding, riding = false, nil, nil, nil, nil -- forward-declared (zero extra locals)
local lastSent, lastAt, lastGuests, lastH = nil, 0, 0, nil
local function hostTick()
    hostHooks()
    local guests = net.guests()
    if #guests == 0 then lastSent, lastGuests = nil, 0; return end
    local car, cm = theCar(true), carManager()
    if not car or not cm then return end
    protectCarDoors(car)
    if boarding then boarding.syncPassengerDoorHighlight(car, hostRiding) end
    local prevHcs = M.prevHostCarState or 0
    local curHcs = M.hs(cm)
    M.prevHostCarState = curHcs
    if prevHcs ~= 1 and curHcs == 1 then
        local fl = doorParts(car).SLOT_FrontLeftDoor
        if valid(fl) and boarding then boarding.verifyLatchAfter(fl, 1100, "SLOT_FrontLeftDoor") end
    elseif (prevHcs == 1 or prevHcs == 2) and curHcs == 0 then
        M.hostExitedAt = os.clock()
        local fl = doorParts(car).SLOT_FrontLeftDoor
        if valid(fl) and boarding then boarding.verifyLatchAfter(fl, 1100, "SLOT_FrontLeftDoor") end
    end
    for _, gpc in ipairs(guests) do
        local gc = valid(gpc) and gpc.Pawn
        if valid(gc) then softenCarInteraction(gc, car) end
    end
    -- Safety guard: if the host is on foot (not seated, not gliding, not transitioning, PlayerCarState == 0)
    -- yet CapsuleComponent collision was left disabled or vanilla ExitCarTimeline dropped them beneath the floor, rescue immediately.
    local hpc = localPC()
    local hme = hpc and hpc.Pawn
    if valid(hme) and not valid(hme:GetAttachParentActor()) and not (gliding and gliding(hme)) and not hostRiding and not M.hostTransitioning and curHcs == 0 then
        pcall(function()
            if valid(hme.CapsuleComponent) and hme.CapsuleComponent:GetCollisionEnabled() == 0 then
                if boarding then boarding.restoreCharAfterExit(hme) end
                hme:SetActorEnableCollision(true)
                log("PT|car restored stuck host capsule collision")
            end
            if M.hostExitedAt and os.clock() - M.hostExitedAt < 4.0 and boarding then
                local hl, cl = hme:K2_GetActorLocation(), car:K2_GetActorLocation()
                if hl.Z < cl.Z - 120 then
                    local safe = boarding.safeGroundPos(car, hme, vec(hl.X, hl.Y, cl.Z + 110))
                    hme:K2_SetActorLocation(safe, false, {}, true)
                    boarding.restoreCharAfterExit(hme)
                    hme:SetActorEnableCollision(true)
                    pcall(function() hme.CharacterMovement:StopMovementImmediately(); hme.CharacterMovement:SetMovementMode(1, 0) end)
                    log("PT|car rescued host from floor clip (%.0f -> %.0f)", hl.Z, safe.Z)
                end
            end
        end)
    end
    -- past the default 150 m net cull (from the guest's camera, which rides the guest's copy) the car stopped replicating: frozen in
    -- the garage while the host drove off, and in a zone the guest's world never streamed in around the real car (fell through)
    if os.getenv("PT_MUTATE") ~= "norelevant" and not car.bAlwaysRelevant then
        car.bAlwaysRelevant = true
        log("PT|car always relevant for the guest")
    end
    moveArc(car) -- throttled inside (5 s per car, 0.5 s after turning the screen)
    local s = sample(car, cm)
    if not s then return end
    local t = now()
    -- the whole state (~5 KB: every part with its asset path) went out whenever a number drifted: 52 KB/s of the guest's 100 KB/s
    -- while driving, and the guest's own pawn waited minutes for room (hand play 2026-10-24). Ignition, gear, lights, handbrake and
    -- doors (the H line) still go at once; the rest at most twice a second.
    local h = s:match("^[^\n]*")
    if #guests ~= lastGuests or h ~= lastH or (s ~= lastSent and (healthDirty or t - lastAt >= 0.5)) or t - lastAt > 8 then
        net.toGuests("g.car.s", s)
        lastSent, lastAt, lastGuests, lastH = s, t, #guests, h
        healthDirty=false
    end
end

-- Native wheel phase and steering live in car_wheels.lua (binary C++ Frame Type 5 with text fallback).
local wheels = require("car_wheels")({
    common = common, net = net, M = M, valid = valid, same = same,
    vec = vec, kml = kml, toLocal = toLocal, theCar = theCar,
})

-- C1: seat the guest at the mirrored seat and attach it (movement and collision off on both sides)
-- Steam playtest #12: a seated guest body stands at seat height, its legs hang under the car. The game has no sitting pose (its own
-- driver's body is never shown; ALS_MovementMode 5 changes nothing visible), so the legs are hidden while the guest sits.
local LEG_BONES = { "thigh_l", "thigh_r" }
local function sitPose(char, on)
    if os.getenv("PT_MUTATE") == "nosit" then return end
    local ok, sv = pcall(require, "survivor")
    if ok then sv.sit(char, on) end
    pcall(function()
        for _, b in ipairs(LEG_BONES) do
            if on then char.Mesh:HideBoneByName(FName(b), 0) else char.Mesh:UnHideBoneByName(FName(b)) end
        end
    end)
end
local reserved = {} -- host: guest character full name -> { spot, at }: chosen in g.car.enter, held while it glides in (5 s)
local seated = {} -- host: guest character full name -> its spot ("D", "P", "R") while our seat() holds it (the game attaches a new character as DRIVER, playtest 2026-10-23)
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

hostRiding = false -- host: the host sits in the passenger seat, seated by us (guest driving)
driverGuest = nil -- host: full name of the guest character seated at the wheel (it drives while the host does not)
local function seat(char, car, spot)
    local driver = spot == "D"
    seated[char:GetFullName()], reserved[char:GetFullName()] = spot, nil
    if driver then driverGuest = char:GetFullName() elseif driverGuest == char:GetFullName() then driverGuest = nil end
    local want = SPOTS[spot]
    local lp = want
    if spot ~= "R" then pcall(function()
        local t = {}
        local f = StaticFindObject(char:GetClass():GetFullName():match("^%S+ (.+)$") .. ":GetCarAttachTransformForCharacter")
        f(char, t)
        local d = toLocal(car, t.Translation) -- the driver's seat
        lp = driver and vec(d.X, d.Y, d.Z) or vec(d.X, -d.Y, d.Z)
    end) end
    -- the game's transform once came out 18 uu high (head in the roof, garage play 2026-10-24): only small corrections are kept
    if dist(lp, want) > 8 then lp = want end
    pcall(function() char:K2_DetachFromActor(1, 1, 1) end) -- a re-seat (the host took the wheel) attaches anew at the new spot
    pcall(function() char.CharacterMovement:DisableMovement() end)
    char:SetActorEnableCollision(false)
    local r = car:K2_GetActorRotation()
    char:K2_SetActorLocationAndRotation(toWorld(car, lp), { Pitch = 0, Yaw = r.Yaw, Roll = 0 }, false, {}, true)
    char:K2_AttachToActor(car, NONE, 1, 1, 1, false)
    sitPose(char, true)
    -- tell the guest at once: the engine's attachment replication reached it 4-14 s later (it stood frozen by the shut door)
    if os.getenv("PT_MUTATE") ~= "noseatmsg" then pcall(function() net.toGuest(char.Controller, "g.car.seat", string.format("%.1f,%.1f,%.1f", lp.X, lp.Y, lp.Z)) end) end
    log("PT|car seated %s at %.1f,%.1f,%.1f", char:GetFullName(), lp.X, lp.Y, lp.Z)
end

-- host: the seat a guest gets: the wanted one when free, else the passenger seat, else the rear one; nil when the car is full
function SPOTS.free(char, want)
    local here, taken, me = {}, {}, char:GetFullName()
    for _, g in ipairs(net.guests()) do local c = g.Pawn; if valid(c) then here[c:GetFullName()] = true end end
    for name, spot in pairs(seated) do if name ~= me and here[name] then taken[spot] = true end end
    for name, r in pairs(reserved) do if name ~= me and here[name] and os.clock() - r.at < 5 then taken[r.spot] = true end end
    if hostRiding then taken.P = true end
    local cm = carManager()
    if cm and M.hs(cm) ~= 0 then taken.D = true end
    for _, spot in ipairs({ want, "P", "R" }) do if spot and not taken[spot] then return spot end end
end

local function guestChar(pc)
    local c = pc.Pawn
    return valid(c) and c:IsA(StaticFindObject("/Script/PenDriverPro.BaseCharacter")) and c or nil
end

-- Getting in and out looks like a player doing it (after PDCoopNet's seatanim.lua, MIT, BroZYTnikkkk): the guest's body moves from
-- where it stands past the front door's entry point onto the seat in ~1.9 s, and on the way out from the seat past the door to
-- the exit spot in ~1.1 s, on both sides; before, it jumped onto the seat and back. The game's own entry and exit stay muted on
-- the guest (a local exit crashed AC_CarAudio's tick, 2026-10-23). Points are car-local, so a moving car carries the path.
--   in   the actor itself moves (movement and collision off; the host ignores the guest's moves meanwhile), then seat() attaches it
--   out  on the host the actor stands at the spot at once and only its mesh moves there (moving the actor threw the car aside in
--        PDCoopNet, exp257-260); the guest moves its own actor, then walks
local GLIDE_IN, GLIDE_OUT = { 0.8, 1.9 }, { 0.4, 1.1 } -- s: fallback timings if native timeline unavailable
local nativePassenger = require("passenger")
local beginPassengerView, endPassengerView, updatePassengerView -- defined near hookTick below
local glides = {} -- actor full name -> { a, car, pts, times, t0, mesh, rel0, yaw0, yaw1, pitch0, localCam, profile, events, after }
-- Temporary car-collision ignore (prevents door pinching, upward pops, and car launches during enter/exit until clear)
local carColSaved = {} -- char full name -> { capLease, ch, resp, ignored = { lease, ... } }
local function ignoreCarCollision(char, car, on)
    if not (valid(char) and valid(char.CapsuleComponent)) then return end
    local key = char:GetFullName()
    local cap = char.CapsuleComponent
    if on then
        if carColSaved[key] or not (valid(car) and valid(car.Chassis)) then return end
        pcall(function()
            local ch = car.Chassis:GetCollisionObjectType()
            local prev = cap:GetCollisionResponseToChannel(ch)
            local ignored = {}
            local function ignActor(a)
                if valid(a) then
                    pcall(function() cap:IgnoreActorWhenMoving(a, true) end)
                    ignored[#ignored + 1] = common.lease(a)
                end
            end
            ignActor(car)
            local att = {}
            pcall(function() car:GetAttachedActors(att, true) end)
            for _, e in ipairs(att) do ignActor(e:get()) end
            carColSaved[key] = { capLease = common.lease(cap), ch = ch, resp = prev, ignored = ignored }
            cap:SetCollisionResponseToChannel(ch, 0) -- ECR_Ignore
        end)
    else
        local s = carColSaved[key]
        if not s then return end
        carColSaved[key] = nil
        local c = common.resolve(s.capLease)
        if c then
            pcall(function() c:SetCollisionResponseToChannel(s.ch, s.resp) end)
            for _, lease in ipairs(s.ignored or {}) do
                local a = common.resolve(lease)
                if a then pcall(function() c:IgnoreActorWhenMoving(a, false) end) end
            end
        end
    end
end
-- Restore car collision only once the player has cleared the car/door (or after max 2.5 s)
local function restoreCarCollisionWhenClear(char, car)
    local charLease = common.lease(char)
    local carLease = car and common.lease(car) or nil
    local tries = 0
    local function check()
        tries = tries + 1
        local c = common.resolve(charLease)
        if not c then return end
        if gliding(c) or valid(c:GetAttachParentActor()) then return end
        local cr = carLease and common.resolve(carLease) or nil
        if cr and tries < 12 and dist(c:K2_GetActorLocation(), cr:K2_GetActorLocation()) < 245 then
            common.defer(200, check)
            return
        end
        ignoreCarCollision(c, nil, false)
    end
    common.defer(800, check)
end
-- Prevent pawns from physically shoving the simulating car chassis on foot while KEEPING full solid collision!
-- Never disable CapsuleComponent vs car channels on the host: UE4's server-authoritative CharacterMovement would
-- simulate the guest walking straight through the car and send ClientAdjustPosition, pulling the guest through the car.
local softPhysicsAt = {}
softenCarInteraction = function(char, car)
    if not valid(char) then return end
    local addr = char:GetAddress()
    local nowT = os.clock()
    if softPhysicsAt[addr] and nowT - softPhysicsAt[addr] < 0.5 then return end
    softPhysicsAt[addr] = nowT
    pcall(function()
        local cm = char.CharacterMovement
        if valid(cm) then
            cm.bEnablePhysicsInteraction = false
            cm.PushForceFactor = 0
            cm.InitialPushForceFactor = 0
            cm.TouchForceFactor = 0
            cm.StandingDownwardForceScale = 0
            cm.PushForcePointZOffsetFactor = 0
            cm.bPushForceUsingZOffset = false
            cm.bImpartBaseVelocityX = false
            cm.bImpartBaseVelocityY = false
            cm.bImpartBaseVelocityZ = false
        end
    end)
end
-- Prevent client-side door hinge breakage (doors flying off locally on bump/exit) and door-vs-pawn bonks.
-- Re-enforces ECC_Pawn=Ignore every 0.5 s because BP_CarPart_Door_Base:9298/9392 resets it to Block after EnterCar!
local protectedDoors, doorProtAt = {}, 0
protectCarDoors = function(car)
    if not valid(car) then return end
    local nowT = os.clock()
    local checkPawn = (nowT - doorProtAt >= 0.5)
    if checkPawn then doorProtAt = nowT end
    local isClient = common.netMode() == "client" and os.getenv("PT_MUTATE") ~= "localdoorbreak"
    for _, door in pairs(doorParts(car)) do
        if valid(door) then
            local addr = door:GetAddress()
            if not protectedDoors[addr] then
                protectedDoors[addr] = true
                if isClient and PTNative_Mute then pcall(PTNative_Mute, addr, "OnConstraintBroken_Event_0|BreakEvent") end
                pcall(function()
                    if isClient and valid(door.PhysicsConstraint) then
                        door.PhysicsConstraint:SetAngularBreakable(false, 0)
                        door.PhysicsConstraint:SetLinearBreakable(false, 0)
                    end
                    if valid(door.MainMesh) then
                        door.MainMesh:SetCollisionResponseToChannel(2, 0)
                    end
                end)
            elseif checkPawn then
                pcall(function()
                    if valid(door.MainMesh) and door.MainMesh:GetCollisionResponseToChannel(2) ~= 0 then
                        door.MainMesh:SetCollisionResponseToChannel(2, 0)
                    end
                end)
            end
        end
    end
end
-- Native MPC_Car:HoodBlend shader blend (0 = outside, 1 = inside cabin) used by PDP_MainCharacter timelines.
local mpcCar, kmatLib
local function setHoodBlend(char, v)
    pcall(function()
        if not valid(kmatLib) then kmatLib = StaticFindObject("/Script/Engine.Default__KismetMaterialLibrary") end
        if not (valid(mpcCar) and mpcCar:GetFName():ToString() == "MPC_Car") then
            mpcCar = StaticFindObject("/Game/Characters/PlayerCar/Art/MPC_Car.MPC_Car")
        end
        if valid(kmatLib) and valid(mpcCar) and valid(char) then
            kmatLib:SetScalarParameterValue(char, mpcCar, FName("HoodBlend"), v)
        end
    end)
end
RegisterLoadMapPreHook(function() carColSaved, protectedDoors, softPhysicsAt, doorProtAt, mpcCar = {}, {}, {}, 0, nil end)
local function noGlide() return os.getenv("PT_MUTATE") == "noglide" end
gliding = function(a) return valid(a) and glides[a:GetFullName()] ~= nil end
M.gliding = gliding -- desync.lua leaves a gliding body alone (its "repair" turned walking and collision back on mid-glide, carsync)
local function stopGlide(a) if valid(a) then glides[a:GetFullName()] = nil end end
local glideTickAt = 0
local function stepGlides()
    if not next(glides) then return end
    glideTickAt = os.clock()
    for key, g in pairs(glides) do
        local ok, err = pcall(function()
            if not (common.resolve(g.actorLease) and common.resolve(g.carLease)) then glides[key] = nil; return end
            local t = os.clock() - g.t0
            local dur = g.profile and g.profile.data.length or g.times[2]
            local localPos, camAlpha
            if g.profile then
                -- Reverse-entry exit: play EnterCarTimeline backwards (dur -> 0) so exit mirrors the smooth entry curve!
                local sampleT = g.reverse and math.max(0, dur - t) or t
                local vals = nativePassenger.sample(g.profile, sampleT)
                localPos, camAlpha = nativePassenger.position(kml(), g.profile, vals, g.pts[1], g.pts[2], g.pts[3])
                pcall(function() g.a.PercentInCar = camAlpha end)
                if g.localCam then setHoodBlend(g.a, camAlpha) end
                if not g.reverse and g.events and g.profile.data.events then
                    for ev, at in pairs(g.profile.data.events) do
                        if t >= at and not g.events[ev] then
                            g.events[ev] = true
                            if ev == "CameraBlendTrigger" and g.localCam and beginPassengerView then
                                -- Native PDP_MainCharacter CameraBlendTrigger: SetViewTargetWithBlend(car, 1.0, VTBlend_EaseInOut, 2.0)
                                beginPassengerView(g.a, g.car, 1.0, g.pts[3])
                            elseif ev == "TransitionBacktoPlayer" and g.localCam and endPassengerView then
                                -- Native PDP_MainCharacter TransitionBacktoPlayer: smooth blend back to character pawn
                                endPassengerView(g.a, 0.65)
                            elseif (ev == "DoorShutNotify" or ev == "DoorShut") and g.door and valid(g.door) then
                                g.doorShut = true
                                boarding.shutDoorAfter(g.door, 0, g.doorSlot)
                            end
                        end
                    end
                end
            else
                local et = g.reverse and math.max(0, dur - t) or t
                local a, b, u
                if et < g.times[1] then a, b, u = g.pts[1], g.pts[2], et / g.times[1]
                elseif et < g.times[2] then a, b, u = g.pts[2], g.pts[3], (et - g.times[1]) / (g.times[2] - g.times[1])
                else a, b, u = g.pts[3], g.pts[3], 1 end
                u = u * u * (3 - 2 * u) -- ease in and out
                localPos = vec(a.X + (b.X - a.X) * u, a.Y + (b.Y - a.Y) * u, a.Z + (b.Z - a.Z) * u)
                camAlpha = math.min(1, et / dur)
            end
            local w = toWorld(g.car, localPos)
            if g.mesh then -- the mesh where the actor would be, keeping its own offset to the actor
                g.mesh:K2_SetRelativeLocation(g.rel0, false, {}, true)
                local m, l = g.mesh:K2_GetComponentLocation(), g.a:K2_GetActorLocation()
                g.mesh:K2_SetWorldLocation(vec(m.X + w.X - l.X, m.Y + w.Y - l.Y, m.Z + w.Z - l.Z), false, {}, true)
            else
                g.a:K2_SetActorLocation(w, false, {}, true)
                local rawAlpha = math.max(0, math.min(1, camAlpha or (t / dur)))
                local k = g.reverse and (1 - rawAlpha) or rawAlpha
                local carYaw = g.car:K2_GetActorRotation().Yaw
                local exitSideY = g.reverse and g.pts[1].Y or g.pts[3].Y
                local targetYaw = g.entering == false and (carYaw + (exitSideY >= 0 and 90 or -90)) or carYaw
                local dy = ((targetYaw - g.yaw0 + 180) % 360) - 180
                g.a:K2_SetActorRotation({ Pitch = 0, Yaw = g.yaw0 + dy * k, Roll = 0 }, true)
                -- Only sweep ControlRotation on ENTER (before ViewTarget switches to car);
                -- on EXIT let the player's camera move freely without fighting their mouse or ViewTarget!
                if g.localCam and g.entering ~= false and not M.passengerView then
                    local pc = localPC()
                    if pc and valid(pc.Pawn) and same(pc.Pawn, g.a) then
                        local dp = -g.pitch0
                        pc:SetControlRotation({ Pitch = g.pitch0 + dp * k, Yaw = g.yaw0 + dy * k, Roll = 0 })
                    end
                end
            end
            if t >= dur then
                glides[key] = nil
                if g.mesh then g.mesh:K2_SetRelativeLocation(g.rel0, false, {}, true) end
                if g.after then g.after() end
            end
        end)
        if not ok then
            log("PT|error car glide %s", tostring(err))
            glides[key] = nil
            if g.after then pcall(g.after) end
        end
    end
end
LoopInGameThreadWithDelay(16, function()
    if not next(glides) then return end
    if os.clock() - glideTickAt > 0.03 then stepGlides() end
end)
-- Clear glides in-place (never reassign `glides = {}`) so car_hostpass.lua's ctx.glides reference always points to the live table!
RegisterLoadMapPreHook(function()
    for k in pairs(glides) do glides[k] = nil end
    M.hostTransitioning = false
    M.guestExiting = false
end)
local function glideFlags(char, on)
    pcall(function() char.CharacterMovement.bIgnoreClientMovementErrorChecksAndCorrection = on end)
    if on then
        pcall(function() char.CharacterMovement:StopMovementImmediately(); char.CharacterMovement:DisableMovement() end)
        pcall(function() char:SetActorEnableCollision(false) end)
    end
end
-- Unified vanilla-style boarding & door-swing choreography (BP_CarPart_Door_Base + PDP_MainCharacter).
boarding = require("car_boarding")({
    common = common, M = M, log = log, valid = valid, vec = vec, toLocal = toLocal, doorParts = doorParts, swingFor = swingFor,
    carManager = carManager, doorSwung = doorSwung, onHostDoorLatched = function() hostTick() end,
})

-- the front doors' entry points (EntranceLogicPoint arrows on the door part), car-local: per-door & side-aware
local function doorPoint(car, p, door, seatLocal)
    return boarding.entryPointFor(car, p, door, seatLocal)
end
-- host & client: the body moves onto the seat along the game's native EnterCarTimeline curve; then(...) when it is there
local function glideIn(char, car, seatLocal, after, door, doorSlot)
    local from = toLocal(car, char:K2_GetActorLocation())
    local mid = doorPoint(car, from, door, seatLocal) or from
    -- Native EnterCarTimeline uses CarEntryTransitionPoint + (0, 0, -75) as the doorway pivot height
    local entryPt = vec(mid.X, mid.Y, mid.Z - 75)
    boarding.prepCharForBoard(char)
    glideFlags(char, true)
    ignoreCarCollision(char, car, true)
    protectCarDoors(car)
    local okp, profile = pcall(nativePassenger.timeline, char, true)
    local pc = localPC()
    local isLocal = pc ~= nil and valid(pc.Pawn) and same(pc.Pawn, char)
    local view = isLocal and pc:GetControlRotation() or nil
    local yaw0 = view and view.Yaw or char:K2_GetActorRotation().Yaw
    local pitch0 = view and (((view.Pitch + 180) % 360) - 180) or 0
    glides[char:GetFullName()] = {
        a = char, car = car, actorLease = common.lease(char), carLease = common.lease(car),
        t0 = os.clock(), times = GLIDE_IN, yaw0 = yaw0, pitch0 = pitch0, yaw1 = car:K2_GetActorRotation().Yaw,
        localCam = isLocal, entering = true, profile = okp and profile or nil, events = {}, door = door, doorSlot = doorSlot,
        pts = { from, entryPt, seatLocal }, after = after,
    }
end
-- the exit spot on the passenger side: the game's own safe exit point is the driver's, mirrored across the car's centre line
-- when there is ground under the mirrored spot (ponytail: no wall check; the driver's spot is the fallback)
local function passengerSide(car, out)
    if os.getenv("PT_MUTATE") == "driverexit" then return out, "driver" end
    local l = toLocal(car, out)
    if l.Y >= 0 then return out, "passenger" end -- already on the passenger side
    local m = toWorld(car, vec(l.X, -l.Y, l.Z))
    local hit = false
    pcall(function()
        local KSL = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
        local h = {}
        hit = KSL:LineTraceSingle(car, vec(m.X, m.Y, m.Z + 50), vec(m.X, m.Y, m.Z - 300), 0, false, { car }, 0, h, true, {}, {}, 0)
    end)
    if hit then return m, "passenger" end
    return out, "driver (no ground on the passenger side)"
end

net.on("g.car.enter", function(pc, data)
    if not safety.active() or common.netMode() ~= "listen" then return end
    local char, car, cm = guestChar(pc), theCar(true), carManager()
    if not char or not car then return end
    if same(char:GetAttachParentActor(), car) or gliding(char) then return end
    -- the seat is the free one nearest the door used: the driver's door gets the wheel unless the host drives (or is getting in)
    local driver = data == "D" and os.getenv("PT_MUTATE") ~= "noguestdrive"
    if cm and M.hs(cm) ~= 0 then driver = false end
    if hostRiding and os.getenv("PT_MUTATE") ~= "noguestdrive" then driver = true end
    local spot = SPOTS.free(char, driver and "D" or "P")
    if not spot then net.toGuest(pc, "g.car.full", ""); log("PT|car full, %s stays outside", char:GetFullName()); return end
    reserved[char:GetFullName()] = { spot = spot, at = os.clock() } -- a second guest entering during the glide gets another seat
    -- shortcut: no reach check (a client-side teleport did not move the guest on the host); add one when doors are real input
    log("PT|car enter from %.0f uu", dist(char:K2_GetActorLocation(), car:K2_GetActorLocation()))
    local doorSlot = (spot == "D") and "SLOT_FrontLeftDoor" or (spot == "R") and "SLOT_RearLeftDoor" or "SLOT_FrontRightDoor"
    local door = (entryDoor and now() - entryDoor.at < 8 and valid(entryDoor.part) and entryDoor.part) or doorParts(car)[doorSlot]
    entryDoor = nil
    local function sit()
        if not (valid(char) and valid(car)) then return end
        glideFlags(char, false)
        seat(char, car, spot)
        if valid(door) then boarding.shutDoorAfter(door, 260, doorSlot) end
        ov.post(ov.nameOf(pc) .. " entered the car")
    end
    -- far from the car (the host has the guest elsewhere: a client-side move, carsync's 87 m) there is no door to walk past
    if noGlide() or dist(char:K2_GetActorLocation(), car:K2_GetActorLocation()) > 600 then sit() else glideIn(char, car, SPOTS[spot], sit, door, doorSlot) end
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
        -- 0 off, 1 starting, 2 running: a press while it is starting finishes the start (it read as running and switched the engine off:
        -- "Starting engine" stuck, friend session 2026-11-15)
        local to = cm.CarIgnitionState == 2 and 0 or 2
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
        local to = cm.MyCarGearBox == 1 and 0 or 1 -- 0 = Drive, 1 = Park
        pcall(function() car:ManualActivate_Gearbox(to, true) end)
        pcall(function() car.VehicleController:SetParkingBrakeActive(to == 1) end)
        log("PT|car ctl gear -> %d now %d", to, cm.MyCarGearBox)
    elseif what == "lights" then
        pcall(function() car:ToggleHeadlights() end)
        log("PT|car ctl lights now %s", tostring(cm.CarLightsOn))
    elseif what == "wipers" then
        pcall(function() car:ToggleWiperBlades() end)
        log("PT|car ctl wipers toggled")
    elseif what == "horn" then
        -- the controller's quick honk: start, end after 0.5 s (a key release is not sent)
        pcall(function() cm:StartHornHonk(FName("Player")) end)
        common.defer(500, function() pcall(function() cm:EndHornHonk(FName("Player")) end) end)
    end
end)

net.on("g.car.exit", function(pc, what)
    if common.netMode() ~= "listen" then return end
    local char, car = guestChar(pc), theCar(true)
    if not char or not car or not same(char:GetAttachParentActor(), car) then
        log("PT|car exit ignored: char=%s car=%s attached=%s", tostring(char ~= nil), tostring(car ~= nil), tostring(char ~= nil and car ~= nil and same(char:GetAttachParentActor(), car)))
        return
    end
    -- the game does not let the driver out of a fast car either; the guest stood in the way of the rolling car and died (2026-11-15).
    -- "force" (the unstick) always leaves.
    local okv, v = pcall(function() return car:GetVelocity() end)
    if okv and what ~= "force" and math.sqrt(v.X * v.X + v.Y * v.Y) > 500 and os.getenv("PT_MUTATE") ~= "noexitgate" then
        log("PT|car exit refused: the car moves at %.0f uu/s", math.sqrt(v.X * v.X + v.Y * v.Y))
        return
    end
    local wasDriver = driverGuest == char:GetFullName()
    local rear = seated[char:GetFullName()] == "R" -- behind the driver: out on the driver's side
    seated[char:GetFullName()] = nil
    if wasDriver then driverGuest = nil end
    char:K2_DetachFromActor(1, 1, 1)
    sitPose(char, false)
    -- the game's own exit spot for the driver (traces for a free, grounded place): a fixed 2.5 m to the left put the guest inside the
    -- ground or a rail on a highway (hand play 2026-10-24, stuck under the road); beside the driver's door when it finds none
    local out, side = nil, (wasDriver or rear) and "driver" or "passenger"
    if os.getenv("PT_MUTATE") ~= "noexitspot" then
        if not (wasDriver or rear) then
            -- Native mirrored safe-exit trace on the passenger side (checks walls, trees, ground & obstacles)
            local okP, xf, failed = pcall(nativePassenger.exit, car, kml())
            if okP and xf and xf.Translation and not failed then
                local t, c = xf.Translation, car:K2_GetActorLocation()
                if (t.X - c.X) ^ 2 + (t.Y - c.Y) ^ 2 < 600 ^ 2 then out = vec(t.X, t.Y, t.Z + 2) end
            end
        end
        if not out then
            local okE, e = pcall(function()
                local o, f = {}, {}
                car:LocateSafeExitPoint(o, f)
                local t = o.Translation
                local c = car:K2_GetActorLocation()
                if t and not f.Failed_UsingSafetyTrace and (t.X - c.X) ^ 2 + (t.Y - c.Y) ^ 2 < 600 ^ 2 then out = vec(t.X, t.Y, t.Z + 2) end
            end)
            if not okE then log("PT|car safe exit point error %s", tostring(e)) end
            if out and not (wasDriver or rear) then out, side = passengerSide(car, out) end
        end
    end
    local from = out and "game" or "offset"
    if not out then
        local p = car:K2_GetActorLocation()
        local r = car:GetActorRightVector()
        local dir = (wasDriver or rear) and -1 or 1
        out = vec(p.X + r.X * 250 * dir, p.Y + r.Y * 250 * dir, p.Z + 80)
    end
    out = boarding.safeGroundPos(car, char, out)
    log("PT|car exit spot %.0f,%.0f,%.0f (%s, %s side)", out.X, out.Y, out.Z, from, side)
    -- Open the exit door smoothly if closed, then shut & guarantee latch after the guest finishes stepping out
    local exitDoorSlot = rear and "SLOT_RearLeftDoor" or wasDriver and "SLOT_FrontLeftDoor" or "SLOT_FrontRightDoor"
    local exitDoor = doorParts(car)[exitDoorSlot]
    if valid(exitDoor) then
        boarding.cancelShut(exitDoor)
        boarding.setDoorPawnCollision(exitDoor, false)
        M.localDoorAction = true
        pcall(function()
            if valid(exitDoor.MainMesh) and not exitDoor.MainMesh:IsSimulatingPhysics(FName("None")) then
                exitDoor:AttemptOpen()
            end
        end)
        M.localDoorAction = false
        swingFor(4)
        boarding.shutDoorAfter(exitDoor, noGlide() and 450 or 2250, exitDoorSlot)
    end
    local seatAt = toLocal(car, char:K2_GetActorLocation())
    char:K2_SetActorLocation(out, false, {}, true)
    -- the actor stands outside at once; its mesh walks there from the seat past the door
    if not noGlide() and valid(char.Mesh) then
        local spot = toLocal(car, out)
        local mid = doorPoint(car, spot, exitDoor, seatAt) or spot
        local r = char.Mesh.RelativeLocation
        glides[char:GetFullName()] = { a = char, car = car, actorLease = common.lease(char), carLease = common.lease(car), t0 = os.clock(), times = GLIDE_OUT, mesh = char.Mesh, rel0 = vec(r.X, r.Y, r.Z),
            pts = { seatAt, vec(mid.X, mid.Y, (seatAt.Z + spot.Z) / 2), spot } }
    end
    -- the guest's own pawn is autonomous: the host's move is not replicated to it, so it places itself
    log("PT|car exit ground here %s", groundAt(char, out))
    net.toGuest(pc, "g.car.out", string.format("%.2f|%.2f|%.2f|%s", out.X, out.Y, out.Z, exitDoorSlot))
    -- Keep chassis/door collision ignored and suppress server movement corrections until the guest finishes its exit glide!
    -- Calling UnPossess/Possess at 150 ms mid-exit sent ClientRestart + server position snaps that jerked the guest's camera back and forth.
    ignoreCarCollision(char, car, true)
    protectCarDoors(car)
    softenCarInteraction(char, car)
    glideFlags(char, true)
    restoreCarCollisionWhenClear(char, car)
    local function walk()
        if os.getenv("PT_MUTATE") == "noexitwalk" then return end
        if valid(char) and not valid(char:GetAttachParentActor()) then
            glideFlags(char, false)
            char:SetActorEnableCollision(true)
            -- the game puts a guest who joins while the host drives in the car with its capsule's own collision off (NoCollision,
            -- profile Custom): with the actor's collision back on it still fell through the ground on the host (zoneexit)
            if char.CapsuleComponent:GetCollisionEnabled() == 0 then char.CapsuleComponent:SetCollisionEnabled(3) end -- QueryAndPhysics
            char.CharacterMovement:SetMovementMode(1, 0)
        end
    end
    local exitWaitMs = noGlide() and 150 or 2150
    common.defer(exitWaitMs, function()
        if os.getenv("PT_MUTATE") ~= "nostaleactions" and not (valid(pc) and same(pc.Pawn, char)) then return end
        if valid(char:GetAttachParentActor()) then return end
        local ok, e = pcall(function() if valid(pc) and valid(char) then pc:UnPossess(); pc:Possess(char); walk() end end)
        if not ok then log("PT|error car repossess %s", tostring(e)) end
        common.defer(400, function()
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
    ov.post(ov.nameOf(pc) .. " left the car")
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
            if char and not on then
                seated[char:GetFullName()] = nil -- left by any path (death, unstick, the game's exit)
                if driverGuest == char:GetFullName() then driverGuest = nil end
            end
            -- the host got in by the driver's door: it takes the wheel, the guest moves over
            if on and driverGuest == char:GetFullName() and M.hs(carManager()) ~= 0 then
                log("PT|car host takes the wheel, guest to the passenger seat")
                seat(char, car, SPOTS.free(char, "P") or "P")
            end
            if on and not seated[char:GetFullName()] then
                log("PT|car guest attached by the game, moved to the passenger seat")
                -- shortcut: a full car (4 players) still doubles up on the passenger seat; eject instead if a 4th player respawns inside
                seat(char, car, SPOTS.free(char, "P") or "P")
            end
        end
    end)
end)

-- guest ------------------------------------------------------------------------------------------------------------------

-- Car motion interpolation fallback (Lua Hermite), host-timed motion ingestion, and 33ms host broadcaster live in car_motion_lua.lua.
local carMotionMod = require("car_motion_lua")({
    common = common, net = net, M = M, log = log,
    vec = vec, theCar = theCar, getDriverGuest = function() return driverGuest end,
})
local wrap, sample_at, motionTime = carMotionMod.wrap, carMotionMod.sample_at, carMotionMod.motionTime

-- The guest's camera is set after the actors tick; a car placed from the UE4SS loop came after it, so the view lagged the car one
-- frame and the interior shook against it at speed (POV in car space p5-p95 ~8 uu, 2026-10-30). The car's own ReceiveTick runs in
-- the actor ticks, before the camera: the step runs there, the loop only stands in when the tick stops (mutation nocartick: loop only).
local TICK = os.getenv("PT_MUTATE") ~= "nocartick"
local LOOK = os.getenv("PT_MUTATE") ~= "nocarlook"
-- Native car FirstPersonCamera, regression sway spring, and physical-car proxy live in car_sway.lua.
carView = require("car_sway")({
    common = common, net = net, M = M, log = log,
    valid = valid, same = same, vec = vec, kml = kml, toLocal = toLocal, localPC = localPC, theCar = theCar,
    SPOTS = SPOTS, LOOK = LOOK,
})
updatePassengerView = carView.updatePassengerView
beginPassengerView = carView.beginPassengerView
endPassengerView = carView.endPassengerView
local sway, swayReset, sw = carView.sway, carView.swayReset, carView.sw

local followed, followLoop, followUnmute = nil, nil, nil
local tickStep, tickAt, tickHooked = nil, 0, false
local function hookTick(car)
    if tickHooked or not TICK then return end
    tickHooked = pcall(RegisterHook, car:GetClass():GetFullName():gsub("^%S+ ", "") .. ":ReceiveTick", function(self)
        if tickStep and self:get():GetFullName() == followed then
            tickAt = os.clock(); updatePassengerView(); tickStep(); stepGlides()
        elseif M.ga.mine or (common.netMode() == "listen" and (hostRiding or next(glides))) then
            if M.passengerView then updatePassengerView() end
            stepGlides()
        end
    end)
    log("PT|car follow on the car's tick: %s", tostring(tickHooked))
end

-- Cosmetics (bobblehead, hanging ornament, ignition key) and antenna live in car_cosmetics.lua.
local cosmetics = require("car_cosmetics")({
    common = common, net = net, valid = valid, same = same,
    vec = vec, kml = kml, wrap = wrap, theCar = theCar, NONE = NONE,
})

local function follow(car)
    if followLoop then CancelDelayedAction(followLoop) end
    if followUnmute then followUnmute() end
    pcall(function() car.Chassis:SetSimulatePhysics(false) end)
    pcall(function() car.VehicleController:SetComponentTickEnabled(false) end)
    local buf, gaps, last, delay, target = {}, {}, nil, 0.1, 0.1
    -- placed on the last sample's end point: nothing to do until the host's car moves again (a parked car cost the guest this
    -- loop's full price every frame, ~0.5 ms; part of 1-4 s a minute in the rendered profile, 2026-10-24)
    local settled = false
    local lookYaw = car:K2_GetActorRotation().Yaw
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
                local pi = carView.getProxyInput()
                if pi then
                    local vc = car.VehicleController
                    vc.ThrottleInput, vc.BrakeInput, vc.SteerInput = pi.th, pi.brake, pi.steer
                    local v = rm.LinearVelocity
                    if math.abs(pi.th) < 0.01 and v.X^2 + v.Y^2 + v.Z^2 < 25 then
                        stoppedAt = stoppedAt or t
                        if t - stoppedAt >= 1 and os.getenv("PT_MUTATE") ~= "nostationaryguard" then
                            car.Chassis:SetPhysicsLinearVelocity(vec(0, 0, 0), false, NONE)
                            car.Chassis:SetPhysicsAngularVelocityInDegrees(vec(0, 0, 0), false, NONE)
                        end
                    else stoppedAt = nil end
                end
            else
                stoppedAt = nil
            end
            local to, rot
            local nativeApplied, appliedYaw = false, nil
            local useNative = not physical and (PTNative_CarMotionApply or PTNative_CarMotionSample) and (net.hostSupports("car-motion-bin") or M.ga.host)
            if useNative then
                local cosmeticPose
                if PTNative_CarMotionApply then
                    if not poseMuted and PTNative_Mute and os.getenv('PT_MUTATE') ~= 'nativecarpose' then
                        poseMuted = PTNative_Mute(carAddress, 'OnRep_ReplicatedMovement')
                    end
                    cosmeticPose = (os.getenv("PT_MUTATE") ~= "nocosmeticcarry") and cosmetics.carryBefore(car) or {}
                    local nx, _, _, _, nyaw, _, nsettled = PTNative_CarMotionApply(carAddress, not M.ga.host)
                    if nx then
                        if nsettled then return end
                        cosmetics.carryAfter(car, cosmeticPose)
                        nativeApplied, appliedYaw = true, nyaw
                    end
                else
                    local nx, ny, nz, np, nyaw, nr, nsettled = PTNative_CarMotionSample()
                    if nx then
                        if not poseMuted and PTNative_Mute and os.getenv('PT_MUTATE') ~= 'nativecarpose' then
                            poseMuted = PTNative_Mute(carAddress, 'OnRep_ReplicatedMovement')
                        end
                        if nsettled then return end
                        to, rot = vec(nx, ny, nz), { Pitch = np, Yaw = nyaw, Roll = nr }
                    end
                end
            end
            if not nativeApplied and not to then
                local motion = (net.hostSupports("car-motion") or M.ga.host) and carMotionMod.getMotion() or nil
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
                        local pc = localPC()
                        local me = pc and pc.Pawn
                        local driving = riding and valid(me) and same(me:GetAttachParentActor(), car) and toLocal(car, me:K2_GetActorLocation()).Y < 0
                        local floor = driving and 0.045 or 0.08
                        target = math.max(floor, math.min(0.25, 1.5 * s[math.ceil(#s * 0.95)] + (driving and 0.01 or 0.02)))
                    else
                        delay = target
                    end
                    last = { t = t, tm = tm, source=motion and motion.source, x = p.X, y = p.Y, z = p.Z, vx = v.X, vy = v.Y, vz = v.Z, pitch = r.Pitch, yaw = r.Yaw, roll = r.Roll }
                    table.insert(buf, last)
                    if #buf > 64 then table.remove(buf, 1) end
                end
                delay = delay + (target - delay) * 0.05
                to, rot = sample_at(buf, t - delay, "tm")
            end
            if nativeApplied or to then
                if not nativeApplied then
                    if physical then
                        to = kml():VInterpTo(car:K2_GetActorLocation(), to, dt, 10)
                        rot = kml():RInterpTo(car:K2_GetActorRotation(), rot, dt, 10)
                    end
                    local cosmeticPose = (not physical and os.getenv("PT_MUTATE") ~= "nocosmeticcarry") and cosmetics.carryBefore(car) or {}
                    -- host following the guest: no teleport, so its hinged doors and the trunk's bodies swing with the car instead
                    -- of being torn off by a jump (a door broke off the host's car, owner 2026-11-12)
                    car:K2_SetActorLocationAndRotation(to, rot, false, {}, not M.ga.host)
                    cosmetics.carryAfter(car, cosmeticPose)
                    appliedYaw = rot.Yaw
                end
                local turn = wrap(appliedYaw - lookYaw)
                lookYaw = appliedYaw
                local pc = localPC()
                if LOOK and not M.passengerView and math.abs(turn) > 0.0001 and pc
                    and valid(pc.Pawn) and same(pc.Pawn:GetAttachParentActor(), car) then
                    -- ControlRotation is world-space; carry the passenger's current look through the car's turn.
                    local view = pc:GetControlRotation()
                    pc:SetControlRotation({ Pitch = view.Pitch, Yaw = view.Yaw + turn, Roll = view.Roll })
                end
            end
            -- past the last sample by more than sample_at's 0.25 s of extrapolation: the pose no longer changes
            if last and t - delay > last.tm + 0.3 then settled = true end
        end)
        if not ok then log("PT|error car follow %s", tostring(err)) end
        pcall(wheels.step, car)
        local okc,errc=pcall(cosmetics.render);if not okc then log("PT|error cosmetic render %s",tostring(errc))end
        if not M.passengerView then
            local oks, errs = pcall(sway, car, os.clock())
            if not oks and not sw.err then sw.err = true; log("PT|error car sway %s", tostring(errs)) end
        end
    end
    tickStep = step
    hookTick(car)
    followLoop = LoopInGameThreadWithDelay(1, function()
        if not valid(car) then followUnmute();followUnmute=nil;CancelDelayedAction(followLoop); followLoop, followed, tickStep = nil, nil, nil; pcall(swayReset); return end
        if os.clock() - tickAt > 0.2 then step() end
    end)
end

-- guestauth: the follower stops where the car is now; physics and the controller go back on with velocity v. keepMute: the guest
-- that now simulates keeps the host's replicated pose muted (it would pull the car back to where it was a ping ago)
function M.unfollow(car, v, keepMute)
    if followLoop then CancelDelayedAction(followLoop) end
    if followUnmute and not keepMute then followUnmute() end
    followLoop, followUnmute, followed, tickStep = nil, nil, nil, nil
    pcall(function() car.Chassis:SetSimulatePhysics(true); car.VehicleController:SetComponentTickEnabled(true); car.VehicleController:Wake() end)
    -- the key/bobble/hanging bodies the follower posed kinematically are constrained to the chassis: a kinematic key pinned the
    -- simulating chassis in place (throttle built 1500 uu/s of velocity, the car moved 5 uu; live 2026-11-12)
    cosmetics.restorePhysics(car)
    -- a thrown car's sample (4800 uu/s in the garage, carsync) is not passed on
    if v and v.X ^ 2 + v.Y ^ 2 + v.Z ^ 2 < 4500 ^ 2 then pcall(function() car.Chassis:SetPhysicsLinearVelocity(v, false, NONE) end) end
end
M.follow = function(car) if followed ~= car:GetFullName() then follow(car) end end

-- the guest's own copy of the car and its part actors
local function dedupe(car)
    for _, c in ipairs(localCopies()) do
        local n, att = 0, {}
        pcall(function() c:GetAttachedActors(att, true) end)
        for _, e in ipairs(att) do
            local a = e:get()
            if valid(a) then a:K2_DestroyActor(); n = n + 1 end
        end
        log("PT|car destroying local copy %s (%d parts)", c:GetFullName(), n)
        c:K2_DestroyActor()
    end
    local cm = carManager()
    if cm and not same(cm.NewCarActor, car) then
        cm.NewCarActor = car
        M.lastPartsSig, M.lastPartsCar, M.lastPartsMap, M.lastPartsAt = nil, nil, nil, nil
        pcall(function() car["Update Car MPC"](car) end)
    end
end

-- X8: once the host attached us, hold the replicated offset; the pawn arrives attached but far off its seat
riding = nil
if os.getenv("PT_MUTATE") ~= "noridefree" then RegisterLoadMapPreHook(function() if riding then CancelDelayedAction(riding.loop); riding = nil end end) end
-- reseat: the host moved us to the other seat of the same car; the replicated offset is the old seat's until it catches up
local function seatErr(char, car, off, reseat)
    local o = char.AttachmentReplication.LocationOffset
    if off and (not same(char.AttachmentReplication.AttachParent, car) or (reseat and dist(vec(o.X, o.Y, o.Z), off) > 1)) then o = off end
    return dist(toLocal(car, char:K2_GetActorLocation()), vec(o.X, o.Y, o.Z))
end
local function muteKick(on)
    if not PTNative_Mute then return end
    local mcm = first("BP_MainCharacterManager_C")
    if valid(mcm) then pcall(PTNative_Mute, mcm:GetAddress(), on and "PlayerKick" or "") end
end
local function stopRide(char)
    if riding then CancelDelayedAction(riding.loop) end
    riding = nil
    muteKick(false)
    if endPassengerView then endPassengerView(char, 0.25) end
    if valid(char) then
        sitPose(char, false)
        boarding.restoreCharAfterExit(char)
        boarding.setSeatedMode(char, false)
        pcall(function() char:SetActorEnableCollision(true) end)
        pcall(function() char.CharacterMovement:SetComponentTickEnabled(true); char.CharacterMovement:SetMovementMode(1, 0) end)
        local lease = common.lease(char)
        common.defer(650, function()
            local c = common.resolve(lease)
            if c and not gliding(c) and not riding then ignoreCarCollision(c, nil, false) end
        end)
    end
end
-- host: the guest left a moving car and stands where the car's door was at the END of the glide, not at the exit-time spot
net.on("g.car.placed", function(pc, data)
    if common.netMode() ~= "listen" then return end
    local char, x, y, z = guestChar(pc), data:match("^([^|]*)|([^|]*)|(.*)$")
    if not (valid(char) and x) or valid(char:GetAttachParentActor()) then return end
    local to = vec(tonumber(x), tonumber(y), tonumber(z))
    if dist(char:K2_GetActorLocation(), to) < 3000 then
        char:K2_SetActorLocation(to, false, {}, true)
        -- a server-side move of a client's pawn freezes its copy (the guest's moves are dropped until it acks): same reset as the exit's
        pcall(function() if valid(pc) and same(pc.Pawn, char) then pc:UnPossess(); pc:Possess(char) end end)
        common.defer(150, function() pcall(function()
            if not (valid(char) and not valid(char:GetAttachParentActor())) then return end
            char:SetActorEnableCollision(true)
            if char.CapsuleComponent:GetCollisionEnabled() == 0 then char.CapsuleComponent:SetCollisionEnabled(3) end
            char.CharacterMovement:SetMovementMode(1, 0)
        end) end)
        log("PT|car guest placed: host copy moved to %s,%s,%s", x, y, z)
    end
end)
net.on("g.car.out", function(_, data)
    if common.netMode() ~= "client" or os.getenv("PT_MUTATE") == "noexitfix" then return end
    local me = localPC() and localPC().Pawn
    local x, y, z, slotHint = data:match("^([^|]+)|([^|]+)|([^|]+)|?(.*)$")
    if not valid(me) or not x then return end
    if slotHint == "" then slotHint = nil end
    local spot, car = vec(tonumber(x), tonumber(y), tonumber(z)), theCar(false)
    local seatAt = car and toLocal(car, me:K2_GetActorLocation())
    local rel = car and toLocal(car, spot)
    local exitDoor, exitDoorSlot = nil, slotHint
    M.guestExiting = true
    local function placed()
        M.guestExiting = false
        if not valid(me) then return end
        glideFlags(me, false)
        local at = spot
        if rel and valid(car) and os.getenv("PT_MUTATE") ~= "noexitrel" then at = toWorld(car, rel) end
        at = boarding.safeGroundPos(car, me, at)
        -- Only notify host if the car moved or ground trace shifted the landing spot >25 uu
        if dist(at, spot) > 25 then net.toHost("g.car.placed", string.format("%.2f|%.2f|%.2f", at.X, at.Y, at.Z)) end
        if endPassengerView then endPassengerView(me, 0) end
        muteKick(false)
        boarding.setSeatedMode(me, false)
        boarding.restoreCharAfterExit(me)
        me:K2_SetActorLocation(at, false, {}, true)
        pcall(function() me.PercentInCar = 0 end)
        pcall(function() me["Set ALS_MovementMode Event"](me, 1) end)
        setHoodBlend(me, 0)
        sitPose(me, false)
        softenCarInteraction(me, car)
        ignoreCarCollision(me, car, true)
        pcall(function()
            me:SetActorEnableCollision(true)
            me.CharacterMovement:StopMovementImmediately()
            me.CharacterMovement:SetComponentTickEnabled(true)
            me.CharacterMovement:SetMovementMode(1, 0)
        end)
        local pc = localPC()
        if pc then
            pcall(function() pc:ResetIgnoreInputFlags() end)
            pcall(function() pc:SetIgnoreLookInput(false); pc:SetIgnoreMoveInput(false) end)
            pcall(function() me:EnableInput(pc) end)
            pcall(function() StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):SetInputMode_GameOnly(pc) end)
        end
        -- Keep OnRep_ReplicatedMovement muted briefly across the host's post-exit Possess so it cannot jerk our camera
        local meLease = common.lease(me)
        common.defer(400, function()
            local c = common.resolve(meLease)
            if c and not gliding(c) and PTNative_Mute then
                pcall(PTNative_Mute, c:GetAddress(), "CommandEnterCar|Exit Car")
            end
        end)
        -- Shut & guarantee latch on the exit door AFTER the player has fully stepped out of the doorway
        if valid(exitDoor) then
            doorHold = math.max(doorHold, now() + 1.2)
            boarding.shutDoorAfter(exitDoor, 240, exitDoorSlot)
        end
        restoreCarCollisionWhenClear(me, car)
        log("PT|car exit ground on the guest %s", groundAt(me, at))
    end
    if car and not noGlide() then
        -- Keep local 60 FPS door hinge physics smooth during the entire exit + shut without fighting the host stream
        doorHold = now() + 4.2
        local l = toLocal(car, spot)
        if not exitDoorSlot then
            if seatAt and seatAt.X < 0 and seatAt.Y < 0 then exitDoorSlot = "SLOT_RearLeftDoor"
            else exitDoorSlot = l.Y >= 0 and "SLOT_FrontRightDoor" or "SLOT_FrontLeftDoor" end
        end
        exitDoor = doorParts(car)[exitDoorSlot]
        if riding then CancelDelayedAction(riding.loop); riding = nil end
        local meLease, carLease = common.lease(me), common.lease(car)
        boarding.openAndWaitDoor(exitDoor, function()
            local mNow, cNow = common.resolve(meLease), common.resolve(carLease)
            if not (mNow and cNow) then placed(); return end
            local pc = localPC()
            local camLoc, camRot
            if pc and valid(pc.PlayerCameraManager) then
                pcall(function()
                    camLoc = pc.PlayerCameraManager:GetCameraLocation()
                    camRot = pc.PlayerCameraManager:GetCameraRotation()
                end)
            end
            pcall(function() mNow:K2_DetachFromActor(1, 1, 1) end)
            sitPose(mNow, false)
            local startLocal = seatAt
            if camLoc and valid(mNow.FP_Camera) then
                pcall(function()
                    local actorLoc = mNow:K2_GetActorLocation()
                    local fpLoc = mNow.FP_Camera:K2_GetComponentLocation()
                    local aligned = vec(camLoc.X + (actorLoc.X - fpLoc.X), camLoc.Y + (actorLoc.Y - fpLoc.Y), camLoc.Z + (actorLoc.Z - fpLoc.Z))
                    mNow:K2_SetActorLocation(aligned, false, {}, true)
                    startLocal = toLocal(cNow, aligned)
                end)
            end
            if endPassengerView then endPassengerView(mNow, 0) end
            if pc and camRot then pcall(function() pc:SetControlRotation({ Pitch = camRot.Pitch, Yaw = camRot.Yaw, Roll = 0 }) end) end
            local mid = doorPoint(cNow, l, exitDoor, seatAt) or l
            boarding.prepCharForBoard(mNow)
            glideFlags(mNow, true)
            if PTNative_Mute then pcall(PTNative_Mute, mNow:GetAddress(), "CommandEnterCar|Exit Car|OnRep_ReplicatedMovement") end
            ignoreCarCollision(mNow, cNow, true)
            protectCarDoors(cNow)
            local okp, profile = pcall(nativePassenger.timeline, mNow, true)
            glides[mNow:GetFullName()] = {
                a = mNow, car = cNow, actorLease = meLease, carLease = carLease,
                t0 = os.clock(), times = GLIDE_OUT,
                yaw0 = camRot and camRot.Yaw or mNow:K2_GetActorRotation().Yaw,
                pitch0 = camRot and (((camRot.Pitch + 180) % 360) - 180) or 0,
                yaw1 = cNow:K2_GetActorRotation().Yaw + (l.Y >= 0 and 90 or -90),
                localCam = true, entering = false, reverse = true, profile = okp and profile or nil, events = {},
                pts = { l, vec(mid.X, mid.Y, mid.Z - 75), startLocal }, after = placed,
            }
        end, { maxWait = 0.34 })
    else
        pcall(function() me:K2_DetachFromActor(1, 1, 1) end)
        stopRide(me)
        placed()
    end
    local pc = localPC()
    local okv, view = pcall(function() return pc:GetViewTarget():GetFName():ToString() end)
    log("PT|car guest placed outside at %s,%s,%s view=%s", x, y, z, okv and view or "?")
end)

local function ride(char, car, off, reseat)
    muteKick(true)
    boarding.setSeatedMode(char, true)
    local cm = char.CharacterMovement
    pcall(function() cm:StopMovementImmediately(); cm:DisableMovement(); cm:SetComponentTickEnabled(false) end)
    pcall(function() char:SetActorEnableCollision(false) end)
    local function place()
        local o = char.AttachmentReplication.LocationOffset
        -- the host's seat message comes before the replicated offset: its offset until the replicated one arrives
        if off and (not same(char.AttachmentReplication.AttachParent, car) or (reseat and dist(vec(o.X, o.Y, o.Z), off) > 1)) then o = off end
        char:K2_SetActorRelativeLocation(vec(o.X, o.Y, o.Z), false, {}, true)
    end
    place()
    sitPose(char, true)
    local fixes = 0
    local loop
    loop = LoopInGameThreadWithDelay(1, function()
        -- the pawn and car of a world that was freed: reading them is an access violation pcall cannot catch (guest rejoin crash)
        if os.getenv("PT_MUTATE") ~= "noridefree" and not (valid(char) and valid(car)) then CancelDelayedAction(loop); riding = nil; return end
        local ok = pcall(function()
            boarding.maintainSeatedMode(char)
            if M.passengerView and not tickHooked and updatePassengerView then updatePassengerView() end
            if not same(char:GetAttachParentActor(), car) then
                log("PT|car left the seat (fixes=%d)", fixes)
                stopRide(char)
                return
            end
            if seatErr(char, car, off, reseat) > 1 then
                fixes = fixes + 1
                if fixes <= 3 then log("PT|car seat guard n=%d", fixes) end
                place()
            end
        end)
        if not ok then CancelDelayedAction(loop); riding = nil end
    end)
    riding = { loop = loop, car = car:GetFullName(), at = now() }
    log("PT|car riding %s offset=%.1f,%.1f,%.1f", car:GetFullName(), char.AttachmentReplication.LocationOffset.X,
        char.AttachmentReplication.LocationOffset.Y, char.AttachmentReplication.LocationOffset.Z)
end
-- the host seated us (g.car.seat, sent with its attach): attach here at once instead of waiting seconds for the replicated attachment
local function seatMe(me, car, off)
    stopGlide(me) -- our own entry glide ends here at the latest
    protectCarDoors(car)
    ignoreCarCollision(me, car, true)
    local r = car:K2_GetActorRotation()
    me:K2_SetActorRotation({ Pitch = 0, Yaw = r.Yaw, Roll = 0 }, true) -- facing forward, as the host seats the body
    me:K2_AttachToActor(car, NONE, 1, 1, 1, false)
    ride(me, car, off)
    setHoodBlend(me, 1)
    if beginPassengerView then beginPassengerView(me, car, 0.25, off) end
end
local seatConfirmedAt = -math.huge -- guest: now() of the host's last g.car.seat
net.on("g.car.seat", function(_, data)
    if common.netMode() ~= "client" then return end
    seatConfirmedAt = now()
    local x, y, z = data:match("^([^,]*),([^,]*),(.*)$")
    local me, car = localPC() and localPC().Pawn, theCar(false)
    if not (x and valid(me) and car) then return end
    local off = vec(tonumber(x), tonumber(y), tonumber(z))
    if same(me:GetAttachParentActor(), car) then -- seated by our own prediction: moved only if the host chose the other seat
        if riding and dist(toLocal(car, me:K2_GetActorLocation()), off) > 20 then
            CancelDelayedAction(riding.loop); riding = nil
            ride(me, car, off, true)
            log("PT|car moved to the other seat by the host at %.1f,%.1f,%.1f", off.X, off.Y, off.Z)
        end
        return
    end
    seatMe(me, car, off)
    log("PT|car seated by the host message at %.1f,%.1f,%.1f", off.X, off.Y, off.Z)
end)

-- Prediction: the guest walks in and sits down at once, as the host does the same; the host's g.car.seat confirms it. Waiting for the
-- host's walk-in to end first made every entry take 2.1-2.3 s on the guest's screen (friend session 2026-11-01). No confirmation
-- 4 s after we sat (the host refused: car gone, guest elsewhere on the host): stand up by the door again.
local function takenSeats(car, me) -- guest: the seats other bodies sit on, { D = true, P = true, R = true }
    local t = {}
    for _, c in ipairs(FindAllOf("BaseCharacter") or {}) do
        if valid(c) and not same(c, me) and same(c:GetAttachParentActor(), car) then
            local l = toLocal(car, c:K2_GetActorLocation())
            t[l.X > 0 and (l.Y < 0 and "D" or "P") or (l.Y < 0 and "R" or "ARC")] = true
        end
    end
    return t
end
net.on("g.car.full", function() ov.post("The car is full", "warn", "car.full") end)
local function predictEnter(me, car, driverDoor)
    if noGlide() or os.getenv("PT_MUTATE") == "nopredict" or not (valid(me) and car) or riding or gliding(me) or valid(me:GetAttachParentActor()) then return end
    local t0 = now()
    local meLease, carLease = common.lease(me), common.lease(car)
    -- the seat the host will give (g.car.enter): the wheel by the driver's door unless the host drives, the wheel too when the host rides
    local taken = takenSeats(car, me)
    local drive = os.getenv("PT_MUTATE") ~= "noguestdrive"
        and not taken.D and (driverDoor or taken.P)
    local spot = drive and SPOTS.D or not taken.P and SPOTS.P or not taken.R and SPOTS.R or nil
    if not spot then return end -- full: the host answers g.car.full
    -- Keep local 60 FPS door hinge physics smooth during entry; wait for the door to swing open like vanilla
    -- BP_CarPart_Door_Base:StartEntry before gliding in, and shut cleanly once seated.
    doorHold = now() + 3.2
    local enterDoorSlot = (spot == SPOTS.D) and "SLOT_FrontLeftDoor" or (spot == SPOTS.R) and "SLOT_RearLeftDoor" or "SLOT_FrontRightDoor"
    local enterDoor = doorParts(car)[enterDoorSlot]
    boarding.setSeatedMode(me, true)
    boarding.openAndWaitDoor(enterDoor, function()
        local mNow, cNow = common.resolve(meLease), common.resolve(carLease)
        if not (mNow and cNow) or riding or gliding(mNow) or valid(mNow:GetAttachParentActor()) then
            if mNow and not riding and not valid(mNow:GetAttachParentActor()) then boarding.setSeatedMode(mNow, false) end
            return
        end
        glideIn(mNow, cNow, spot, function()
            local mEnd, cEnd = common.resolve(meLease), common.resolve(carLease)
            if not (mEnd and cEnd) then return end
            doorHold = math.max(doorHold, now() + 1.2)
            boarding.shutDoorAfter(enterDoor, 240, enterDoorSlot)
            if os.getenv("PT_MUTATE") ~= "nopredictseat" and seatConfirmedAt < t0 and not valid(mEnd:GetAttachParentActor()) then
                seatMe(mEnd, cEnd, spot)
                log("PT|car seated by prediction")
            end
            common.defer(4000, function() pcall(function()
                if seatConfirmedAt >= t0 or not (common.resolve(meLease) and common.resolve(carLease))
                    or not same(localPC() and localPC().Pawn, mEnd) or same(mEnd.AttachmentReplication.AttachParent, cEnd) then return end
                if same(mEnd:GetAttachParentActor(), cEnd) then pcall(function() mEnd:K2_DetachFromActor(1, 1, 1) end) end
                stopRide(mEnd)
                boarding.restoreCharAfterExit(mEnd)
                local d = doorPoint(cEnd, SPOTS.P, enterDoor, spot)
                if d then mEnd:K2_SetActorLocation(toWorld(cEnd, vec(d.X, d.Y, d.Z + 20)), false, {}, true) end
                mEnd:SetActorEnableCollision(true); mEnd.CharacterMovement:SetMovementMode(1, 0)
                log("PT|car seat not confirmed by the host: standing up again")
            end) end)
        end, enterDoor, enterDoorSlot)
    end, { alreadyOpening = true, maxWait = driverDoor and 0.12 or 0.34 })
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
        if not M.slotHeld(name) and item and cm then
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

-- guest trunk: the grid is the Tier 2/3 upgrade logic's container (OnInstall -> SetNewInventoryTrunk). A fresh map leaves the guest's
-- Inventory_Trunk nil (the part sits in its slot, nothing installs it again: no cells until a rejoin, playtest 2026-11-15), and a swap
-- rebuilds the container under a fill in flight (half the items lost): both rebuild it with the game's call and refill from the host's last state.
do
    local at, tries = -math.huge, 0 -- at most 5 rebuilds per map (a trunk that stays nil for a reason is not rebuilt every 3 s forever)
    RegisterLoadMapPreHook(function() tries = 0 end)
    function M.trunkFix(cm, parts)
        local tier = parts["Internal.InventoryStorageTierThree"] and 3 or parts["Internal.InventoryStorageTierTwo"] and 2
        if not tier or tries >= 5 or os.clock() - at < 3 or os.getenv("PT_MUTATE") == "notrunkfix" then return end
        local im = FindFirstOf("BP_InventoryManager_C")
        local t = im and im.Inventory_Trunk
        if t and t:IsValid() then return end
        at, tries = os.clock(), tries + 1
        local ok, err = pcall(function() cm:UpgradeCarStorageTrunk(tier) end)
        log("PT|car trunk missing: storage tier %d %s", tier, ok and "applied" or tostring(err))
        require("loot").reapply("I:Inventory_Trunk")
    end
end

-- guest: slots whose state the host's message must not overwrite yet: a swap (holdSlot, guestswap.lua) or a repair (healHold, guestact.lua)
M.healHold = {}
function M.slotHeld(name) return (M.holdSlot and M.holdSlot(name)) or (M.healHold[name] ~= nil and M.healHold[name] > os.clock()) end

-- apply the host's state to our own car inventory (the manifestations on the replicated car follow it)
local function applyState(data)
    local cm, cont = carManager(), equipped()
    if not cm or not cont then return end
    local car = theCar(false)
    local head, parts, count, n, swing, hostKey, boxes = nil, {}, 0, nil, {}, nil, nil
    local pbLines = {}
    for line in data:gmatch("[^\n]+") do
        local tag = line:sub(1, 2)
        if tag == "P\t" then
            count = count + 1
            pbLines[#pbLines + 1] = line
        elseif tag == "B\t" then
            pbLines[#pbLines + 1] = line
        else
            local f = {}
            for x in (line .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = x end
            if f[1] == "H" then head = f
            elseif f[1] == "C" then hostKey = f[2]
            elseif f[1] == "R" then swing[f[2]] = { vec(tonumber(f[3]), tonumber(f[4]), tonumber(f[5])), { Pitch = tonumber(f[6]), Yaw = tonumber(f[7]), Roll = tonumber(f[8]) } }
            elseif f[1] == "E" then n = tonumber(f[2]) end
        end
    end
    -- a truncated message must never look like "the host has no parts"
    if not head or n ~= count then log("PT|error car state message incomplete"); return end
    wheels.setHostKey(hostKey)
    local carAddr = car and car:GetAddress() or 0
    local partsSig = table.concat(pbLines, "\n")
    local partsSkip = carAddr ~= 0 and partsSig == M.lastPartsSig and carAddr == M.lastPartsCar
        and not next(healthTargets) and (os.clock() - (M.lastPartsAt or 0) < 10)
    if not partsSkip then
        for i = 1, #pbLines do
            local f = {}
            for x in (pbLines[i] .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = x end
            if f[1] == "P" then
                parts[f[2]] = { arch = f[3], h = tonumber(f[4]), f = tonumber(f[5]), b = tonumber(f[6]) }
            elseif f[1] == "B" then
                boxes = {}
                for slot, c in (f[2] or ""):gmatch("([^,=]+)=(%d+)") do boxes[slot] = tonumber(c) end
            end
        end
        local changed, anyHeld = 0, false
        cont.Slots:ForEach(function(_, e)
            local slot = e:get()
            local name = slotName(slot)
            local want, it = parts[name], itemOf(slot)
            if M.slotHeld(name) then anyHeld = true; return end -- the guest just swapped or repaired this part itself (guestswap.lua, guestact.lua)
            if not want then
                healthTargets[name] = nil
                if it then slot:RemoveAllItems({}); changed = changed + 1; log("PT|car part removed %s", name); if ov.settled() then ov.post("%d car part{s} changed by the host", "info", "carpart") end end
                return
            end
            local curMan = car and manifestation(cm, name) or nil
            if not it or archPath(it) ~= want.arch or (car and not (curMan and same(curMan:GetAttachParentActor(), car))) then
                local arch = archObject(want.arch)
                if not arch then log("PT|error car archetype not found %s", want.arch); return end
                if it then slot:RemoveAllItems({}) end
                slot:SetItem(arch:CreateInstance(UEHelpers.GetWorldContextObject(), 0), {})
                changed = changed + 1
                log("PT|car part installed %s %s", name, want.arch)
                -- the part swap alone leaves the old trunk grid; the game's upgrade call rebuilds it
                local tier = tonumber(want.arch:match("IA_Trunk_Storage_Tier(%d)"))
                if tier then
                    local ok, err = pcall(function() cm:UpgradeCarStorageTrunk(tier) end)
                    log("PT|car trunk storage tier %d %s", tier, ok and "applied" or tostring(err))
                    if os.getenv("PT_MUTATE") ~= "notrunkfix" then require("loot").reapply("I:Inventory_Trunk") end
                end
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
        M.lastPartsMap = parts
        M.trunkFix(cm, parts)
        if changed > 0 then
            pcall(function() cm:UpdateAggregateFuel() end)
            pcall(function() cm:UpdateAggregateBattery() end)
            pcall(function() cm:UpdateAggregateHealth() end)
        end
        -- the host's slot boxes (B line; an older host sends none: leave the guest's game alone)
        if boxes and car and os.getenv("PT_MUTATE") ~= "noslotbox" then
            for slot, a in pairs(interactives(car)) do
                pcall(function()
                    local want, c = boxes[slot] or 0, a.Box:GetCollisionEnabled()
                    if c ~= want then a.Box:SetCollisionEnabled(want); log("PT|car slot box %s %d -> %d", slot, c, want) end
                end)
            end
        end
        if carAddr ~= 0 and not anyHeld and not next(healthTargets) then
            M.lastPartsSig, M.lastPartsCar, M.lastPartsAt = partsSig, carAddr, os.clock()
        else
            M.lastPartsSig, M.lastPartsCar, M.lastPartsAt = nil, nil, nil
        end
    elseif M.lastPartsMap then
        M.trunkFix(cm, M.lastPartsMap)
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
    -- Snapshot open door poses BEFORE cm:SetDoorState(d, false) runs, because SetDoorState snaps closed doors immediately!
    local snapBeforeShut = {}
    if car then
        for slot, part in pairs(doorParts(car)) do
            pcall(function()
                local m = part.MainMesh
                if not valid(m) then return end
                local key = part:GetAddress()
                local sim = m:IsSimulatingPhysics(FName("None"))
                if not doorRest[key] and not swing[slot] and not sim then
                    local l, r = m.RelativeLocation, m.RelativeRotation
                    doorRest[key] = { parent = m.AttachParent, loc = vec(l.X, l.Y, l.Z), rot = { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll } }
                end
                local rest = doorRest[key]
                if not rest and valid(part.DefaultSceneRoot) then
                    -- Exact vanilla closed rest pose from BP_CarPart_Door_Base:8067 (SnapToTarget on DefaultSceneRoot)
                    rest = { parent = part.DefaultSceneRoot, loc = vec(0, 0, 0), rot = { Pitch = 0, Yaw = 0, Roll = 0 } }
                    doorRest[key] = rest
                end
                if not swing[slot] and rest and not M.dw.ret[key] then
                    local l, r = m.RelativeLocation, m.RelativeRotation
                    local dyaw = math.abs(((r.Yaw - rest.rot.Yaw + 180) % 360) - 180)
                    local dpitch = math.abs(((r.Pitch - rest.rot.Pitch + 180) % 360) - 180)
                    local droll = math.abs(((r.Roll - rest.rot.Roll + 180) % 360) - 180)
                    if doorSwung[key] or sim or dyaw > 3 or dpitch > 3 or droll > 3 then
                        if sim then m:SetSimulatePhysics(false) end
                        if valid(rest.parent) then m:K2_AttachToComponent(rest.parent, FName("None"), 1, 1, 1, false) end
                        local rl, rr = m.RelativeLocation, m.RelativeRotation
                        snapBeforeShut[key] = {
                            part = part, slot = slot, m = m, rest = rest,
                            fl = vec(rl.X, rl.Y, rl.Z),
                            fr = { Pitch = rr.Pitch, Yaw = rr.Yaw, Roll = rr.Roll },
                        }
                    end
                end
            end)
        end
    end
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
            local want = swing[slot]
            if want then
                if M.dw.markOpen then M.dw.markOpen(slot) end
                if M.dw.ret[key] then M.dw.ret[key] = nil end
                if net.hostSupports("door-motion") then return end
                if m:IsSimulatingPhysics(FName("None")) then m:SetSimulatePhysics(false) end
                m:K2_SetWorldLocationAndRotation(kml():TransformLocation(ct, want[1]), kml():TransformRotation(ct, want[2]), false, {}, true)
                doorSwung[key] = true
            elseif snapBeforeShut[key] then
                local s = snapBeforeShut[key]
                local rest = s.rest
                if M.dw.clearTarget then M.dw.clearTarget(slot) end
                if m:IsSimulatingPhysics(FName("None")) then m:SetSimulatePhysics(false) end
                if os.getenv("PT_MUTATE") == "nodoorvisual" then
                    if valid(rest.parent) then m:K2_AttachToComponent(rest.parent, FName("None"), 0, 0, 0, false) end
                    m:K2_SetRelativeLocationAndRotation(rest.loc, rest.rot, false, {}, true)
                else
                    -- Smoothly swing shut from the captured open pose instead of teleporting closed
                    if valid(rest.parent) then m:K2_AttachToComponent(rest.parent, FName("None"), 1, 1, 1, false) end
                    m:K2_SetRelativeLocationAndRotation(s.fl, s.fr, false, {}, true)
                    M.dw.ret[key] = { m = m, rest = rest, fl = s.fl, fr = s.fr, t0 = os.clock() }
                    M.dw.sound(part, slot, false)
                end
                doorSwung[key] = nil
            else
                -- Host confirms this door is shut: always clear any lingering binary/text door target so car_doors.lua never re-opens it
                if M.dw.clearTarget then M.dw.clearTarget(slot) end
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
    if shut then
        boarding.shutDoorAfter(part, 0, slot)
    else
        boarding.cancelShut(part)
        M.localDoorAction = true
        pcall(function() part:AttemptOpen() end)
        M.localDoorAction = false
    end
    -- either front door: the guest also gets in by the driver's door now (guest driving), which stayed open (owner 2026-11-09)
    entryDoor = not shut and (slot == "SLOT_FrontRightDoor" or slot == "SLOT_FrontLeftDoor") and { part = part, at = now() } or nil
    log("PT|car door intent %s %s applied", slot, shut and "shut" or "open")
end)

net.on("g.car.s", function(_, data)
    if common.netMode() ~= "client" then return end
    local ok, err = pcall(applyState, data)
    if not ok then log("PT|error car apply %s", tostring(err)) end
end)

-- C1: the game's door interaction ends in the door's EnterCar, then a broadcast of CommandEnterCar to every character of
-- this process, ours included (muted below). The intent goes to the host.
local function sendEnter(seat)
    local char = localPC() and localPC().Pawn
    log("PT|car enter intent %s sent=%s", seat or "P", tostring(net.toHost("g.car.enter", seat)))
    return char
end
local function sendExit(force)
    M.exitAt = now()
    log("PT|car exit intent sent=%s", tostring(net.toHost("g.car.exit", force)))
end

local hooked, ctlWanted, aimed = false, false, nil
M.hookedBP = {} -- hook name -> registered: a Blueprint class not loaded yet (the hood's, in the garage after a map change) is retried
local function hookAll()
    if hooked then return end
    local ok, err = true, nil
    if not M.hookedBP.enter then ok, err = pcall(RegisterHook, "/Game/Gameplay/Inventory/Items/Car/Doors/BP_CarPart_Door_Base.BP_CarPart_Door_Base_C:EnterCar", function(self)
        local okc, e = pcall(function()
            if common.netMode() == "client" then
            local pc = localPC()
            if pc and valid(pc.Pawn) then softenCarInteraction(pc.Pawn) end
            local c = theCar(false)
            if c then protectCarDoors(c) end
        end
        if common.netMode() ~= "client" then return end
            -- Seated guest pressing E on an already-open driver door fires EnterCar instead of AttemptOpen:
            -- trigger clean exit instead of trapping the guest inside!
            if riding and os.getenv("PT_MUTATE") ~= "noexitpress" then
                if now() - (riding.at or 0) > 0.9 and now() - (M.exitAt or -9) >= 1.5 and not gliding(localPC() and localPC().Pawn) then
                    doorHold = now() + 4.2
                    sendExit()
                else
                    log("PT|car enter not sent: this press leaves")
                end
            elseif now() - (M.exitAt or -9) < 2.2 and os.getenv("PT_MUTATE") ~= "noexitpress" then
                log("PT|car enter not sent: exit cooldown")
            else
                local me = sendEnter("D")
                pcall(predictEnter, me, theCar(false), true)
            end
            -- the door flow set this and waits for the (muted) enter to end it
            local door = self:get() -- a hook parameter must not outlive the callback
            common.defer(500, function() pcall(function() if valid(door) then door.PlayerStartedEnteringCar = false end end) end)
        end)
        if not okc then log("PT|error car door hook %s", tostring(e)) end
    end) M.hookedBP.enter = ok end
    if not ok then log("PT|error car hook EnterCar %s", tostring(err)); return end
    local allHooked = true
    -- shutting too: a door the host opened is posed on the guest with its physics off, so a local shut did nothing (2026-10-23)
    for fn, suffix in pairs({ AttemptOpen = "", AttemptShut = "|shut" }) do
        for _, path in ipairs({DOORBP, HOODBP}) do
        local okd, errd = M.hookedBP[path .. fn], nil
        if not okd then okd, errd = pcall(RegisterHook, path .. fn, function(self)
            pcall(function()
                if common.netMode() == "client" then
            local pc = localPC()
            if pc and valid(pc.Pawn) then softenCarInteraction(pc.Pawn) end
            local c = theCar(false)
            if c then protectCarDoors(c) end
        end
        if common.netMode() ~= "client" then return end
                local part, car = self:get(), theCar(false)
                if not (valid(part) and car and same(part:GetAttachParentActor(), car)) then return end
                local slot = part.RootComponent.AttachParent:GetFName():ToString()
                if path == HOODBP and slot ~= "SLOT_Hood" then return end
                if slot == "SLOT_Hood" and riding then return end
                -- Record shut rest pose before the door swings open locally so closing never teleports
                local m = part.MainMesh
                local key = part:GetAddress()
                if valid(m) and not doorRest[key] and not m:IsSimulatingPhysics(FName("None")) then
                    local l, r = m.RelativeLocation, m.RelativeRotation
                    doorRest[key] = { parent = m.AttachParent, loc = vec(l.X, l.Y, l.Z), rot = { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll } }
                end
                if suffix == "" and M.dw.markOpen then M.dw.markOpen(slot) end
                if suffix == "" then boarding.cancelShut(part) end
                if M.localDoorAction then return end
                local me = localPC() and localPC().Pawn
                local meLoc = valid(me) and toLocal(car, me:K2_GetActorLocation()) or nil
                local atWheel = slot == "SLOT_FrontLeftDoor" and meLoc ~= nil and meLoc.Y < 0
                local atRear = slot == "SLOT_RearLeftDoor" and meLoc ~= nil and meLoc.X < 0 and meLoc.Y < 0
                -- Seated guest pressing E on their door exits whether the door was shut (AttemptOpen) OR already open (AttemptShut)!
                if riding and (slot == "SLOT_FrontRightDoor" or atWheel or atRear) and os.getenv("PT_MUTATE") ~= "nopassdoorexit" then
                    if now() - (riding.at or 0) > 0.9 and now() - (M.exitAt or -9) >= 1.5 and not gliding(me) then
                        doorHold = now() + 4.2 -- keep local 60 FPS door physics smooth through exit
                        sendExit()
                    end
                    return
                end
                -- Exact vanilla BP_CarPart_Door_Base behavior on the passenger door too:
                -- pressing E when shut opens & enters; pressing E when already wide open (> FrontDoorAngleOfEnter) enters directly!
                local wideOpenEnter = (suffix == "|shut") and (boarding.doorOpenAngle(part) >= boarding.entryThreshold(part))
                if (suffix == "" or wideOpenEnter) and slot == "SLOT_FrontRightDoor" and not riding and valid(me) and not gliding(me)
                    and not valid(me:GetAttachParentActor()) and os.getenv("PT_MUTATE") ~= "nopassdoor" then
                    doorHold = now() + 3.2 -- keep local 60 FPS door physics smooth through entry
                    -- Do NOT send "|shut" to the host when entering through a wide-open door!
                    net.toHost("g.car.door", slot)
                    sendEnter("P")
                    predictEnter(me, car, false)
                    return
                end
                -- Normal manual door open/close on foot
                if suffix == "" or (valid(m) and m:IsSimulatingPhysics(FName("None"))) then doorHold = now() + 1.5 end
                log("PT|car door intent %s%s sent=%s", slot, suffix, tostring(net.toHost("g.car.door", slot .. suffix)))
                if suffix == "|shut" then boarding.verifyLatchAfter(part, 600, slot) end
            end)
        end) end
        M.hookedBP[path .. fn] = okd
        if not okd then allHooked = false; if not M.hookedBP.warned then M.hookedBP.warned = true; log("PT|probe car hook %s not registered yet: %s", fn, tostring(errd)) end end
        end
    end
    hooked = allHooked
    if not allHooked then return end
    -- leaving: the passenger door (owner 2026-11-04: X went, it is also the radio's next track). E only raises a flag (an
    -- ExecuteInGameThread per press crashed UE4SS when spammed, ping.lua)
    common.onKey("E", function() ctlWanted = true end)
end

-- Guest driving (keyboard + analog gamepad), seated hotkeys, junction lift, and steering wheel mirror live in car_drive.lua.
M.isRiding = function() return riding ~= nil end
require("car_drive")({
    common = common, net = net, M = M, log = log, valid = valid, same = same, first = first,
    localPC = localPC, theCar = theCar, carManager = carManager, toLocal = toLocal, guestChar = guestChar, probe = probe,
    isRiding = function() return riding ~= nil end,
    isHostRiding = function() return hostRiding end,
    setCtlWanted = function() ctlWanted = true end,
    getDriverGuest = function() return driverGuest end,
})

-- Host as passenger (door entry/exit, reverse-entry exit glide, camera alignment) lives in car_hostpass.lua.
require("car_hostpass")({
    common = common, net = net, M = M, ov = ov, log = log,
    valid = valid, same = same, vec = vec, dist = dist, kml = kml, first = first,
    localPC = localPC, theCar = theCar, carManager = carManager, toLocal = toLocal, toWorld = toWorld,
    doorParts = doorParts, DOOR = DOOR, NONE = NONE, SPOTS = SPOTS, GLIDE_OUT = GLIDE_OUT,
    guestChar = guestChar, seated = seated, glides = glides, gliding = gliding, noGlide = noGlide,
    glideFlags = glideFlags, glideIn = glideIn, doorPoint = doorPoint, passengerSide = passengerSide, boarding = boarding,
    nativePassenger = nativePassenger, sitPose = sitPose, setHoodBlend = setHoodBlend, muteKick = muteKick,
    swingFor = swingFor, ignoreCarCollision = ignoreCarCollision, restoreCarCollisionWhenClear = restoreCarCollisionWhenClear,
    protectCarDoors = protectCarDoors, hookTick = hookTick, seat = seat,
    getHostRiding = function() return hostRiding end,
    setHostRiding = function(v) hostRiding = v end,
    setCtlWanted = function() ctlWanted = true end,
    isAimed = function() return aimed ~= nil end,
    getDriverGuest = function() return driverGuest end,
    isTickHooked = function() return tickHooked end,
    beginPassengerView = beginPassengerView, endPassengerView = endPassengerView, updatePassengerView = updatePassengerView,
})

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
common.onKey("End", function()
    if common.netMode() == "client" and riding and now() - (M.exitAt or -9) >= 1.0 then sendExit("force") end
end)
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
    if riding and common.netMode() == "client" then sendExit("force") end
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
    local c0 = #localCopies()
    if c0 > 0 then dedupe(car) end
    if followed ~= car:GetFullName() and not M.ga.mine then follow(car) end
    moveArc(car)
    local pc = localPC()
    local me = pc and pc.Pawn
    if valid(me) then
        softenCarInteraction(me, car)
        protectCarDoors(car)
        if boarding then boarding.syncPassengerDoorHighlight(car, riding ~= nil) end
        -- our own enter and exit must not run locally; they are the host's job (a local exit crashed AC_CarAudio's tick, 2026-10-23)
        if PTNative_Mute then PTNative_Mute(me:GetAddress(), "CommandEnterCar|Exit Car") end
        if same(me:GetAttachParentActor(), car) then
            if not M.guestExiting and (not riding or riding.car ~= car:GetFullName()) then ride(me, car) end
        elseif riding then
            stopRide(me)
        end
    end
    if helloFor ~= car:GetFullName() then
        helloFor = car:GetFullName()
        net.toHost("g.car.hello")
    end
end

local controlCar, controlData, controlRetryAt = nil, {}, 0
local function restoreControls()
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
    local seatedLocal = (common.netMode() == "client" and riding) or (common.netMode() == "listen" and hostRiding)
    if not seatedLocal then return end
    local h = highlight:get()
    if not valid(h) then return end
    local owner = h:GetOwner()
    if not valid(owner) then return end
    local cls=owner:GetClass():GetFName():ToString()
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
local function applyHostPassengerCtl(what, car)
    local cm = carManager()
    if not (car and cm) then return end
    if what == "ign" then
        local to = cm.CarIgnitionState == 2 and 0 or 2
        local ok, err = pcall(function() car:ManualSetIgnition_NoAnim(to) end)
        if not ok or cm.CarIgnitionState ~= to then
            pcall(function() cm:SetCarIgnitionState(to) end)
            if to == 2 then pcall(function() car:IgnitionStarted() end) end
        end
        log("PT|car host passenger ctl ign -> %d (now %d, ok=%s %s)", to, cm.CarIgnitionState, tostring(ok), tostring(err or ""))
    elseif what == "gear" then
        local to = cm.MyCarGearBox == 1 and 0 or 1 -- 0 = Drive, 1 = Park
        local ok, err = pcall(function() car:ManualActivate_Gearbox(to, true) end)
        if not ok or cm.MyCarGearBox ~= to then
            pcall(function() car:ToggleGearBoxState(to, true) end)
        end
        pcall(function() car.VehicleController:SetParkingBrakeActive(to == 1) end)
        log("PT|car host passenger ctl gear -> %d (now %d, ok=%s %s)", to, cm.MyCarGearBox, tostring(ok), tostring(err or ""))
    elseif what == "radio" then
        local r = carRadio(car)
        if r then pcall(function() r.BP_RadioComponent:TogglePlayback() end) end
        log("PT|car host passenger ctl radio toggled")
    end
end
LoopInGameThreadWithDelay(16, function()
    local isClientSeated = common.netMode() == "client" and riding
    local isHostSeated = common.netMode() == "listen" and hostRiding
    if not (isClientSeated or isHostSeated) then
        aimed, ctlWanted = nil, false
        if controlCar then restoreControls() end
        return
    end
    local car, pc, hm = theCar(isHostSeated), localPC(), first("BP_HighlightManager_C")
    if not (car and pc and hm) then return end
    if not same(controlCar, car) or (not valid(controlHighlights.gear) and os.clock() >= controlRetryAt) then
        restoreControls()
        controlCar = car
        controlRetryAt = os.clock() + 1
        controlHighlights.ign = car.Highlight_Key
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
                -- the radio too: left inside, the passenger got no outline and no radio panel (live 2026-11-04)
                if valid(h.ExtraData) and os.getenv("PT_MUTATE") ~= "nopasshighlight" then
                    saved.inside = h.ExtraData.IsInside
                    h.ExtraData.IsInside = false -- the passenger remains a character, outside the native driver state
                end
                controlData[h] = saved
                -- Mute native InteractPressed on client (all controls go via g.car.ctl) AND on host passenger for ign/gear
                -- (prevents native E tap from turning ign 2->0 right before applyHostPassengerCtl flips 0->2 back on!).
                -- Radio and bobblehead stay unmuted on host so native E tap/hold works directly.
                if PTNative_Mute and (isClientSeated or what == "ign" or what == "gear") then
                    PTNative_Mute(h:GetAddress(), "InteractPressed|InteractReleased")
                end
            end
        end
        -- Also allow interacting with dashboard bobbleheads from the passenger seat (both host and client)
        for _, b in ipairs(FindAllOf("BP_CarPart_Cosmetic_Bobble_Base_C") or {}) do
            pcall(function()
                if valid(b) and same(b:GetAttachParentActor(), car) then
                    local bh = b.Highlight or b.HighlightComponent
                    if valid(bh) and valid(bh.ExtraData) and not controlData[bh] then
                        controlData[bh] = { inside = bh.ExtraData.IsInside }
                        bh.ExtraData.IsInside = false
                    end
                end
            end)
        end
    end
    aimed = hm.Enabled and aimAt(pc) or nil
    highlightControl(hm) -- dashboard controls win over the ARC's broad selection volume
    if ctlWanted then
        if aimed then
            if isClientSeated then
                log("PT|car ctl %s sent=%s", aimed, tostring(net.toHost("g.car.ctl", aimed)))
            elseif isHostSeated then
                -- ign and gear are muted on host passenger so applyHostPassengerCtl toggles them cleanly once (0<->2, 0<->1);
                -- radio and bobbleheads are unmuted and handled natively by the game's own E press/hold!
                if aimed == "ign" or aimed == "gear" then applyHostPassengerCtl(aimed, car) end
            end
        elseif isClientSeated and hm.Enabled and not pc.bShowMouseCursor and os.getenv("PT_MUTATE") ~= "nopassdoorexit" then
            -- Universal seated guest E exit fallback (matches host-passenger & vanilla driver):
            -- when pressing E while NOT in a cursor/ARC menu and NOT highlighting any dashboard/ARC/radio/storage interactable
            -- (or while highlighting a door/empty door), exit cleanly!
            local me = pc.Pawn
            if valid(me) and not gliding(me) and now() - (riding.at or 0) > 0.9 and now() - (M.exitAt or -9) >= 1.5 then
                local ch = hm.CurrentHighlight
                local owner = valid(ch) and ch:GetOwner() or nil
                local ownerCls = valid(owner) and owner:GetClass():GetFName():ToString() or ""
                local isDoorHighlight = ownerCls == DOOR or ownerCls:find("Door", 1, true) ~= nil
                if not valid(ch) or isDoorHighlight then
                    doorHold = now() + 4.2
                    sendExit()
                end
            end
        end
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
-- Car doors, hood and trunk physics swing replication live in car_doors.lua.
require("car_doors")({
    common = common, net = net, M = M, log = log, valid = valid, vec = vec, kml = kml, now = now,
    theCar = theCar, doorsOf = doorsOf, doorSwung = doorSwung,
    hostKey = wheels.hostKey,
    getDoorHold = function() return doorHold end,
    getSwingUntil = function() return swingUntil end,
    swingFor = swingFor, hostTick = hostTick,
})

M.exit = sendExit
M.unstick = function() unstickWanted = true end -- guestui.lua: second key and console command
-- for guestact.lua (the guest's car work and ARC)
M.theCar, M.carManager, M.equipped, M.itemOf, M.slotName = theCar, carManager, equipped, itemOf, slotName
M.manifestation, M.propComps, M.readPart = manifestation, propComps, readPart
return M
