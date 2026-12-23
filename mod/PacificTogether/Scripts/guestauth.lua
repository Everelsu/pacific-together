-- Guest authority over the car it drives (owner 2026-11-12: "when guest is in the driver's seat, HIS game decides the physics").
-- Before, the guest's keys went to the host, the host simulated and the guest saw it through the follower: ping + 100-250 ms late
-- ("rather alien to control"). Now the guest at the wheel simulates its own car copy from its own keys and streams the result;
-- the host's car follows that stream with car.lua's follower (the one the guest uses when the host drives). Only the transform
-- and physics change hands: ignition, gear, lights, parts, fuel and the trunk stay the host's (docs/spikes/guestauth.md).
--   g.guestauth.car  guest -> host  "<world token>|<guest clock>|x|y|z|pitch|yaw|roll|vx|vy|vz" (g.motion.car's fields), 20 Hz
-- Back to the host when the guest leaves the wheel, the host takes it, or no sample came for 1 s: physics on where the car is,
-- with the last sample's velocity. Mutation noguestauth: not offered, the host simulates the guest's driving as before.
local common = require("common")
local net = require("net")
local car = require("car")
local log = common.log

local ga = car.ga
if not ga then return {} end -- car.lua disabled (mutation nocarsync)
-- M.off (guest side): when true, the host simulates the guest's driving via g.car.drive.
-- Enabled by default outside the garage so steering/throttle/brake react with zero network latency;
-- the guest can toggle it anytime with F9 (7). MUT: mutation noguestauth, host side too.
local MUT = os.getenv("PT_MUTATE") == "noguestauth"
local M = { off = MUT }
function M.toggle() M.off = MUT or not M.off; return "Guest drives own car: " .. (M.off and "off (host simulates)" or "on (client-side physics)") end
local NONE = FName("None")
local TIMEOUT = 1 -- s without a sample: the host takes the car back
local function valid(o) return o ~= nil and o:IsValid() end
local function same(a, b) return valid(a) and valid(b) and a:GetFullName() == b:GetFullName() end
local function kml() return StaticFindObject("/Script/Engine.Default__KismetMathLibrary") end
local function localPC()
    local pc = require("UEHelpers").GetPlayerController()
    return valid(pc) and pc:IsLocalController() and pc or nil
end
-- this character sits at the wheel of that car (car-local Y < 0: the driver's side, as car.lua's key poll checks)
local function atWheel(char, c)
    return valid(char) and c and same(char:GetAttachParentActor(), c)
        and kml():InverseTransformLocation(c:GetTransform(), char:K2_GetActorLocation()).Y < 0
end
RegisterLoadMapPreHook(function() ga.mine, ga.host, ga.axis, ga.pc = false, false, nil, nil end)

-- guest -------------------------------------------------------------------------------------------------------------------
local test -- { keys, at }: the test bot's g.car.drive intents (it cannot press keys in a headless game)
if os.getenv("PT_SCENARIO") then
    net.testTap = function(kind, payload) if kind == "g.car.drive" then test = { payload, os.clock() } end end
end
local yaw, hooked = nil, false
-- First ~0.35 s: ensure the guest's car doesn't launch/flip on physics-on before streaming to the host.
-- Deliberate driving during the probe never counts as an unstable launch; only extreme tilt/vertical pop or uncommanded launch does.
local probe, blocked, seatedAt = nil, false, nil
-- shortcut: not in the garage. There the guest's car was thrown about while it sat at the wheel and the host worked on the car
-- (carsync 2026-11-12: wheel and door removed, handback velocity 4800 uu/s); the host simulates there as before. Find the cause
-- (part removal under a simulating copy?) before allowing it.
local function inGarage()
    local w = require("UEHelpers").GetWorld()
    local ok, name = pcall(function() return require("UEHelpers").GetGameplayStatics():GetCurrentLevelName(w, true):ToString() end)
    return ok and name:find("Garage", 1, true) ~= nil
end
local function keys(pc)
    local th, br, st, hb = 0, 0, 0, 0
    if car.readDriveInput then
        th, br, st, hb = car.readDriveInput(pc)
    end
    if th + br + math.abs(st) + hb == 0 and test and os.clock() - test[2] < 0.5 then
        local a, b, c, d = test[1]:match("^([%d%.]+) ([%d%.]+) (%-?[%d%.]+) (%d)$")
        if a then th, br, st, hb = tonumber(a), tonumber(b), tonumber(c), tonumber(d) end
    end
    return th, br, st, hb
end
-- Doors and panels while the guest simulates. The host's door stream posed them kinematic (car.lua skips that while ga.mine)
-- with their hinge to the chassis still on: a kinematic hinged body pinned the chassis (guestdrive stood still at full throttle),
-- and breaking the hinge instead made an opened door a free body that fell off and came back as a part (duplicate door, owner
-- 2026-11-12). Now a hinged door simulates on its hinge as on the host's own car, a shut one stays as the game's shut leaves it
-- (no hinge, kinematic), and no hinge on the guest's copy breaks by force: breaks are the host's (its state removes the part).
local doorsAt = 0
local function doorsPhysical(c)
    if os.clock() - doorsAt < 0.25 then return end
    doorsAt = os.clock()
    local att = {}
    pcall(function() c:GetAttachedActors(att, true) end)
    for _, e in ipairs(att) do
        pcall(function()
            local part = e:get()
            if not valid(part) then return end
            local cls = part:GetClass():GetFName():ToString()
            if cls ~= "BP_CarPart_Door_Base_C" and cls ~= "BP_Panel_Base_C" then return end
            -- Only SLOT_Hood is a hinged panel; bolted side panels/fenders (FL/FR/RL/RR) have an unconstrained
            -- PhysicsConstraint and fall straight onto the floor if SetSimulatePhysics(true) is called on them!
            if cls == "BP_Panel_Base_C" then
                local slot = valid(part.RootComponent) and valid(part.RootComponent.AttachParent)
                    and part.RootComponent.AttachParent:GetFName():ToString() or ""
                if slot ~= "SLOT_Hood" then return end
            end
            local k, m = part.PhysicsConstraint, part.MainMesh
            if valid(k) then
                k:SetLinearBreakable(false, 0)
                k:SetAngularBreakable(false, 0)
            end
            if valid(m) then
                m:SetCollisionResponseToChannel(2, 0) -- ECC_Pawn: never push or snag seated/nearby players
                if valid(k) and not k:IsBroken() and not m:IsSimulatingPhysics(NONE) then m:SetSimulatePhysics(true) end
            end
        end)
    end
end
-- Other players' bodies (including the host seated as passenger): on the host a seated passenger has collision off,
-- but its replicated pawn on the guest kept its capsule/mesh/physics interaction and collided with the simulating car,
-- doors, and interior (launching the car into the air). Disable chassis channel + actor-vs-actor move collision +
-- physics interaction on all other pawns, and disable actor collision completely while another player is seated inside c.
local ignored = {} -- char full name -> { chLease, capLease, movLease, carLease, channel, response, physInt, colOff }
RegisterLoadMapPreHook(function() ignored = {} end)
local function ignoreOthers(c, me, on)
    if not on then
        for key, e in pairs(ignored) do
            local ch = common.resolve(e.chLease)
            local cap = common.resolve(e.capLease)
            local mov = common.resolve(e.movLease)
            local cc = common.resolve(e.carLease)
            if cap then
                pcall(function() cap:SetCollisionResponseToChannel(e.channel, e.response) end)
                if cc then pcall(function() cap:IgnoreActorWhenMoving(cc, false) end) end
            end
            if cc and ch then pcall(function() cc.Chassis:IgnoreActorWhenMoving(ch, false) end) end
            if mov and e.physInt ~= nil then pcall(function() mov.bEnablePhysicsInteraction = e.physInt end) end
            if ch and e.colOff then pcall(function() ch:SetActorEnableCollision(true) end) end
            ignored[key] = nil
        end
        return
    end
    local channel = c.Chassis:GetCollisionObjectType()
    local carActors, att = { c }, {}
    pcall(function() c:GetAttachedActors(att, true) end)
    for _, x in ipairs(att) do
        local a = x:get()
        if valid(a) then carActors[#carActors + 1] = a end
    end
    local seenNow = {}
    for _, ch in ipairs(FindAllOf("BaseCharacter") or {}) do
        if valid(ch) and not same(ch, me) and valid(ch.CapsuleComponent) then
            local cap, mov = ch.CapsuleComponent, ch.CharacterMovement
            local key = ch:GetFullName()
            seenNow[key] = true
            local e = ignored[key]
            if not e then
                e = {
                    chLease = common.lease(ch),
                    capLease = common.lease(cap),
                    movLease = valid(mov) and common.lease(mov) or nil,
                    carLease = common.lease(c),
                    channel = channel,
                    response = cap:GetCollisionResponseToChannel(channel),
                    physInt = valid(mov) and mov.bEnablePhysicsInteraction or nil,
                    colOff = false,
                    attCount = 0,
                }
                ignored[key] = e
                pcall(function() cap:SetCollisionResponseToChannel(channel, 0) end)
                if valid(mov) then pcall(function() mov.bEnablePhysicsInteraction = false end) end
            end
            if e.attCount ~= #carActors then
                e.attCount = #carActors
                for i = 1, #carActors do pcall(function() cap:IgnoreActorWhenMoving(carActors[i], true) end) end
                pcall(function() c.Chassis:IgnoreActorWhenMoving(ch, true) end)
            end
            local isSeated = same(ch:GetAttachParentActor(), c)
            if isSeated and not e.colOff then
                pcall(function() ch:SetActorEnableCollision(false) end)
                e.colOff = true
            elseif not isSeated and e.colOff then
                pcall(function() ch:SetActorEnableCollision(true) end)
                e.colOff = false
            end
        end
    end
    for key, e in pairs(ignored) do
        if not seenNow[key] then
            local ch = common.resolve(e.chLease)
            if ch and e.colOff then pcall(function() ch:SetActorEnableCollision(true) end) end
            ignored[key] = nil
        end
    end
end
LoopInGameThreadWithDelay(16, function()
    if common.netMode() ~= "client" then ga.mine = false; return end
    local ok, err = pcall(function()
        local c, pc = car.theCar(false), localPC()
        local me = pc and pc.Pawn
        local seated = c ~= nil and car.driverConfirmed() and atWheel(me, c)
        if not seated then blocked, seatedAt = false, nil else seatedAt = seatedAt or os.clock() end
        -- Enable client-side zero-latency driving once seated for 0.25 s.
        -- In the garage, only take physics while ignition is ON and gear is in Drive (so parked wrenching/part removal stays on the host!).
        local cm = car.carManager and car.carManager()
        local garageOk = not inGarage() or (valid(cm) and cm.CarIgnitionState == 2 and cm.MyCarGearBox == 0)
        local want = not M.off and not blocked and net.hostSupports("guest-auth") and seated and (ga.mine or os.clock() - seatedAt > 0.25)
            and garageOk
        if want and not ga.mine then
            local m = ga.motion()
            ga.mine, yaw = true, c:K2_GetActorRotation().Yaw
            probe = { at = os.clock(), p = c:K2_GetActorLocation(), r = c:K2_GetActorRotation(), drove = false }
            -- before the chassis simulates: a kinematic hinged door pins it, the other player's capsule throws it
            if os.getenv("PT_MUTATE") ~= "guestauthdoors" then doorsAt = 0; doorsPhysical(c) end
            if os.getenv("PT_MUTATE") ~= "guestauthbodies" then pcall(ignoreOthers, c, me, true) end
            car.unfollow(c, m and m.v, true)
            if PTNative_WheelMotionReset then PTNative_WheelMotionReset(net.worldToken() or "") end
            log("PT|guestauth guest simulates the car it drives")
        elseif not want and ga.mine then
            ga.mine, ga.axis = false, nil
            ga.reset()
            if PTNative_WheelMotionReset then PTNative_WheelMotionReset(net.worldToken() or "") end
            if c then car.follow(c) end
            log("PT|guestauth guest left the wheel: following the host's car again")
        end
        if not ga.mine then return end
        if not hooked then
            -- the guest's own controller tick resets the car's throttle with its (on foot) axes, as on the host (car.lua thr)
            hooked = pcall(RegisterHook, "/Game/Systems/Controller/BP_Controller_PlayerCar.BP_Controller_PlayerCar_C:Input Car Throttle Brake", function()
                local cc = ga.mine and ga.axis and car.theCar(false)
                if cc then pcall(function() cc:AccelerateBrake(ga.axis) end) end
            end)
        end
        -- the car's own input events, as a seated player's axes call them every frame (car.lua: they smooth throttle and steering)
        local th, br, st, hb = keys(pc)
        if probe and (th > 0.05 or br > 0.05) then probe.drove = true end
        ga.axis = th - br
        c:AccelerateBrake(th - br)
        c:SteerLeftRight(st)
        c:Handbrake(hb)
        -- the guest looks where it looked, turned with the car (skip when native car-local FirstPersonCamera is active)
        local y = c:K2_GetActorRotation().Yaw
        local turn = (y - yaw + 180) % 360 - 180
        yaw = y
        if math.abs(turn) > 0.0001 then
            local view = pc:GetControlRotation()
            pc:SetControlRotation({ Pitch = view.Pitch, Yaw = view.Yaw + turn, Roll = view.Roll })
        end
    end)
    if not ok then log("PT|error guestauth guest %s", tostring(err)) end
end)
local othersAt, gaRpcAt, gaBinAt = 0, 0, 0
LoopInGameThreadWithDelay(16, function()
    if not ga.mine or common.netMode() ~= "client" then
        if next(ignored) then pcall(ignoreOthers, nil, nil, false) end
        return
    end
    local c = car.theCar(false)
    if not c then return end
    if os.getenv("PT_MUTATE") ~= "guestauthdoors" then doorsPhysical(c) end
    if os.getenv("PT_MUTATE") ~= "guestauthbodies" and os.clock() - othersAt > 0.1 then
        othersAt = os.clock()
        pcall(ignoreOthers, c, localPC() and localPC().Pawn, true)
    end
    local p, r, v = c:K2_GetActorLocation(), c:K2_GetActorRotation(), c:GetVelocity()
    if probe then
        local moved = math.sqrt((p.X - probe.p.X) ^ 2 + (p.Y - probe.p.Y) ^ 2 + (p.Z - probe.p.Z) ^ 2)
        local dz = math.abs(p.Z - probe.p.Z)
        local tilt = math.max(math.abs(r.Pitch - probe.r.Pitch), math.abs((r.Roll - probe.r.Roll + 180) % 360 - 180))
        if tilt > 15 or dz > 100 or (not probe.drove and moved > 80) or os.getenv("PT_MUTATE") == "guestauthunstable" then
            probe, blocked, ga.mine, ga.axis = nil, true, false, nil
            car.follow(c)
            log("PT|guestauth unstable start (moved %.0f uu, dz %.0f, tilt %.0f deg): the host keeps simulating", moved, dz, tilt)
            return
        end
        if os.clock() - probe.at < 0.20 then return end
        probe = nil
        log("PT|guestauth guest car steady: streaming to the host")
    end
    local nowT = os.clock()
    local binInterval = 0.015
    if PTNative_TunnelRtt then
        local _, avg, jitter = PTNative_TunnelRtt()
        if (avg or 0) > 160 or (jitter or 0) > 45 then binInterval = 0.048
        elseif (avg or 0) > 100 or (jitter or 0) > 25 then binInterval = 0.030 end
    end
    local binSent = false
    if nowT - gaBinAt >= binInterval then
        binSent = PTNative_CarMotionSend and net.hostSupports("car-motion-bin")
            and os.getenv("PT_MUTATE") ~= "nodgramlane" and os.getenv("PT_MUTATE") ~= "nobincarmotion"
            and PTNative_CarMotionSend(net.worldToken(), p.X, p.Y, p.Z, r.Pitch, r.Yaw, r.Roll, v.X, v.Y, v.Z)
        if binSent then gaBinAt = nowT end
    end
    -- When binary datagrams carry the 60 Hz pose stream, keep a lightweight 4 Hz RPC heartbeat for seat ownership & fallback.
    if (not PTNative_CarMotionSend or not net.hostSupports("car-motion-bin")) and nowT - gaRpcAt >= 0.033
        or nowT - gaRpcAt >= 0.25 then
        gaRpcAt = nowT
        local qpcT = PTNative_QpcNow and PTNative_QpcNow() or nowT
        net.toHost("g.guestauth.car", string.format("%s|%.6f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f", net.worldToken(), qpcT,
            p.X, p.Y, p.Z, r.Pitch, r.Yaw, r.Roll, v.X, v.Y, v.Z))
    end
end)

-- host --------------------------------------------------------------------------------------------------------------------
local cm = function() return common.first("BP_CarManager_C") end
net.on("g.guestauth.car", function(pc, data)
    if MUT or common.netMode() ~= "listen" or not net.peerSupports(pc, "guest-auth") then return end
    local c, m = car.theCar(true), cm()
    -- only the guest at the wheel while the host is not driving (car.lua seats the host's driver-door entry at the wheel)
    if not (c and m and car.hs(m) == 0 and car.isGuestDriver(pc.Pawn) and atWheel(pc.Pawn, c)) then return end
    if ga.host and ga.pc ~= pc:GetAddress() then return end
    -- When the 30 Hz unreliable binary stream is actively delivering fresh frames, do not push the 4 Hz RPC heartbeat
    -- into C++ CarMotionEngine (avoiding out-of-order/mixed-latency samples).
    local binAge = PTNative_CarMotionLastRx and (PTNative_CarMotionLastRx()) or nil
    local skipNative = ga.host and binAge ~= nil and binAge < 0.25
    if not ga.take(data, skipNative) and not skipNative then return end
    if not ga.host and PTNative_WheelMotionReset then PTNative_WheelMotionReset(net.worldToken() or "") end
    ga.host, ga.at, ga.pc = true, os.clock(), pc:GetAddress() -- host: the follower reads the guest's samples
    car.follow(c)
end)
local followedLogged = false
LoopInGameThreadWithDelay(16, function()
    if not ga.host then followedLogged = false; return end
    local ok, err = pcall(function()
        local c, m = car.theCar(true), cm()
        local driver
        for _, g in ipairs(net.guests()) do if g:GetAddress() == ga.pc then driver = g end end
        if not followedLogged then followedLogged = true; log("PT|guestauth host follows the guest's car") end
        local binAge, bvx, bvy, bvz
        if PTNative_CarMotionLastRx then binAge, bvx, bvy, bvz = PTNative_CarMotionLastRx() end
        if binAge and binAge < TIMEOUT then ga.at = os.clock() - binAge end
        local why = common.netMode() ~= "listen" and "not hosting" or not c and "no car" or not driver and "guest gone"
            or (m and inGarage() and (m.CarIgnitionState ~= 2 or m.MyCarGearBox ~= 0)) and "parked"
            or os.clock() - ga.at > TIMEOUT and "no sample for 1 s" or (m and car.hs(m) ~= 0) and "host drives"
            or not car.isGuestDriver(driver.Pawn) and "driver changed"
            or not atWheel(driver.Pawn, c) and "guest left the wheel"
        if not why then return end
        local s = ga.motion()
        local hv = (binAge and binAge < TIMEOUT) and { X = bvx, Y = bvy, Z = bvz } or (s and s.v)
        ga.host, ga.pc = false, nil
        ga.reset()
        if PTNative_WheelMotionReset then PTNative_WheelMotionReset(net.worldToken() or "") end
        if c then car.unfollow(c, hv) end
        log("PT|guestauth host simulates the car again (%s) v=%s", why, hv and string.format("%.0f,%.0f,%.0f", hv.X, hv.Y, hv.Z) or "-")
    end)
    if not ok then ga.host = false; log("PT|error guestauth host %s", tostring(err)) end
end)

return M
