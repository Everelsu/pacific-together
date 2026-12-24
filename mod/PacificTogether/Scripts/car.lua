-- PT_Coop_P runs the local seat, door timelines, view and dashboard. The host
-- arbitrates seats, mirrors remote bodies and owns the shared vehicle state.
local UEHelpers = require("UEHelpers")
local common = require("common")
local safety = require("safety")
local net = require("net")
local log = common.log
local ov = require("overlay")

local M = {}
-- PlayerCarState as the HOST's own state: 0 while we hold it at 1 for a guest driver (M.lift, see the junction lift below)
M.lift = false
local hostRiding = false
function M.hs(cm) return (M.lift or hostRiding) and 0 or cm.PlayerCarState end
-- guestauth.lua's state (this chunk is at Lua's 200-locals limit): mine = the guest simulates the car it drives; host = the
-- host's car follows that guest's stream
M.ga = { mine = false, host = false }
function M.physicalProxyActive() return false end
if os.getenv("PT_MUTATE") == "nocarsync" then
    log("PT|car disabled (mutation nocarsync)")
    return M
end

local NONE = FName("None")
local PREFIX = "/Game/Gameplay/Inventory/Items/"
local COMP = "/Game/Gameplay/Inventory/GenericItemProperties/Components/"
local SPOTS = { D = { X = 46.2, Y = -45.8, Z = -12.3 }, P = { X = 46.2, Y = 45.8, Z = -12.3 }, R = { X = -45, Y = -43, Z = -12.3 } }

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

-- Passenger seat, ARC, and map screen are baked natively in PT_Coop_P.pak.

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
    local tl = M.getTopLight(cm)
    local lines = { string.format("H\t%d\t%d\t%d\t%d\t%d\t%d", ign, cm.MyCarGearBox, cm.CarLightsOn and 1 or 0, hb and 1 or 0, doors, tl and 1 or 0) }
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
    local CARBP = "/Game/Characters/PlayerCar/BP_PlayerCarNew.BP_PlayerCarNew_C:"
    all = probe(CARBP .. "ManualActivate_Gearbox", function(self, st, noAnim)
        if M.animApplying or #net.guests() == 0 then return end
        local car = theCar(true)
        if not (car and same(self:get(), car)) then return end
        local okN, fna = pcall(function() return noAnim:get() end)
        if okN and fna then return end
        local okS, val = pcall(function() return st:get() end)
        if okS and (val == 0 or val == 1) then
            -- Vanilla ManualActivate_Gearbox(cur, false) transitions FROM cur TO (1 - cur)
            local target = 1 - val
            M.hostGearTarget, M.hostGearAnimUntil = target, now() + 1.4
            net.toGuests("g.car.anim", "gear=" .. tostring(target))
        end
    end) and all
    all = probe(CARBP .. "BndEvt__Highlight_Key_K2Node_ComponentBoundEvent_9_OnHighlightInteract__DelegateSignature", function(self)
        if M.animApplying or #net.guests() == 0 then return end
        local car, cm = theCar(true), carManager()
        if not (car and cm and same(self:get(), car)) then return end
        -- UE4SS Blueprint hooks fire POST-execution: inspect TL_KeyTurnStart direction after the event ran!
        local tl = car.TL_KeyTurnStart
        local rev = valid(tl) and tl:IsReversing()
        local playing = valid(tl) and tl:IsPlaying()
        if rev then
            M.keyStarting = false
            net.toGuests("g.car.anim", "key=off")
        elseif playing then
            M.keyStarting = true
            net.toGuests("g.car.anim", "key=start")
        end
    end) and all
    all = probe(CARBP .. "BndEvt__Highlight_Key_K2Node_ComponentBoundEvent_10_OnHighlightInteract__DelegateSignature", function(self)
        if M.animApplying or #net.guests() == 0 then return end
        local car, cm = theCar(true), carManager()
        if not (car and cm and same(self:get(), car)) then return end
        if M.keyStarting and cm.CarIgnitionState == 0 then
            M.keyStarting = false
            net.toGuests("g.car.anim", "key=cancel")
        end
    end) and all
    all = probe(CARBP .. "IgnitionTurningOn", function(self)
        if M.animApplying or #net.guests() == 0 then return end
        local car = theCar(true)
        if car and same(self:get(), car) then
            M.keyStarting = true
            net.toGuests("g.car.anim", "key=rev")
        end
    end) and all
    all = probe(CARBP .. "IgnitionStarted", function(self)
        if M.animApplying or #net.guests() == 0 then return end
        local car = theCar(true)
        if car and same(self:get(), car) then
            M.keyStarting = false
            net.toGuests("g.car.anim", "key=on")
        end
    end) and all
    hostHooked = all
end

function M.getTopLight(cm)
    if not valid(cm) then return false end
    local ok, v = pcall(function() return cm.CarTopLightOnOff == true end)
    return ok and v == true
end

function M.setTopLight(car, cm, want)
    if not (valid(car) and valid(cm)) then return end
    pcall(function()
        cm:SetCarTopLightVariable(want)
        -- FromLoad=true applies CarTopLightOnOff (light, icon, text, ElectronicUpdate_TopLight) idempotently without toggling!
        car:TopLightUpdate(true)
    end)
end

function M.playGearAnim(car, targetState)
    if not valid(car) then return end
    M.animApplying = true
    pcall(function()
        -- TL_GearBox: 0.0 = Park (1), Length = Drive (0). Play() -> Drive (0), Reverse() -> Park (1).
        local tl = car.TL_GearBox
        if valid(tl) then
            if targetState == 0 then tl:Play() else tl:Reverse() end
        else
            car:ManualActivate_Gearbox(targetState, true)
        end
        local evName = targetState == 0 and "veh_shiftStick_drive" or "veh_shiftStick_park"
        local ev = StaticFindObject("/Game/WwiseAudio/Events/Vehicle/veh_incidentals/" .. evName .. "." .. evName)
        local lib = StaticFindObject("/Game/Sound/Blueprints/BPFL_AudioFunctions.Default__BPFL_AudioFunctions_C")
        if valid(ev) and valid(lib) and valid(car.GearShiftSFXPosition) then
            lib:SpawnAndAttachOneShotAkComponent(car.GearShiftSFXPosition, ev, car, {}, {})
        end
    end)
    M.animApplying = false
end

function M.playKeyAnim(car, cm, phase)
    if not (valid(car) and valid(cm)) then return end
    M.animApplying = true
    pcall(function()
        if phase == "start" then
            car:ToggleKeyExtraJiggle(true)
            if valid(car.AC_CarAudio) then car.AC_CarAudio:PlayKeysSFX(true) end
            if valid(car.TL_KeyTurnStart) then car.TL_KeyTurnStart:Play() end
        elseif phase == "rev" then
            cm:SetCarIgnitionState(1)
            if valid(car.AC_CarAudio) then car.AC_CarAudio:Call_StartupRev(true) end
        elseif phase == "cancel" then
            car:ToggleKeyExtraJiggle(false)
            if valid(car.AC_CarAudio) then
                car.AC_CarAudio:Call_StartupRev(false)
                car.AC_CarAudio:PlayKeysSFX(false)
            end
            cm:SetCarIgnitionState(0)
            if valid(car.TL_KeyTurnStart) then car.TL_KeyTurnStart:Reverse() end
        elseif phase == "on" then
            -- Never call TL_KeyTurnStart:Play() here: its FinishedFunc calls IgnitionTurningOn() and resets state 2 -> 1!
            if valid(car.TL_KeyTurnStart) then
                car.TL_KeyTurnStart:Stop()
                car.TL_KeyTurnStart:SetPlaybackPosition(car.TL_KeyTurnStart:GetTimelineLength(), false, true)
            end
            car:ToggleKeyExtraJiggle(false)
            if valid(car.AC_CarAudio) then car.AC_CarAudio:Call_StartupRev(false) end
            cm:SetCarIgnitionState(2)
            if valid(car.Highlight_Key) then car.Highlight_Key.CustomLongDuration = 0.0 end
        elseif phase == "off" then
            car:ToggleKeyExtraJiggle(false)
            if valid(car.AC_CarAudio) then
                car.AC_CarAudio:Call_StartupRev(false)
                car.AC_CarAudio:PlayKeysSFX(false)
            end
            cm:SetCarIgnitionState(0)
            if valid(car.TL_KeyTurnStart) then car.TL_KeyTurnStart:Reverse() end
        end
    end)
    M.animApplying = false
