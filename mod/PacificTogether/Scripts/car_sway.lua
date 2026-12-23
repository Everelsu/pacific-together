-- Dedicated native seat CameraComponents on BP_PlayerCarNew (PT_PassengerCam, PT_RearLeftCam) +
-- driver FirstPersonCamera view, regression sway spring, and experimental physical-car proxy.
-- Extracted from car.lua to keep car.lua modular and below Lua's 200-local limit.
return function(ctx)
    local common, net, M, log = ctx.common, ctx.net, ctx.M, ctx.log
    local valid, same, vec, kml, toLocal, localPC, theCar = ctx.valid, ctx.same, ctx.vec, ctx.kml, ctx.toLocal, ctx.localPC, ctx.theCar
    local SPOTS, LOOK = ctx.SPOTS, ctx.LOOK

    local updatePassengerView, beginPassengerView, endPassengerView
    local seatCams = {} -- carAddr -> { P = lease, R = lease }
    local CAM_CLS = nil
    local function camClass()
        if not valid(CAM_CLS) then CAM_CLS = StaticFindObject("/Script/Engine.CameraComponent") end
        return CAM_CLS
    end

    -- Spawn or reuse a dedicated native UCameraComponent attached to the exact same parent as car.FirstPersonCamera,
    -- so the driver's FirstPersonCamera is never moved or disturbed when someone uses the passenger/rear seat!
    local function getOrCreateSeatCam(car, seatKey, targetLoc, driverCam)
        if seatKey == "D" then return driverCam, false end
        local addr = car:GetAddress()
        seatCams[addr] = seatCams[addr] or {}
        local existing = seatCams[addr][seatKey] and common.resolve(seatCams[addr][seatKey]) or nil
        if valid(existing) then
            pcall(function()
                existing:K2_SetRelativeLocation(targetLoc, false, {}, true)
                existing:SetFieldOfView(driverCam.FieldOfView)
            end)
            return existing, true
        end
        local cls = camClass()
        if not valid(cls) then return driverCam, false end
        local ok, cam = pcall(function()
            local xf = {
                Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
                Translation = targetLoc,
                Scale3D = { X = 1, Y = 1, Z = 1 },
            }
            local c = car:AddComponentByClass(cls, false, xf, false)
            if not valid(c) then return nil end
            local parent = driverCam:GetAttachParent()
            if valid(parent) then
                c:K2_AttachToComponent(parent, FName("None"), 0, 0, 0, false)
            end
            c:K2_SetRelativeLocation(targetLoc, false, {}, true)
            c:K2_SetRelativeRotation({ Pitch = 0, Yaw = 0, Roll = 0 }, false, {}, true)
            c:SetFieldOfView(driverCam.FieldOfView)
            c.bUsePawnControlRotation = false
            c:SetActive(false, false)
            return c
        end)
        if ok and valid(cam) then
            seatCams[addr][seatKey] = common.lease(cam)
            log("PT|car created dedicated native %s seat camera", seatKey)
            return cam, true
        end
        return driverCam, false
    end

    updatePassengerView = function()
        local v = M.passengerView
        if not v then return end
        local car, pc = common.resolve(v.car), localPC()
        local char = common.resolve(v.char)
        if not (car and pc and char and same(pc.Pawn, char)) then endPassengerView(); return end
        if pc.bShowMouseCursor then return end -- do not swing the cabin camera while inventory/map cursor is open
        local r = pc:GetControlRotation()
        local function clamp(a, lo, hi) return math.max(lo, math.min(hi, (a + 180) % 360 - 180)) end
        local nowT = os.clock()
        local dt = v.lastT and math.min(0.1, math.max(0.001, nowT - v.lastT)) or 0.016
        v.lastT = nowT
        local ok, err = pcall(function()
            local minP, maxP = -65, 65
            local minY, maxY = -125, 125
            if car.CameraPitchMinMaxAngles then minP, maxP = car.CameraPitchMinMaxAngles.X, car.CameraPitchMinMaxAngles.Y end
            if car.CameraYawMinMaxAngles then minY, maxY = car.CameraYawMinMaxAngles.X, car.CameraYawMinMaxAngles.Y end
            -- ControlRotation is in world space when Pawn is PDP_MainCharacter; carry car yaw turn smoothly into ControlRotation
            local carYaw = car:K2_GetActorRotation().Yaw
            if v.lastCarYaw then
                local dYaw = ((carYaw - v.lastCarYaw + 180) % 360) - 180
                if math.abs(dYaw) > 0.0001 then
                    r = { Pitch = r.Pitch, Yaw = r.Yaw + dYaw, Roll = r.Roll }
                    pc:SetControlRotation(r)
                end
            end
            v.lastCarYaw = carYaw
            local localLook = kml():InverseTransformRotation(car:GetTransform(), r)
            local target = {
                Pitch = clamp(localLook.Pitch, minP, maxP),
                Yaw = clamp(localLook.Yaw, minY, maxY),
                Roll = 0,
            }
            local speed = (type(car.CameraControllerRotationSpeed) == "number" and car.CameraControllerRotationSpeed > 0)
                and car.CameraControllerRotationSpeed or 18
            local cur = v.curRot or target
            local nextRot = kml():RInterpTo(cur, target, dt, speed)
            nextRot.Roll = 0
            v.curRot = nextRot
            local activeCam = (v.cam and common.resolve(v.cam)) or car.FirstPersonCamera
            if valid(activeCam) then
                -- Keep FOV synced with user's car camera FOV setting
                if v.dedicated and valid(car.FirstPersonCamera) then
                    activeCam:SetFieldOfView(car.FirstPersonCamera.FieldOfView)
                else
                    car.CameraControllerRotation_Target = target
                    car.CameraControllerRotation_Current = nextRot
                end
                activeCam:K2_SetRelativeRotation(nextRot, false, {}, false)
            end
        end)
        if not ok and not v.errLogged then
            v.errLogged = true
            log("PT|error car passengerView %s", tostring(err))
        end
    end

    beginPassengerView = function(char, car, blend, seatOff)
        if not LOOK or os.getenv("PT_MUTATE") == "nonativecam" then return end
        local pc = localPC()
        if not (pc and valid(char) and valid(car) and same(pc.Pawn, char)) then return end
        local ok, driverCam = pcall(function() return car.FirstPersonCamera end)
        if not (ok and valid(driverCam)) then return end
        local existing = M.passengerView
        local baseLoc = existing and existing.location or vec(driverCam.RelativeLocation.X, driverCam.RelativeLocation.Y, driverCam.RelativeLocation.Z)
        local base = toLocal(car, car.Socket_Camera:K2_GetComponentLocation())
        local off = seatOff or toLocal(car, char:K2_GetActorLocation())
        local seatKey, targetLoc
        if off.Y >= 0 then
            seatKey = "P"
            targetLoc = vec(baseLoc.X, baseLoc.Y - 2 * base.Y, baseLoc.Z)
        elseif off.X <= 0 then
            seatKey = "R"
            targetLoc = vec(baseLoc.X + (SPOTS.R.X - SPOTS.D.X), baseLoc.Y, baseLoc.Z)
        else
            seatKey = "D"
            targetLoc = vec(baseLoc.X, baseLoc.Y, baseLoc.Z)
        end

        -- Deactivate any previously active seat camera before switching
        if existing and existing.cam then
            local prevCam = common.resolve(existing.cam)
            if valid(prevCam) and existing.dedicated then pcall(function() prevCam:SetActive(false, false) end) end
        end

        local activeCam, dedicated = getOrCreateSeatCam(car, seatKey, targetLoc, driverCam)
        if dedicated then
            pcall(function() driverCam:SetActive(false, false) end)
            pcall(function() activeCam:SetActive(true, false) end)
        else
            driverCam:K2_SetRelativeLocation(targetLoc, false, {}, true)
            pcall(function() driverCam:SetActive(true, false) end)
        end

        M.passengerView = {
            char = common.lease(char),
            car = common.lease(car),
            cam = common.lease(activeCam),
            dedicated = dedicated,
            seatKey = seatKey,
            location = baseLoc,
            curRot = nil,
            lastT = os.clock(),
            lastCarYaw = car:K2_GetActorRotation().Yaw,
        }
        if not existing then
            local carRot = car:K2_GetActorRotation()
            local lookWorld = pc.PlayerCameraManager:GetCameraRotation()
            local lookLocal = kml():InverseTransformRotation(car:GetTransform(), lookWorld)
            M.passengerView.curRot = { Pitch = lookLocal.Pitch, Yaw = lookLocal.Yaw, Roll = 0 }
            pc:SetIgnoreLookInput(false)
            pc:SetControlRotation({ Pitch = lookWorld.Pitch, Yaw = lookWorld.Yaw, Roll = 0 })
            pcall(function()
                if not dedicated then
                    car.CameraControllerRotation_Current = { Pitch = lookLocal.Pitch, Yaw = lookLocal.Yaw, Roll = 0 }
                    car["Car Actor Rotation Current"] = carRot
                end
                activeCam:K2_SetRelativeRotation({ Pitch = lookLocal.Pitch, Yaw = lookLocal.Yaw, Roll = 0 }, false, {}, true)
            end)
            updatePassengerView()
            pc:SetViewTargetWithBlend(car, blend or 0.35, 4, 2, false)
        end
    end

    endPassengerView = function(only, blend)
        local v = M.passengerView
        if not v then return end
        if only and not same(common.resolve(v.char), only) then return end
        M.passengerView = nil
        local pc = localPC()
        local char, car = common.resolve(v.char), common.resolve(v.car)
        if pc and char and same(pc.Pawn, char) then
            local look = pc.PlayerCameraManager:GetCameraRotation()
            pc:SetViewTargetWithBlend(char, blend or 0.65, 4, 2.0, false)
            pc:SetControlRotation({ Pitch = look.Pitch, Yaw = look.Yaw, Roll = 0 })
        end
        if car then
            -- Wait until the camera blend finishes before deactivating the seat camera and restoring driver FirstPersonCamera
            local carLease = common.lease(car)
            local camLease = v.cam
            local dedicated = v.dedicated
            local loc = v.location
            local delayMs = math.floor((blend or 0.65) * 1000) + 50
            common.defer(delayMs, function()
                if M.passengerView then return end
                local c = common.resolve(carLease)
                if c then
                    pcall(function()
                        if dedicated then
                            local sc = camLease and common.resolve(camLease)
                            if valid(sc) then sc:SetActive(false, false) end
                            if valid(c.FirstPersonCamera) then c.FirstPersonCamera:SetActive(true, false) end
                        elseif valid(c.FirstPersonCamera) then
                            local p = c.FirstPersonCamera.RelativeLocation
                            c.FirstPersonCamera:K2_SetRelativeLocation(vec(loc.X, loc.Y, p.Z), false, {}, true)
                            c.FirstPersonCamera:K2_SetRelativeRotation({ Pitch = 0, Yaw = 0, Roll = 0 }, false, {}, true)
                        end
                    end)
                end
            end)
        end
    end

    RegisterLoadMapPreHook(function()
        M.passengerView = nil
        seatCams = {}
    end)

    -- Passenger head sway (regression control under PT_MUTATE=oldpassengersway)
    local SWAY = os.getenv("PT_MUTATE") == "oldpassengersway"
    local GAIN, MAXOFF, K, C = 0.012, 10, 247, 22
    local sw = {}

    local function swayCam(me)
        if sw.camOf ~= me:GetFullName() then
            sw.cam, sw.camOf = nil, me:GetFullName()
            for _, c in ipairs(FindAllOf("CameraComponent") or {}) do
                if c:GetFName():ToString() == "FP_Camera" and same(c:GetOwner(), me) then sw.cam = c end
            end
        end
        return sw.cam
    end

    local function swayReset()
        if valid(sw.cam) and sw.off then pcall(function() sw.cam:K2_SetRelativeLocation(vec(0, 0, 0), false, {}, false) end) end
        sw.off, sw.ov, sw.p, sw.vs, sw.as, sw.t = nil, nil, nil, nil, nil, nil
    end

    local function sway(car, t)
        if not SWAY then return end
        local pc = localPC()
        local me = pc and pc.Pawn
        if not (valid(me) and same(me:GetAttachParentActor(), car)) then if sw.off then swayReset() end return end
        local cam = swayCam(me)
        if not valid(cam) then return end
        local p, dt = car:K2_GetActorLocation(), sw.t and (t - sw.t) or 0
        sw.t = t
        if not sw.p or dt <= 0 or dt > 0.1 then
            sw.p, sw.vs, sw.as = p, vec(0, 0, 0), vec(0, 0, 0)
            sw.off, sw.ov = sw.off or vec(0, 0, 0), sw.ov or vec(0, 0, 0)
            return
        end
        local v = vec((p.X - sw.p.X) / dt, (p.Y - sw.p.Y) / dt, (p.Z - sw.p.Z) / dt)
        sw.p = p
        local f = math.min(1, dt / 0.08)
        local vs = vec(sw.vs.X + (v.X - sw.vs.X) * f, sw.vs.Y + (v.Y - sw.vs.Y) * f, sw.vs.Z + (v.Z - sw.vs.Z) * f)
        local a = vec((vs.X - sw.vs.X) / dt, (vs.Y - sw.vs.Y) / dt, (vs.Z - sw.vs.Z) / dt)
        sw.vs = vs
        sw.as = vec(sw.as.X + (a.X - sw.as.X) * f, sw.as.Y + (a.Y - sw.as.Y) * f, sw.as.Z + (a.Z - sw.as.Z) * f)
        local aL = kml():InverseTransformDirection(car:GetTransform(), sw.as)
        local off, ov = sw.off, sw.ov
        local steps = math.ceil(dt * 120)
        local h = dt / steps
        for _ = 1, steps do
            for _, k in ipairs({ "X", "Y", "Z" }) do
                local target = math.max(-MAXOFF, math.min(MAXOFF, -aL[k] * GAIN))
                ov[k] = ov[k] + (K * (target - off[k]) - C * ov[k]) * h
                off[k] = math.max(-MAXOFF, math.min(MAXOFF, off[k] + ov[k] * h))
            end
        end
        local w = kml():TransformDirection(car:GetTransform(), off)
        cam:K2_SetRelativeLocation(kml():InverseTransformDirection(cam:GetAttachParent():K2_GetComponentToWorld(), w), false, {}, false)
    end

    -- Experimental proxy: the host remains authoritative; controls are presentation input on the guest.
    local proxyInput
    RegisterLoadMapPreHook(function() proxyInput = nil end)
    net.on("g.motion.physicalcar", function(_, data)
        if common.netMode() ~= "client" or not net.hostSupports("physical-car") then return end
        local epoch, th, brake, steer = data:match("^([^|]+)|([^|]+)|([^|]+)|([^|]+)$")
        th, brake, steer = tonumber(th), tonumber(brake), tonumber(steer)
        if epoch ~= net.worldToken() or not th or not brake or not steer or th ~= th or brake ~= brake or steer ~= steer
            or math.abs(th) > 1 or math.abs(brake) > 1 or math.abs(steer) > 1 then return end
        proxyInput = { th = th, brake = brake, steer = steer, at = os.clock() }
    end)

    LoopInGameThreadWithDelay(50, function()
        if common.netMode() ~= "listen" then return end
        local guests, car = net.guests(), theCar(true)
        if #guests == 0 or not car then return end
        local ok, data = pcall(function()
            local v = car.VehicleController
            return string.format("%s|%.3f|%.3f|%.3f", net.worldToken(), v.ThrottleInput, v.BrakeInput, v.SteerInput)
        end)
        if ok then
            for _, pc in ipairs(guests) do
                if net.peerSupports(pc, "physical-car") then net.toGuest(pc, "g.motion.physicalcar", data) end
            end
        end
    end)

    return {
        updatePassengerView = updatePassengerView,
        beginPassengerView = beginPassengerView,
        endPassengerView = endPassengerView,
        sway = sway,
        swayReset = swayReset,
        sw = sw,
        getProxyInput = function() return proxyInput end,
    }
end
