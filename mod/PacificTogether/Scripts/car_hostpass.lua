-- Host as passenger: entering/exiting through the passenger door, reverse-entry exit glide,
-- camera alignment, and seating maintenance. Extracted from car.lua to stay well under Lua's 200-local limit.
return function(ctx)
    local common, net, M, ov, log = ctx.common, ctx.net, ctx.M, ctx.ov, ctx.log
    local valid, same, vec, dist, kml, first = ctx.valid, ctx.same, ctx.vec, ctx.dist, ctx.kml, ctx.first
    local localPC, theCar, carManager, toLocal, toWorld = ctx.localPC, ctx.theCar, ctx.carManager, ctx.toLocal, ctx.toWorld
    local doorParts, DOOR, NONE, SPOTS, GLIDE_OUT = ctx.doorParts, ctx.DOOR, ctx.NONE, ctx.SPOTS, ctx.GLIDE_OUT
    local guestChar, seated, glides, gliding, noGlide = ctx.guestChar, ctx.seated, ctx.glides, ctx.gliding, ctx.noGlide
    local glideFlags, glideIn, doorPoint, passengerSide = ctx.glideFlags, ctx.glideIn, ctx.doorPoint, ctx.passengerSide
    local nativePassenger, sitPose, setHoodBlend, muteKick = ctx.nativePassenger, ctx.sitPose, ctx.setHoodBlend, ctx.muteKick
    local swingFor, ignoreCarCollision, restoreCarCollisionWhenClear = ctx.swingFor, ctx.ignoreCarCollision, ctx.restoreCarCollisionWhenClear
    local protectCarDoors, hookTick, seat = ctx.protectCarDoors, ctx.hookTick, ctx.seat
    local getHostRiding, setHostRiding, setCtlWanted = ctx.getHostRiding, ctx.setHostRiding, ctx.setCtlWanted
    local isAimed, getDriverGuest, isTickHooked = ctx.isAimed, ctx.getDriverGuest, ctx.isTickHooked
    local beginPassengerView, endPassengerView, updatePassengerView = ctx.beginPassengerView, ctx.endPassengerView, ctx.updatePassengerView

    local hostE = false
    common.onKey("E", function()
        if common.netMode() == "listen" then
            hostE = true
            if getHostRiding() then setCtlWanted() end
        end
    end)

    local function onCar(a, car)
        for _ = 1, 3 do
            if not valid(a) then return nil end
            local cls = a:GetClass():GetFName():ToString()
            if (cls == DOOR or cls:find("Door", 1, true)) and same(a:GetAttachParentActor(), car) then return a end
            a = a:GetAttachParentActor()
        end
        return nil
    end

    local function hostSitPct(me, v) pcall(function() me.PercentInCar = v end) end

    local function hostStand(me, car)
        setHostRiding(false)
        muteKick(false)
        local pc = localPC()
        local seatAt = toLocal(car, me:K2_GetActorLocation())
        local door = doorParts(car).SLOT_FrontRightDoor
        if valid(door) then
            M.localDoorAction = true
            pcall(function()
                if valid(door.MainMesh) and not door.MainMesh:IsSimulatingPhysics(FName("None")) then door:AttemptOpen() end
            end)
            M.localDoorAction = false
            swingFor(4)
        end
        local out
        local okN, tr, failed = pcall(nativePassenger.exit, car, kml())
        if okN and tr and tr.Translation and not failed then
            local t, c = tr.Translation, car:K2_GetActorLocation()
            if (t.X - c.X) ^ 2 + (t.Y - c.Y) ^ 2 < 600 ^ 2 then out = vec(t.X, t.Y, t.Z + 2) end
        end
        if not out then
            pcall(function()
                local o, f = {}, {}
                car:LocateSafeExitPoint(o, f)
                local t, c = o.Translation, car:K2_GetActorLocation()
                if t and not f.Failed_UsingSafetyTrace and (t.X - c.X) ^ 2 + (t.Y - c.Y) ^ 2 < 600 ^ 2 then out = vec(t.X, t.Y, t.Z + 2) end
            end)
            if out then out = passengerSide(car, out) end
        end
        if not out then
            local p, r = car:K2_GetActorLocation(), car:GetActorRightVector()
            out = vec(p.X + r.X * 220, p.Y + r.Y * 220, p.Z + 60)
        end
        local rel = toLocal(car, out)
        local function placed()
            if not valid(me) then return end
            glideFlags(me, false)
            local at = valid(car) and toWorld(car, rel) or out
            if dist(me:K2_GetActorLocation(), at) > 20 then me:K2_SetActorLocation(at, false, {}, true) end
            if endPassengerView then endPassengerView(me, 0) end
            hostSitPct(me, 0)
            setHoodBlend(me, 0)
            sitPose(me, false)
            ignoreCarCollision(me, car, true)
            pcall(function()
                me:SetActorEnableCollision(true)
                me.CharacterMovement:StopMovementImmediately()
                me.CharacterMovement:SetComponentTickEnabled(true)
                me.CharacterMovement:SetMovementMode(1, 0)
            end)
            local lpc = localPC()
            if lpc then
                pcall(function() lpc:ResetIgnoreInputFlags(); lpc:SetIgnoreLookInput(false); lpc:SetIgnoreMoveInput(false) end)
                pcall(function() me:EnableInput(lpc) end)
            end
            restoreCarCollisionWhenClear(me, car)
            if valid(door) then
                common.defer(250, function()
                    M.localDoorAction = true
                    pcall(function() if valid(door) then door:AttemptShut(); swingFor(3) end end)
                    M.localDoorAction = false
                end)
            end
            log("PT|car host left the passenger seat")
        end
        if not noGlide() then
            local camLoc, camRot
            if pc and valid(pc.PlayerCameraManager) then
                pcall(function()
                    camLoc = pc.PlayerCameraManager:GetCameraLocation()
                    camRot = pc.PlayerCameraManager:GetCameraRotation()
                end)
            end
            pcall(function() me:K2_DetachFromActor(1, 1, 1) end)
            sitPose(me, false)
            local startLocal = seatAt
            if camLoc and valid(me.FP_Camera) then
                pcall(function()
                    local actorLoc = me:K2_GetActorLocation()
                    local fpLoc = me.FP_Camera:K2_GetComponentLocation()
                    local aligned = vec(camLoc.X + (actorLoc.X - fpLoc.X), camLoc.Y + (actorLoc.Y - fpLoc.Y), camLoc.Z + (actorLoc.Z - fpLoc.Z))
                    me:K2_SetActorLocation(aligned, false, {}, true)
                    startLocal = toLocal(car, aligned)
                end)
            end
            if endPassengerView then endPassengerView(me, 0) end
            if pc and camRot then pcall(function() pc:SetControlRotation({ Pitch = camRot.Pitch, Yaw = camRot.Yaw, Roll = 0 }) end) end
            local mid = doorPoint(car, rel) or rel
            glideFlags(me, true)
            ignoreCarCollision(me, car, true)
            protectCarDoors(car)
            local okp, profile = pcall(nativePassenger.timeline, me, true)
            glides[me:GetFullName()] = {
                a = me, car = car, actorLease = common.lease(me), carLease = common.lease(car),
                t0 = os.clock(), times = GLIDE_OUT,
                yaw0 = camRot and camRot.Yaw or me:K2_GetActorRotation().Yaw,
                pitch0 = camRot and (((camRot.Pitch + 180) % 360) - 180) or 0,
                yaw1 = car:K2_GetActorRotation().Yaw + (rel.Y >= 0 and 90 or -90),
                localCam = true, entering = false, reverse = true, profile = okp and profile or nil, events = {},
                pts = { rel, vec(mid.X, mid.Y, mid.Z - 75), startLocal }, after = placed,
            }
        else
            pcall(function() me:K2_DetachFromActor(1, 1, 1) end)
            placed()
        end
    end

    local function hostSit(me, car)
        setHostRiding(true)
        muteKick(true)
        hookTick(car)
        ignoreCarCollision(me, car, true)
        protectCarDoors(car)
        local door = doorParts(car).SLOT_FrontRightDoor
        if valid(door) then
            M.localDoorAction = true
            pcall(function()
                if valid(door.MainMesh) and not door.MainMesh:IsSimulatingPhysics(FName("None")) then door:AttemptOpen() end
            end)
            M.localDoorAction = false
            swingFor(4)
        end
        glideIn(me, car, SPOTS.P, function()
            if not (valid(me) and valid(car)) then setHostRiding(false); muteKick(false); return end
            glideFlags(me, false)
            local r = car:K2_GetActorRotation()
            me:K2_SetActorLocationAndRotation(toWorld(car, SPOTS.P), { Pitch = 0, Yaw = r.Yaw, Roll = 0 }, false, {}, true)
            me:K2_AttachToActor(car, NONE, 1, 1, 1, false)
            sitPose(me, true)
            hostSitPct(me, 1)
            setHoodBlend(me, 1)
            local pc = localPC()
            if pc then pcall(function() pc:SetIgnoreLookInput(false) end) end
            if beginPassengerView and not M.passengerView then beginPassengerView(me, car, 0.25, SPOTS.P) end
            if valid(door) then
                common.defer(300, function()
                    M.localDoorAction = true
                    pcall(function() if valid(door) then door:AttemptShut(); swingFor(3) end end)
                    M.localDoorAction = false
                end)
            end
            log("PT|car host seated as passenger")
        end, door)
    end

    local function hostTryEnterPassenger(me, car, cm)
        if getHostRiding() or valid(me:GetAttachParentActor()) or gliding(me) or M.hs(cm) ~= 0 then return false end
        if dist(me:K2_GetActorLocation(), car:K2_GetActorLocation()) >= 400 then return false end
        local fits = true
        for _, gpc in ipairs(net.guests()) do
            local g = guestChar(gpc)
            if g and same(g:GetAttachParentActor(), car) and seated[g:GetFullName()] == "P" then
                local to = getDriverGuest() and SPOTS.free(g, "R") or "D"
                if to and to ~= "P" then seat(g, car, to) else fits = false end
            end
        end
        if fits then hostSit(me, car) else ov.post("The car is full", "warn", "car.full") end
        return true
    end

    M.onHostDoorOpen = function(self)
        if common.netMode() ~= "listen" or os.getenv("PT_MUTATE") == "noguestdrive" then return end
        pcall(function()
            local part, car, cm, pc = self:get(), theCar(true), carManager(), localPC()
            local me = pc and pc.Pawn
            if not (valid(part) and car and cm and valid(me) and same(part:GetAttachParentActor(), car)) then return end
            local slot = part.RootComponent.AttachParent:GetFName():ToString()
            if slot ~= "SLOT_FrontRightDoor" or gliding(me) then return end
            hostE = false
            if getHostRiding() then
                hostStand(me, car)
            else
                hostTryEnterPassenger(me, car, cm)
            end
        end)
    end

    LoopInGameThreadWithDelay(16, function()
        if common.netMode() ~= "listen" then hostE = false; return end
        local pressed = hostE
        hostE = false
        if not (pressed or getHostRiding()) or os.getenv("PT_MUTATE") == "noguestdrive" then return end
        local ok, err = pcall(function()
            local pc, car, cm = localPC(), theCar(true), carManager()
            local me = pc and pc.Pawn
            if not (valid(me) and car and cm) then return end
            local attached = same(me:GetAttachParentActor(), car)
            local hr = getHostRiding()
            if hr and M.passengerView and updatePassengerView and not isTickHooked() then updatePassengerView() end
            if hr and M.hs(cm) ~= 0 then setHostRiding(false); muteKick(false); if endPassengerView then endPassengerView(me, 0) end; hr = false end
            if hr and not attached and not gliding(me) then setHostRiding(false); muteKick(false); hostSitPct(me, 0); if endPassengerView then endPassengerView(me, 0) end; hr = false end
            if hr and attached and car.Chassis then
                if dist(toLocal(car, me:K2_GetActorLocation()), SPOTS.P) > 5 then me:K2_SetActorRelativeLocation(SPOTS.P, false, {}, true) end
            end
            if not pressed or gliding(me) then return end
            local hm = first("BP_HighlightManager_C")
            local h = hm and hm.CurrentHighlight
            local owner = valid(h) and h:GetOwner() or nil
            local doorActor = owner and onCar(owner, car) or nil
            local side = doorActor and toLocal(car, doorActor:K2_GetActorLocation()) or nil
            if hr and (attached or M.passengerView) and not isAimed() and (not valid(h) or (side and side.Y > 30)) then
                hostStand(me, car)
            elseif side and side.Y > 30 and side.X > -80 then
                hostTryEnterPassenger(me, car, cm)
            end
        end)
        if not ok then log("PT|error car host passenger %s", tostring(err)) end
    end)
end