end

local protectCarDoors, softenCarInteraction -- defined below with collision helpers
local seated = {} -- host: guest character full name -> its spot ("D", "P", "R")
local driverGuest, riding, seatMutedAddr
local entryBlockedAddr, remoteOcc, lastOccSent = nil, "", {}
local guestExitingNative, guestExitStartedAt = false, 0
local exits, lastNativeSeat, helloFor = {}, "", nil
function M.isGuestDriver(char)
    return valid(char) and driverGuest == char:GetFullName() and seated[driverGuest] == "D"
end
function M.recoverPassengerLook(pc, me, car, cm)
    if not (M.isRiding() and riding.seat == "P" and cm and cm.PlayerCarState == 1)
        or pc.bShowMouseCursor or not same(pc:GetViewTarget(), car)
        or riding.lookReady or not same(me:GetAttachParentActor(), car) then return end
    riding.lookReady = true
    if pc:IsLookInputIgnored() then
        pc:ResetIgnoreLookInput()
        log("PT|car cleared stale passenger look lock after entry")
    end
end

function M.driverConfirmed()
    return riding and riding.seat == "D" and riding.confirmed and not guestExitingNative
end
-- Teleport entry on garage load has no triggering door. The baked seat
-- selection reads the spawn side, so remember who was driving before teardown.
local returnDriver, returnSeatUntil = false, 0
local function hostCharacter(car)
    local pc = localPC()
    local pawn = pc and pc.Pawn
    if same(pawn, car) then
        local manager = first("BP_MainCharacterManager_C")
        return manager and manager.CharacterActor
    end
    return pawn
end

RegisterLoadMapPostHook(function()
    returnSeatUntil = now() + 15
end)

local function restoreDriverOnGarageReturn()
    if not returnDriver then return end
    local w = world()
    if not valid(w) or w:GetFName():ToString() ~= "RB_Garage" or now() > returnSeatUntil then
        returnDriver = false
        return
    end
    local car, cm = theCar(true), carManager()
    local me = car and hostCharacter(car)
    if not (valid(me) and cm and cm.PlayerCarState == 1 and same(me:GetAttachParentActor(), car)) then return end
    returnDriver = false
    local where = toLocal(car, me:K2_GetActorLocation())
    if where.Y <= 0 then return end
    me:K2_SetActorRelativeLocation(vec(where.X, SPOTS.D.Y, where.Z), false, {}, true)
    -- Recompute seat, camera and the exit handle from the corrected side.
    local resolved = {}
    me:GetCarAttachTransformForCharacter(resolved)
    if resolved.Transform then me:K2_HandleSetCharacterLocation(resolved.Transform, false, true) end
    log("PT|car restored driver after garage return")
end

RegisterLoadMapPreHook(function()
    returnDriver = false
    M.prevHostSeat, M.prevHadGuestDriver = nil, false
    if common.netMode() == "listen" then
        local car = theCar(true)
        local me = car and hostCharacter(car)
        local attached = valid(me) and same(me:GetAttachParentActor(), car)
        if attached then
            local locY = toLocal(car, me:K2_GetActorLocation()).Y
            returnDriver = locY < 0
            M.prevHostSeat = locY > 0 and "P" or "D"
        end
        M.prevHadGuestDriver = driverGuest ~= nil
    elseif common.netMode() == "client" then
        M.prevGuestSeat = riding and riding.seat or nil
    end
    M.zoneHostSeatApplied, M.pendingReenter, M.carCtrlLease, M.carCtrlScanAt = false, nil, nil, 0
    M.hostLights, M.hostWipers, M.wiperPendingUntil, M.hostTopLight = nil, nil, nil, nil
    M.gearAnimUntil, M.ignAnimUntil, M.carBaselineDone, M.topLightHold = 0, 0, false, 0
    M.hostGearTarget, M.hostGearAnimUntil, M.animApplying = nil, 0, false
    seated, exits, lastOccSent = {}, {}, {}
    driverGuest, riding, seatMutedAddr, entryBlockedAddr, helloFor = nil, nil, nil, nil, nil
    remoteOcc, lastNativeSeat, guestExitingNative, guestExitStartedAt = "", "", false, 0
    hostRiding, M.lift, doorHeld, doorHold = false, false, nil, 0
end)

-- Block entering an occupied seat by muting CommandEnterCar on our own pawn whenever we stand on the occupied side.
-- Unlike muting the door (whose Ubergraph jumps to EnterCar internally), muting CommandEnterCar on PDP_MainCharacter
-- intercepts 100% of entry paths (closed door, open doorway, and doorless EmptyDoor) while keeping door open/shut/remove working!
local function syncOccupiedEntry(car, me, blockD, blockP)
    if not (valid(car) and valid(me) and PTNative_Mute) then return end
    local onFoot = not same(me:GetAttachParentActor(), car) and not guestExitingNative
    local wantBlock = false
    if onFoot and (blockD or blockP) then
        local ok, l = pcall(toLocal, car, me:K2_GetActorLocation())
        if ok and l and math.abs(l.X) < 350 and math.abs(l.Y) < 320 then
            wantBlock = (l.Y > 0 and blockP) or (l.Y < 0 and blockD)
        end
    end
    local addr = me:GetAddress()
    if wantBlock and entryBlockedAddr ~= addr then
        entryBlockedAddr = addr
        pcall(PTNative_Mute, addr, "CommandEnterCar")
    elseif not wantBlock and entryBlockedAddr == addr then
        entryBlockedAddr = nil
        if not riding and not guestExitingNative and PTNative_Unmute then
            pcall(PTNative_Unmute, addr)
        end
    end
end
net.on("g.car.occ", function(_, data)
    if common.netMode() ~= "client" then return end
    remoteOcc = data or ""
end)


local lastSent, lastAt, lastGuests, lastH = nil, 0, 0, nil
local function hostTick()
    restoreDriverOnGarageReturn()
    hostHooks()
    local guests = net.guests()
    if #guests == 0 then
        if entryBlockedAddr then
            local pc = localPC()
            syncOccupiedEntry(theCar(true), pc and pc.Pawn, false, false)
        end
        lastSent, lastGuests, lastOccSent, driverGuest, hostRiding = nil, 0, {}, nil, false
        seated, exits = {}, {}
        return
    end
    local car, cm = theCar(true), carManager()
    if not car or not cm then return end
    protectCarDoors(car)
    local hpc = localPC()
    local hme = hpc and hpc.Pawn
    if same(hme, car) then
        local mgr = first("BP_MainCharacterManager_C")
        hme = mgr and mgr.CharacterActor
    end
    local attached = valid(hme) and same(hme:GetAttachParentActor(), car)
    -- If host was passenger before transitioning into a zone, the engine spawns the host in the driver's seat.
    -- Mirror the host back onto the passenger seat natively so the driver's seat stays free for the guest!
    if M.prevHostSeat == "P" and not M.zoneHostSeatApplied and attached and valid(hme) and cm.PlayerCarState == 1 then
        local where = toLocal(car, hme:K2_GetActorLocation())
        if where.Y < 0 then
            M.zoneHostSeatApplied = true
            pcall(function()
                hme:K2_SetActorRelativeLocation(vec(where.X, SPOTS.P.Y, where.Z), false, {}, true)
                local resolved = {}
                hme:GetCarAttachTransformForCharacter(resolved)
                if resolved.Transform then hme:K2_HandleSetCharacterLocation(resolved.Transform, false, true) end
                local fr = doorParts(car)["SLOT_FrontRightDoor"]
                if valid(fr) then hme.OptionalTriggeringDoorRef = fr end
                hostRiding = true
                log("PT|car zone transition: restored host to passenger seat")
            end)
        else
            M.zoneHostSeatApplied = true
        end
    end
    local nativePass = not same(hpc and hpc.Pawn, car) and attached and (toLocal(car, hme:K2_GetActorLocation()).Y > 0)
    if nativePass ~= hostRiding then
        hostRiding = nativePass
        log("PT|car host seat -> %s", hostRiding and "passenger" or "none/driver")
    end
    local hostInD = (attached and not hostRiding) or M.hs(cm) ~= 0
    local hostInP = hostRiding
    local guestInD, guestInP = false, false
    for _, gpc in ipairs(guests) do
        local gc = valid(gpc) and gpc.Pawn
        if valid(gc) then
            softenCarInteraction(gc, car)
            local s = seated[gc:GetFullName()]
            if s == "D" then guestInD = true elseif s == "P" then guestInP = true end
        end
    end
    if not guestInD then driverGuest = nil end
    syncOccupiedEntry(car, hme, guestInD, guestInP)
    for _, gpc in ipairs(guests) do
        local gc = valid(gpc) and gpc.Pawn
        local gSeat = valid(gc) and seated[gc:GetFullName()] or nil
        local occ = ""
        if hostInD or (guestInD and gSeat ~= "D") then occ = occ .. "D" end
        if hostInP or (guestInP and gSeat ~= "P") then occ = occ .. "P" end
        local key = gpc:GetAddress()
        if not lastOccSent[key] or lastOccSent[key].value ~= occ or now() - lastOccSent[key].at > 5 then
            lastOccSent[key] = {value = occ, at = now()}
            pcall(net.toGuest, gpc, "g.car.occ", occ)
        end
    end
    -- past the default 150 m net cull (from the guest's camera, which rides the guest's copy) the car stopped replicating: frozen in
    -- the garage while the host drove off, and in a zone the guest's world never streamed in around the real car (fell through)
    if os.getenv("PT_MUTATE") ~= "norelevant" and not car.bAlwaysRelevant then
        car.bAlwaysRelevant = true
        log("PT|car always relevant for the guest")
    end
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
local function seat(char, car, spot)
    local driver = spot == "D"
    seated[char:GetFullName()], exits[char:GetFullName()] = spot, nil
    if driver then driverGuest = char:GetFullName() elseif driverGuest == char:GetFullName() then driverGuest = nil end
    local lp = SPOTS[spot]
    pcall(function() char:K2_DetachFromActor(1, 1, 1) end) -- a re-seat (the host took the wheel) attaches anew at the new spot
    pcall(function() char.CharacterMovement:DisableMovement() end)
    char:SetActorEnableCollision(false)
    char:K2_AttachToActor(car, NONE, 1, 1, 1, false)
    char:K2_SetActorRelativeLocation(lp, false, {}, true)
    char:K2_SetActorRelativeRotation({Pitch=0, Yaw=0, Roll=0}, false, {}, true)
    sitPose(char, true)
    log("PT|car seated %s at %.1f,%.1f,%.1f", char:GetFullName(), lp.X, lp.Y, lp.Z)
end

-- host: the seat a guest gets: the wanted one when free, else the passenger seat, else the rear one; nil when the car is full
function SPOTS.free(char, want)
    local here, taken, me = {}, {}, char:GetFullName()
    for _, g in ipairs(net.guests()) do local c = g.Pawn; if valid(c) then here[c:GetFullName()] = true end end
    for name, spot in pairs(seated) do if name ~= me and here[name] then taken[spot] = true end end
    if hostRiding then taken.P = true end
    local cm = carManager()
    if cm and M.hs(cm) ~= 0 then taken.D = true end
    for _, spot in ipairs({ want, "P", "R" }) do if spot and not taken[spot] then return spot end end
end

local function guestChar(pc)
    local c = pc.Pawn
    return valid(c) and c:IsA(StaticFindObject("/Script/PenDriverPro.BaseCharacter")) and c or nil
end

M.gliding = function(char)
    if not valid(char) then return false end
    return exits[char:GetFullName()] ~= nil or (guestExitingNative and char:GetAddress() == seatMutedAddr)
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
-- Keep doors and the hood solid (vanilla collision), while preventing client-side hinge breaks.
local protectedDoors = {}
RegisterLoadMapPreHook(function() protectedDoors = {} end)
protectCarDoors = function(car)
    if not valid(car) then return end
    local client = common.netMode() == "client" and os.getenv("PT_MUTATE") ~= "localdoorbreak"
    for _, door in pairs(doorsOf(car)) do
        if valid(door) then
            local addr = door:GetAddress()
            if not protectedDoors[addr] then
                protectedDoors[addr] = true
                if client and PTNative_Mute then pcall(PTNative_Mute, addr, "OnConstraintBroken_Event_0|BreakEvent") end
                if client and valid(door.PhysicsConstraint) then
                    door.PhysicsConstraint:SetAngularBreakable(false, 0)
                    door.PhysicsConstraint:SetLinearBreakable(false, 0)
                end
            end
            if valid(door.MainMesh) and door.MainMesh:GetCollisionResponseToChannel(2) ~= 2 then
                door.MainMesh:SetCollisionResponseToChannel(2, 2)
            end
        end
    end
end

function M.pushOpenParts(car, char)
    if not valid(char) or same(char:GetAttachParentActor(), car) then return end
    local movement = char.CharacterMovement
    if not valid(movement) or movement.MovementMode ~= 1 then return end
    local p, v = char:K2_GetActorLocation(), movement:GetCurrentAcceleration()
    local speed = math.sqrt(v.X^2 + v.Y^2)
    if speed < 50 then
        v = char:GetVelocity()
        speed = math.sqrt(v.X^2 + v.Y^2)
    end
    if speed < 50 or dist(p, car:K2_GetActorLocation()) > 380 then return end
    local direction = vec(v.X/speed,v.Y/speed,0)
    for slot, part in pairs(doorsOf(car)) do
        local mesh, hinge = part.MainMesh, part.PhysicsConstraint
        if slot ~= "SLOT_Hood" and valid(mesh) and valid(hinge) and not hinge:IsBroken() and mesh:IsSimulatingPhysics(NONE) then
            local contact = {}
            local distance = mesh:GetClosestPointOnCollision(p, contact, NONE)
            local point = contact.OutPointOnBody or (contact.X and contact)
            if type(distance) == "number" and distance >= 0 and distance < 45 and point then
                local toward = (point.X-p.X)*direction.X + (point.Y-p.Y)*direction.Y
                if toward > 2 then
                    local impulse = math.min(1800, mesh:GetMass() * 35)
                    mesh:AddImpulseAtLocation(vec(direction.X*impulse,direction.Y*impulse,0),point,NONE)
                end
            end
        end
    end
end

LoopInGameThreadWithDelay(80, function()
    if common.netMode() ~= "listen" or M.ga.host then return end
    local peers = net.guests()
    if #peers == 0 then return end
    local car = theCar(true)
    if not car then return end
    local v = car:GetVelocity()
    if v.X^2 + v.Y^2 + v.Z^2 > 80^2 then return end
    pcall(M.pushOpenParts, car, hostCharacter(car))
    for _, pc in ipairs(peers) do
        if valid(pc) then pcall(M.pushOpenParts, car, pc.Pawn) end
    end
end)
-- The local player runs the native timeline. Only its remote representative
-- is attached here; never run the host's character manager for another pawn.
local function finishExit(char, car, target)
    local id = char:GetFullName()
    local state = exits[id]
    if not state then return end
    local fallback = toWorld(car, vec(-30, state.side*190, 60))
    local rel = target and toLocal(car, target)
    if not rel or math.abs(rel.X) > 400 or math.abs(rel.Y) > 450 or math.abs(rel.Z) > 300
        or (math.abs(rel.X) < 200 and math.abs(rel.Y) < 110) then target = fallback end
    char:K2_SetActorLocation(target, false, {}, true)
    char:SetActorEnableCollision(true)
    char.CharacterMovement:SetComponentTickEnabled(true)
    char.CharacterMovement:SetMovementMode(1, 0)
    exits[id] = nil
    log("PT|car guest landed after native exit")
end

local function beginExit(char, car)
    local id = char:GetFullName()
    local spot = seated[id]
    if not spot then return end
    local state = {side = spot == "D" and -1 or 1, at = now()}
    seated[id], exits[id] = nil, state
    if driverGuest == id then driverGuest = nil end
    char:SetActorEnableCollision(false)
    char.CharacterMovement:DisableMovement()
    char:K2_DetachFromActor(1, 1, 1)
    char:K2_SetActorLocation(toWorld(car, vec(-45, state.side*185, 15)), false, {}, true)
    sitPose(char, false)
end

net.on("g.car.nativeSeat", function(pc, data)
    if common.netMode() ~= "listen" then return end
    local char, car = guestChar(pc), theCar(true)
    if not (char and car) then return end
    local id = char:GetFullName()
    if data == "D" or data == "P" then
        if seated[id] ~= data then
            local l = toLocal(car, char:K2_GetActorLocation())
            if SPOTS.free(char, data) ~= data or math.abs(l.X)>450 or math.abs(l.Y)>420 or math.abs(l.Z)>300 then
                net.toGuest(pc, "g.car.seatAck", "!" .. data)
                return
            end
            seat(char, car, data)
        end
        net.toGuest(pc, "g.car.seatAck", data)
    elseif data == "exit" then
        beginExit(char, car)
    else
        local x,y,z = data:match("^|([%-%.%d]+)|([%-%.%d]+)|([%-%.%d]+)$")
        x,y,z = tonumber(x),tonumber(y),tonumber(z)
        if not (x and y and z) then return end
        beginExit(char, car)
        finishExit(char, car, vec(x,y,z))
    end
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
    if not (char and car and cm) then return end
    local isSeated = seated[char:GetFullName()] and same(char:GetAttachParentActor(), car)
    -- Dome light can be clicked from inside or while standing right next to an open door
    local tlVal = what:match("^toplight=([01])$")
    if tlVal then
        if not isSeated and dist(char:K2_GetActorLocation(), car:K2_GetActorLocation()) > 550 then return end
        local want = tlVal == "1"
        if M.getTopLight(cm) ~= want then
            M.setTopLight(car, cm, want)
            log("PT|car dashboard toplight=%s", tlVal)
        end
        return
    end
    if not isSeated then return end
    -- Smooth real-time key & gearbox animations forwarded during the interaction
    local keyPhase = what:match("^key=(%a+)$")
    if keyPhase and (keyPhase == "start" or keyPhase == "rev" or keyPhase == "cancel" or keyPhase == "on" or keyPhase == "off") then
        M.playKeyAnim(car, cm, keyPhase)
        for _, g in ipairs(net.guests()) do
            if g:GetAddress() ~= pc:GetAddress() then pcall(net.toGuest, g, "g.car.anim", "key=" .. keyPhase) end
        end
        log("PT|car dashboard key=%s", keyPhase)
        return
    end
    local gearAnim = what:match("^gear_anim=([01])$")
    if gearAnim then
        local n = tonumber(gearAnim)
        if cm.MyCarGearBox ~= n and not (M.hostGearTarget == n and now() < (M.hostGearAnimUntil or 0)) then
            M.hostGearTarget, M.hostGearAnimUntil = n, now() + 1.4
            M.playGearAnim(car, n)
            pcall(function() car.VehicleController:SetParkingBrakeActive(n == 1) end)
            for _, g in ipairs(net.guests()) do
                if g:GetAddress() ~= pc:GetAddress() then pcall(net.toGuest, g, "g.car.anim", "gear=" .. gearAnim) end
            end
            log("PT|car dashboard gear_anim=%d", n)
        end
        return
    end
    -- Send final state, not another toggle. Repeated Blueprint notifications must be idempotent.
    local action, value = what:match("^(%a+)=([012])$")
    if action then
        local n = tonumber(value)
        log("PT|car dashboard %s", what)
        if action == "ign" and n ~= 1 and cm.CarIgnitionState ~= n then
            M.playKeyAnim(car, cm, n == 2 and "on" or "off")
        elseif action == "gear" and n < 2 and cm.MyCarGearBox ~= n then
            if not (M.hostGearTarget == n and now() < (M.hostGearAnimUntil or 0)) then
                M.hostGearTarget, M.hostGearAnimUntil = n, now() + 1.4
                M.playGearAnim(car, n)
                pcall(function() car.VehicleController:SetParkingBrakeActive(n == 1) end)
            end
        elseif action == "lights" and n < 2 and cm.CarLightsOn ~= (n == 1) then
            car:ToggleHeadlights()
        elseif action == "wipers" and n < 2 and cm.WiperBladesOnOff ~= (n == 1) then
            car:ToggleWiperBlades()
        end
        return
    end
    if what == "ign" then
        -- 0 off, 1 starting, 2 running: a press while it is starting finishes the start (it read as running and switched the engine off:
        -- "Starting engine" stuck, friend session 2026-11-15)
        local to = cm.CarIgnitionState == 2 and 0 or 2
        M.playKeyAnim(car, cm, to == 2 and "on" or "off")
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
        M.hostGearTarget, M.hostGearAnimUntil = to, now() + 1.4
        M.playGearAnim(car, to)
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
            if char and exits[char:GetFullName()] and now() - exits[char:GetFullName()].at > 6 then
                finishExit(char, car)
            end
            if char and not on then
                seated[char:GetFullName()] = nil -- left by any path (death, unstick, the game's exit)
                if driverGuest == char:GetFullName() then driverGuest = nil end
            end
            if on and not seated[char:GetFullName()] and not exits[char:GetFullName()] then
                -- Guest was spawned inside the car by the game on zone load: assign the proper free seat immediately
                -- (if host took P to preserve a guest driver, give D; otherwise P) without ejecting the guest.
                local want = (M.prevHostSeat == "P" and M.prevHadGuestDriver) and "D" or "P"
                local free = SPOTS.free(char, want)
                if free then
                    seat(char, car, free)
                    net.toGuest(pc, "g.car.reenter", free)
                    log("PT|car guest attached by game on zone load -> assigned %s", free)
                end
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
local followed, followLoop, followUnmute = nil, nil, nil
local tickStep, tickAt, tickHooked = nil, 0, false
local function hookTick(car)
    if tickHooked or not TICK then return end
    tickHooked = pcall(RegisterHook, car:GetClass():GetFullName():gsub("^%S+ ", "") .. ":ReceiveTick", function(self)
        if tickStep and self:get():GetFullName() == followed then
            tickAt = os.clock(); tickStep()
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
    M.zoneGraceUntil = now() + 25
    local physical, previousAt, stoppedAt, poseMuted = false, os.clock(), nil, false
    local carAddress=car:GetAddress()
    followUnmute=function() if poseMuted then PTNative_Unmute(carAddress);poseMuted=false end end
    local function step()
        local ok, err = pcall(function()
            local t, rm = os.clock(), car.ReplicatedMovement -- os.clock: wall time on Windows, no engine call each frame
            local dt = math.min(0.1, math.max(0, t - previousAt)); previousAt = t
            local physical = false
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
                if LOOK and math.abs(turn) > 0.0001 and pc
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
    end
    tickStep = step
    hookTick(car)
    followLoop = LoopInGameThreadWithDelay(1, function()
        if not valid(car) then followUnmute();followUnmute=nil;CancelDelayedAction(followLoop); followLoop, followed, tickStep = nil, nil, nil; return end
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
    -- Always rebind BP_Controller_PlayerCar to the host's replicated car after dedupe destroys the local copy!
    -- Otherwise BP_Controller_PlayerCar.PlayerCarReference points to the destroyed copy and LookLeftRight/LookUpDown do nothing.
    local ctrl = first("BP_Controller_PlayerCar_C")
    if valid(ctrl) and not same(ctrl.PlayerCarReference, car) then
        pcall(function()
            ctrl.PlayerCarReference = car
            ctrl:InitializeController()
        end)
        log("PT|car rebound BP_Controller_PlayerCar to host car")
    end
end

-- X8: once the host attached us, hold the replicated offset; the pawn arrives attached but far off its seat
riding = nil
RegisterLoadMapPreHook(function() riding = nil end)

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
local applyingState = false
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
    local topLight = head[7] ~= nil and (head[7] == "1") or nil
    if car then
        if cm.CarIgnitionState ~= ign and now() > (M.ignAnimUntil or 0) then
            if M.carBaselineDone then
                M.playKeyAnim(car, cm, ign == 2 and "on" or (ign == 1 and "rev" or "off"))
            else
                pcall(function() car:ManualSetIgnition_NoAnim(ign) end)
            end
        end
        if cm.MyCarGearBox ~= gear and now() > (M.gearAnimUntil or 0) then
            -- A snapshot can arrive during an animated shift. Once the hold has
            -- expired, apply the authoritative gear without starting a second shift.
            pcall(function() car:ManualActivate_Gearbox(gear, true) end)
        end
        pcall(function()
            if car.VehicleController:GetParkingBrakeActive() ~= hb then car.VehicleController:SetParkingBrakeActive(hb) end
        end)
        if topLight ~= nil then
            M.hostTopLight = topLight and 1 or 0
            if now() > (M.topLightHold or 0) and M.getTopLight(cm) ~= topLight then
                M.setTopLight(car, cm, topLight)
            end
        end
    end
    M.hostLights = lights and 1 or 0
    if cm.CarLightsOn ~= lights then pcall(function() cm:SetCarLightsOn(lights) end) end
    M.carBaselineDone = true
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
    if not valid(pawn) or not car or dist(pawn:K2_GetActorLocation(), car:K2_GetActorLocation()) > 600 then return end
    if verb ~= "" and verb ~= "shut" then return end
    if not valid(part) then log("PT|car door intent: no door at %s", tostring(slot)); return end
    M.localDoorAction = true
    if shut then
        pcall(function() part:AttemptShut() end)
    else
        pcall(function() part:AttemptOpen() end)
    end
    M.localDoorAction = false
    log("PT|car door intent %s %s applied", slot, shut and "shut" or "open")
end)

net.on("g.car.s", function(_, data)
    if common.netMode() ~= "client" then return end
    applyingState = true
    local ok, err = pcall(applyState, data)
    applyingState = false
    if not ok then log("PT|error car apply %s", tostring(err)) end
end)

net.on("g.car.anim", function(_, data)
    if common.netMode() ~= "client" then return end
    local car, cm = theCar(false), carManager()
    if not (car and cm) then return end
    local gVal = data:match("^gear=([01])$")
    if gVal then
        local n = tonumber(gVal)
        if cm.MyCarGearBox ~= n then
            M.gearAnimUntil = now() + 1.4
            applyingState = true
            M.playGearAnim(car, n)
            applyingState = false
        end
        return
    end
    local kPhase = data:match("^key=(%a+)$")
    if kPhase then
        M.ignAnimUntil = now() + ((kPhase == "start" or kPhase == "rev") and 3.0 or 1.2)
        applyingState = true
        M.playKeyAnim(car, cm, kPhase)
        applyingState = false
    end
end)

function M.unlockCamera(pc, me)
    if valid(pc) then
        pcall(function() pc:ResetIgnoreInputFlags() end)
        pcall(function() pc:SetIgnoreLookInput(false) end)
        pcall(function() pc:SetIgnoreMoveInput(false) end)
        pcall(function() pc.bShowMouseCursor = false end)
        pcall(function() StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary"):SetInputMode_GameOnly(pc) end)
    end
    if valid(me) and valid(pc) then pcall(function() me:EnableInput(pc) end) end
end

net.on("g.car.reenter", function(_, seat)
    if common.netMode() ~= "client" then return end
    if seat ~= "D" and seat ~= "P" then return end
    M.pendingReenter = seat
    log("PT|car queued native zone reenter -> %s", seat)
end)

local function sendExit()
    local pc = localPC()
    if not (riding and not guestExitingNative and pc and valid(pc.Pawn)) then return end
    local me = pc.Pawn
    local fn = StaticFindObject("/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C:Exit Car")
    if valid(fn) then fn(me, false, false) end
end

function M.ensureCarCamera(pc, me, car, cm)
    if not (valid(pc) and valid(car)) then return end
    pcall(function()
        local ctrls = FindAllOf("BP_Controller_PlayerCar_C") or {}
        if #ctrls == 0 and common.netMode() == "client" then
            -- In wilderness zones BP_Controller_PlayerCar_C is server-only or destroyed with the local car copy; spawn one locally.
            local cls = StaticFindObject("/Game/Systems/Controller/BP_Controller_PlayerCar.BP_Controller_PlayerCar_C")
            if not valid(cls) then pcall(function() cls = LoadAsset("/Game/Systems/Controller/BP_Controller_PlayerCar.BP_Controller_PlayerCar_C") end) end
            if valid(cls) then
                local w = world()
                local gs = UEHelpers.GetGameplayStatics()
                local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 }, Translation = { X = 0, Y = 0, Z = 0 }, Scale3D = { X = 1, Y = 1, Z = 1 } }
                local sp = gs:FinishSpawningActor(gs:BeginDeferredActorSpawnFromClass(w, cls, xf, 1, nil), xf)
                if valid(sp) then ctrls = { sp } end
            end
        end
        for _, c in ipairs(ctrls) do
            if valid(c) then
                c.PlayerCarReference = car
                pcall(function() c:InitializeController() end)
                pcall(function() c:SetControllerInput(true) end)
                pcall(function() c:EnableInput(pc) end)
            end
        end
        for _, mc in ipairs(FindAllOf("BP_Controller_MainCharacter_C") or {}) do
            if valid(mc) then pcall(function() mc:SetControllerInput(false) end) end
        end
        if valid(cm) then
            if not same(cm.NewCarActor, car) then cm.NewCarActor = car end
            if cm.PlayerCarState ~= 1 then
                local ok = pcall(function() cm["Set PlayerCarState"](cm, 1) end)
                if not ok then cm.PlayerCarState = 1 end
            end
        end
        car.ViewSnapping = false
        pcall(function() car:AutoControlCameraRelease() end)
        car.IsAutoControlling = false
        car.Camera_AutoControlAmount_target = 0.0
        car.Camera_AutoControlAmount_current = 0.0
        if valid(car.FirstPersonCamera) then pcall(function() car.FirstPersonCamera:SetActive(true, false) end) end
        pcall(function() pc:SetViewTargetWithBlend(car, 0.0, 1, 0.0, false) end)
        M.unlockCamera(pc, me)
    end)
end

net.on("g.car.seatAck", function(_, data)
    if common.netMode() ~= "client" or not riding then return end
    if riding.confirmed or guestExitingNative then return end
    if data == riding.seat then
        riding.confirmed = true
    elseif data == "!" .. riding.seat then
        -- During zone load the engine spawns the guest in D even when the host is in D:
        -- shift seamlessly inside the cabin to the free front seat instead of playing Exit Car!
        local alt = riding.seat == "D" and "P" or "D"
        if now() < (M.zoneGraceUntil or 0) and not remoteOcc:find(alt, 1, true) then
            M.pendingReenter = alt
            log("PT|car seat %s occupied on zone load -> shifting seamlessly to %s", riding.seat, alt)
            return
        end
        ov.post("Seat occupied", "warn", "car.full")
        sendExit()
    end
end)

local hooked = false
M.hookedBP = {}
local function hookAll()
    if hooked then return end
    local allHooked = true
    -- Hook Exit Car on guest so host detaches immediately BEFORE OnRep_AttachmentReplication can yank the guest back in,
    -- AND hold door sync (doorHold) so car_doors.lua never freezes the exit door shut while AttemptDoorExit() swings it open!
    if not M.hookedBP.exitCar then
        local oke = pcall(RegisterHook, "/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C:Exit Car", function(self)
            pcall(function()
                if common.netMode() ~= "client" then return end
                local pc = localPC()
                if not (pc and riding and not guestExitingNative and same(self:get(), pc.Pawn)) then return end
                guestExitingNative = true
                guestExitStartedAt = now()
                doorHold = now() + 4.2
                local car = theCar(false)
                if car then
                    local slot = (riding and riding.seat == "D") and "SLOT_FrontLeftDoor" or "SLOT_FrontRightDoor"
                    if M.dw.markOpen then M.dw.markOpen(slot) end
                    -- AttemptOpen itself sends the door intent exactly once.
                end
                if PTNative_Mute then
                    seatMutedAddr = pc.Pawn:GetAddress()
                    pcall(PTNative_Mute, seatMutedAddr, "OnRep_ReplicatedMovement|OnRep_AttachmentReplication")
                end
                net.toHost("g.car.nativeSeat", "exit")
                log("PT|car guest native Exit Car started")
            end)
        end)
        M.hookedBP.exitCar = oke
        if not oke then allHooked = false end
    end
    -- Both dashboard interactions and bound keys end in the manager setters.
    for method, action in pairs({
        SetCarLightsOn = "lights", SetWipersOnOffVariable = "wipers",
        SetCarGearBoxState = "gear", SetCarIgnitionState = "ign",
    }) do
        local key = "ctl:" .. action
        if not M.hookedBP[key] then
            M.hookedBP[key] = pcall(RegisterHook, "/Game/Systems/Managers/BP_CarManager.BP_CarManager_C:" .. method, function(self, arg)
                if applyingState or common.netMode() ~= "client" or not M.isRiding() then return end
                if not same(self:get(), carManager()) then return end
                local value
                if action == "lights" then
                    value = self:get().CarLightsOn and 1 or 0
                elseif action == "wipers" then
                    value = self:get().WiperBladesOnOff and 1 or 0
                    if value == M.hostWipers then return end
                    M.wiperPendingUntil = now() + 1.2
                else
                    value = arg:get()
                end
                if action == "ign" then
                    -- Highlight_Key hooks handle animated key start/off/on; only forward ign=0/2 if no key anim is active
                    if value == 1 or now() < (M.ignAnimUntil or 0) then return end
                end
                if action == "gear" then
                    if now() < (M.gearAnimUntil or 0) then return end
                    M.gearAnimUntil = now() + 1.4
                end
                net.toHost("g.car.ctl", action .. "=" .. tostring(value))
            end)
            if not M.hookedBP[key] then allHooked = false end
        end
    end
    -- The lever timelines can update their manager fields after a network
    -- snapshot has already arrived. Forward the button against the last
    -- authoritative state as well. Both paths send the same absolute value.
    for method, action in pairs({ToggleWiperBlades="wipers", ToggleHeadlights="lights"}) do
        if not M.hookedBP[method] then
            M.hookedBP[method] = pcall(RegisterHook, "/Game/Characters/PlayerCar/BP_PlayerCarNew.BP_PlayerCarNew_C:" .. method, function(self)
                if applyingState or common.netMode() ~= "client" or not M.isRiding() then return end
                if not same(self:get(), theCar(false)) then return end
                local previous = action == "lights" and M.hostLights or M.hostWipers
                if previous == nil then return end
                if action == "wipers" then M.wiperPendingUntil = now() + 1.2 end
                net.toHost("g.car.ctl", action .. "=" .. (1 - previous))
            end)
            if not M.hookedBP[method] then allHooked = false end
        end
    end
    if not M.hookedBP.TopLightUpdate then
        -- Hook SetCarTopLightVariable directly: receives the exact new bool value (immune to Pre/Post toggle inversion!)
        M.hookedBP.TopLightUpdate = pcall(RegisterHook, "/Game/Systems/Managers/BP_CarManager.BP_CarManager_C:SetCarTopLightVariable", function(self, arg)
            if applyingState or common.netMode() ~= "client" then return end
            if not same(self:get(), carManager()) then return end
            local ok, want = pcall(function() return arg:get() == true end)
            if not ok then return end
            if M.hostTopLight ~= nil and (want and 1 or 0) == M.hostTopLight then return end
            M.topLightHold = now() + 1.2
            net.toHost("g.car.ctl", "toplight=" .. (want and 1 or 0))
        end)
        if not M.hookedBP.TopLightUpdate then allHooked = false end
    end
    if not M.hookedBP.ManualActivate_Gearbox then
        M.hookedBP.ManualActivate_Gearbox = pcall(RegisterHook, "/Game/Characters/PlayerCar/BP_PlayerCarNew.BP_PlayerCarNew_C:ManualActivate_Gearbox", function(self, st, noAnim)
            if applyingState or common.netMode() ~= "client" or not M.isRiding() then return end
            if not same(self:get(), theCar(false)) then return end
            local okN, fna = pcall(function() return noAnim:get() end)
            if okN and fna then return end
            local okS, val = pcall(function() return st:get() end)
            if okS and (val == 0 or val == 1) then
                -- Vanilla ManualActivate_Gearbox(cur, false) transitions FROM cur TO (1 - cur)
                local target = 1 - val
                M.gearAnimUntil = now() + 1.4
                net.toHost("g.car.ctl", "gear_anim=" .. tostring(target))
            end
        end)
        if not M.hookedBP.ManualActivate_Gearbox then allHooked = false end
    end
    for method, phaseFn in pairs({
        BndEvt__Highlight_Key_K2Node_ComponentBoundEvent_9_OnHighlightInteract__DelegateSignature = function(car)
            -- Post-hook: TL_KeyTurnStart is already reversing on 2->0 (off) or playing forward on 0->start!
            local tl = car.TL_KeyTurnStart
            if valid(tl) and tl:IsReversing() then
                M.keyStarting = false
                return "off"
            elseif valid(tl) and tl:IsPlaying() then
                M.keyStarting = true
                return "start"
            end
        end,
        BndEvt__Highlight_Key_K2Node_ComponentBoundEvent_10_OnHighlightInteract__DelegateSignature = function(_, cm)
            if M.keyStarting and cm.CarIgnitionState == 0 then
                M.keyStarting = false
                return "cancel"
            end
        end,
        IgnitionTurningOn = function() M.keyStarting = true; return "rev" end,
        IgnitionStarted = function() M.keyStarting = false; return "on" end,
    }) do
        if not M.hookedBP[method] then
            M.hookedBP[method] = pcall(RegisterHook, "/Game/Characters/PlayerCar/BP_PlayerCarNew.BP_PlayerCarNew_C:" .. method, function(self)
                if applyingState or common.netMode() ~= "client" or not M.isRiding() then return end
                local car, cm = theCar(false), carManager()
                if not (car and cm and same(self:get(), car)) then return end
                local phase = phaseFn(car, cm)
                if phase then
                    M.ignAnimUntil = now() + ((phase == "start" or phase == "rev") and 3.0 or 1.2)
                    net.toHost("g.car.ctl", "key=" .. phase)
                end
            end)
            if not M.hookedBP[method] then allHooked = false end
        end
    end
    -- Sync manual door/hood/trunk open & shut intents to the host; entry/exit runs 100% natively via PT_Coop_P.pak!
    for fn, suffix in pairs({ AttemptOpen = "", AttemptShut = "|shut" }) do
        for _, path in ipairs({ DOORBP, HOODBP }) do
            local okd, errd = M.hookedBP[path .. fn], nil
            if not okd then okd, errd = pcall(RegisterHook, path .. fn, function(self)
                pcall(function()
                    if common.netMode() ~= "client" then return end
                    local part, car = self:get(), theCar(false)
                    if not (valid(part) and car and same(part:GetAttachParentActor(), car)) then return end
                    local slot = part.RootComponent.AttachParent:GetFName():ToString()
                    if path == HOODBP and slot ~= "SLOT_Hood" then return end
                    if slot == "SLOT_Hood" and riding then return end
                    local m = part.MainMesh
                    local key = part:GetAddress()
                    if valid(m) and not doorRest[key] and not m:IsSimulatingPhysics(FName("None")) then
                        local l, r = m.RelativeLocation, m.RelativeRotation
                        doorRest[key] = { parent = m.AttachParent, loc = vec(l.X, l.Y, l.Z), rot = { Pitch = r.Pitch, Yaw = r.Yaw, Roll = r.Roll } }
                    end
                    if suffix == "" and M.dw.markOpen then M.dw.markOpen(slot) end
                    if M.localDoorAction or applyingState then return end
                    if suffix == "" or (valid(m) and m:IsSimulatingPhysics(FName("None"))) then doorHold = math.max(doorHold, now() + 1.8) end
                    net.toHost("g.car.door", slot .. suffix)
                end)
            end) end
            M.hookedBP[path .. fn] = okd
            if not okd then allHooked = false; if not M.hookedBP.warned then M.hookedBP.warned = true; log("PT|probe car hook %s not registered yet: %s", fn, tostring(errd)) end end
        end
    end
    hooked = allHooked
end

-- Guest driving (keyboard + analog gamepad), seated hotkeys, junction lift, and steering wheel mirror live in car_drive.lua.
M.isRiding = function() return riding ~= nil and riding.confirmed and not guestExitingNative end
function M.applyWipers(car)
    local previous = applyingState
    applyingState = true
    pcall(function() car:ToggleWiperBlades() end)
    applyingState = previous
end
require("car_drive")({
    common = common, net = net, M = M, log = log, valid = valid, same = same, first = first,
    localPC = localPC, theCar = theCar, carManager = carManager, toLocal = toLocal, guestChar = guestChar, probe = probe,
    isRiding = M.isRiding,
    getDriverGuest = function() return driverGuest end,
})

local unstickWanted = false
common.onKey("F8", function() unstickWanted = true end)
local function unstick()
    local pc = localPC()
    local me = pc and pc.Pawn
    if not (pc and valid(me)) then return end
    local car, cm = theCar(common.netMode() == "listen"), carManager()
    if valid(car) and same(me:GetAttachParentActor(), car) then
        M.ensureCarCamera(pc, me, car, cm)
    else
        M.unlockCamera(pc, me)
    end
    log("PT|car unstick controls reset")
end

-- ReceiveHit uses the impact normal even on a horizontal run into a
-- stationary windshield. Suppress that event only while supported by our car.
local supportGuard
local function clearSupportGuard()
    if not supportGuard then return end
    local previous = common.resolve(supportGuard)
    if previous and previous.SuppressNextFall then previous.SuppressNextFall = false end
    supportGuard = nil
end
RegisterLoadMapPreHook(function() supportGuard = nil end)
LoopInGameThreadWithDelay(16, function()
    if common.netMode() ~= "client" then clearSupportGuard(); return end
    local pc = localPC()
    local me = pc and pc.Pawn
    local car = theCar(false)
    if not (valid(me) and valid(car)) or riding or guestExitingNative then clearSupportGuard(); return end
    local ok, supported = pcall(function()
        local base = me.BasedMovement.MovementBase
        if not valid(base) or me.CharacterMovement.MovementMode ~= 1 then return false end
        local owner = base:GetOwner()
        if not valid(owner) or not (same(owner, car) or same(owner:GetAttachParentActor(), car)) then return false end
        local sample = M.ga.motion and M.ga.motion()
        local bodySpeed = me:GetVelocity()
        local carSpeed = sample and sample.v or car.ReplicatedMovement.LinearVelocity
        return math.abs(bodySpeed.Z) < 70 and carSpeed.X^2 + carSpeed.Y^2 + carSpeed.Z^2 < 50^2
    end)
    if not ok or not supported then clearSupportGuard(); return end
    if not supportGuard and me.SuppressNextFall then return end -- a vanilla suppression already owns this flag
    supportGuard = supportGuard or common.lease(me)
    if supportGuard then me.SuppressNextFall = true end
end)

local function guestTick()
    if doorHeld and now() >= doorHold then
        local held = doorHeld
        doorHeld = nil
        applyingState = true
        local ok, err = pcall(applyState, held)
        applyingState = false
        if not ok then log("PT|error car apply %s", tostring(err)) end
    end
    if unstickWanted then
        unstickWanted = false
        pcall(unstick)
        ov.post("Controls reset", "info", "unstick")
    end
    local car = theCar(false)
    if not car then return end
    hookAll()
    local c0 = #localCopies()
    if c0 > 0 then dedupe(car) end
    local cm = carManager()
    if cm and not same(cm.NewCarActor, car) then cm.NewCarActor = car end
    -- Keep BP_Controller_PlayerCar bound to the host's replicated car (cached to avoid 4 Hz FindFirstOf overhead)
    local ctrl = M.carCtrlLease and common.resolve(M.carCtrlLease) or nil
    if not valid(ctrl) and now() - (M.carCtrlScanAt or 0) > 2.0 then
        M.carCtrlScanAt = now()
        ctrl = first("BP_Controller_PlayerCar_C")
        if valid(ctrl) then M.carCtrlLease = common.lease(ctrl) end
    end
    if valid(ctrl) and not same(ctrl.PlayerCarReference, car) then
        pcall(function()
            ctrl.PlayerCarReference = car
            ctrl:InitializeController()
        end)
        log("PT|car rebound BP_Controller_PlayerCar to host car")
    end
    if not M.ga.mine then
        if followed ~= car:GetFullName() then
            follow(car)
        elseif car.Chassis:IsSimulatingPhysics(NONE) then
            -- Ignition and vehicle Blueprint events can wake a follower.
            car.Chassis:SetSimulatePhysics(false)
            car.VehicleController:SetComponentTickEnabled(false)
        end
    end
    local pc = localPC()
    local me = pc and pc.Pawn
    if valid(me) then
        -- If guest was seated before a zone transition and spawned on foot outside the car, re-enter natively
        if M.prevGuestSeat and not M.pendingReenter and not guestExitingNative and not same(me:GetAttachParentActor(), car) then
            local w = world()
            local wn = valid(w) and w:GetFName():ToString() or ""
            if wn ~= "" and wn ~= "RB_MainMenu" and not wn:find("Garage", 1, true) then
                local want = M.prevGuestSeat
                local dBusy = remoteOcc:find("D", 1, true) ~= nil
                local pBusy = remoteOcc:find("P", 1, true) ~= nil
                local pick = (want == "D" and not dBusy) and "D" or ((want == "P" and not pBusy) and "P" or (not pBusy and "P" or (not dBusy and "D" or nil)))
                if pick then
                    M.prevGuestSeat = nil
                    M.pendingReenter = pick
                    log("PT|car zone transition: auto-reenter %s (was %s)", pick, want)
                end
            end
        end
        -- Seamless seat placement after zone transition (no exit/re-enter animation!)
        if M.pendingReenter and not guestExitingNative then
            local seat = M.pendingReenter
            M.pendingReenter = nil
            M.prevGuestSeat = nil
            pcall(function()
                M.unlockCamera(pc, me)
                local door = doorParts(car)[seat == "D" and "SLOT_FrontLeftDoor" or "SLOT_FrontRightDoor"]
                if same(me:GetAttachParentActor(), car) and valid(cm) and cm.PlayerCarState == 1 then
                    -- Already in native car mode (PlayerCarState == 1): shift seat/camera/exit-handle in-place with zero animation!
                    local where = toLocal(car, me:K2_GetActorLocation())
                    me:K2_SetActorRelativeLocation(vec(where.X, SPOTS[seat].Y, where.Z), false, {}, true)
                    local resolved = {}
                    me:GetCarAttachTransformForCharacter(resolved)
                    if resolved.Transform then me:K2_HandleSetCharacterLocation(resolved.Transform, false, true) end
                    if valid(door) then me.OptionalTriggeringDoorRef = door end
                    M.ensureCarCamera(pc, me, car, cm)
                    riding = { car = car:GetFullName(), seat = seat, at = now() }
                    lastNativeSeat = seat
                    net.toHost("g.car.nativeSeat", seat)
                    log("PT|car shifted guest seamlessly in cabin -> %s", seat)
                else
                    -- Pawn is on foot OR raw-attached by replication with PlayerCarState == 0: run native teleport CommandEnterCar!
                    if same(me:GetAttachParentActor(), car) then me:K2_DetachFromActor(1, 1, 1) end
                    local side = seat == "D" and -1 or 1
                    if entryBlockedAddr == me:GetAddress() and PTNative_Unmute then
                        entryBlockedAddr = nil
                        pcall(PTNative_Unmute, me:GetAddress())
                    end
                    me:K2_SetActorLocation(toWorld(car, vec(0, side * 165, 20)), false, {}, true)
                    me:CommandEnterCar(true, door, false)
                    M.ensureCarCamera(pc, me, car, cm)
                    log("PT|car teleport-entered guest on zone load -> %s", seat)
                end
            end)
        end
        softenCarInteraction(me, car)
        protectCarDoors(car)
        syncOccupiedEntry(car, me, remoteOcc:find("D", 1, true) ~= nil, remoteOcc:find("P", 1, true) ~= nil)
        -- Native PT_Coop_P.pak seating: never mute CommandEnterCar / Exit Car (unless seat is occupied)!
        -- Mute OnRep_ReplicatedMovement + OnRep_AttachmentReplication while seated & exiting so server pawn replication
        -- cannot jitter the camera or teleport the guest back into the car during ExitCarTimeline.
        local attached = same(me:GetAttachParentActor(), car)
        local curSeat = ""
        if attached and not guestExitingNative then
            -- The role stays fixed through bumps and pose corrections until the pawn exits.
            curSeat = riding and riding.car == car:GetFullName() and riding.seat
                or (toLocal(car, me:K2_GetActorLocation()).Y > 0 and "P" or "D")
        end
        if curSeat ~= lastNativeSeat then
            lastNativeSeat = curSeat
            if curSeat ~= "" then
                guestExitingNative = false
                riding = { car = car:GetFullName(), seat = curSeat, at = now() }
                if PTNative_Mute then
                    seatMutedAddr = me:GetAddress()
                    pcall(PTNative_Mute, seatMutedAddr, "OnRep_ReplicatedMovement|OnRep_AttachmentReplication")
                end
                net.toHost("g.car.nativeSeat", curSeat)
                log("PT|car guest native seat -> %s", curSeat)
                -- If the pawn arrived already attached via server replication (zone load) without running local CommandEnterCar,
                -- cm.PlayerCarState is still 0 and ViewTarget is still the character ("floating in air, locked camera").
                -- Trigger native teleport-entry CommandEnterCar(true, door, false) + ensureCarCamera automatically!
                if valid(cm) and cm.PlayerCarState == 0 and not M.pendingReenter then
                    M.pendingReenter = curSeat
                    log("PT|car attached with PlayerCarState=0 -> triggering native CommandEnterCar(%s)", curSeat)
                end
            else
                riding = nil
                if not guestExitingNative then
                    guestExitStartedAt = now()
                    net.toHost("g.car.nativeSeat", "exit")
                end
                guestExitingNative = true
            end
        end
        if riding and not riding.confirmed and now() - riding.at > 1 then
            riding.at = now()
            net.toHost("g.car.nativeSeat", riding.seat)
        end
        M.recoverPassengerLook(pc, me, car, cm)
        -- Finish native exit once ExitCarTimeline completes (detached AND Walking mode 1), or safety timeout after 4s
        if guestExitingNative then
            if not attached then
                local mode = 0
                pcall(function() mode = me.CharacterMovement.MovementMode end)
                -- Mode 1 = Walking, Mode 3 = Falling (stepping onto floor) — both mean ExitCarTimeline finished!
                if mode == 1 or mode == 3 or now() - guestExitStartedAt > 2.2 then
                    guestExitingNative = false
                    local loc = me:K2_GetActorLocation()
                    net.toHost("g.car.nativeSeat", string.format("|%.1f|%.1f|%.1f", loc.X, loc.Y, loc.Z))
                    local addr = seatMutedAddr
                    seatMutedAddr = nil
                    if addr and PTNative_Unmute then
                        common.defer(500, function()
                            if not riding and not guestExitingNative and entryBlockedAddr ~= addr and valid(me) and me:GetAddress() == addr then pcall(PTNative_Unmute, addr) end
                        end)
                    end
                    log("PT|car guest native exit landed at %.0f,%.0f,%.0f", loc.X, loc.Y, loc.Z)
                end
            elseif now() - guestExitStartedAt > 4.0 then
                guestExitingNative = false
            end
        end
    end
    if helloFor ~= car:GetFullName() then
        helloFor = car:GetFullName()
        net.toHost("g.car.hello")
    end
end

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
