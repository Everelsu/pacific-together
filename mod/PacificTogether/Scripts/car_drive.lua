-- Guest driving inputs (keyboard + analog gamepad + custom InputSettings), g.car.drive RPCs,
-- host throttle hook, junction PlayerCarState lift, steering wheel mirror, and seated car hotkeys.
-- Extracted from car.lua to keep car.lua modular and well below Lua's 200-local limit.
return function(ctx)
    local common, net, M, log = ctx.common, ctx.net, ctx.M, ctx.log
    local valid, same, first, localPC = ctx.valid, ctx.same, ctx.first, ctx.localPC
    local theCar, carManager, toLocal, guestChar, probe = ctx.theCar, ctx.carManager, ctx.toLocal, ctx.guestChar, ctx.probe
    local isRiding, isHostRiding, setCtlWanted, getDriverGuest = ctx.isRiding, ctx.isHostRiding, ctx.setCtlWanted, ctx.getDriverGuest

    -- Use the game's current action mappings for a seated guest's car controls (radio, headlights, wipers, horn, abilities),
    -- including controller bindings.
    local radioActions = {
        ToggleRadio = "radio", Radio_ChannelUp = "radio_next", Radio_ChannelDown = "radio_prev",
        Radio_VolumeUp = "radio_louder", Radio_VolumeDown = "radio_quieter",
        ToggleHeadlights = "lights", ToggleWipers = "wipers", HonkHorn = "horn",
    }
    local abilityKeyBound = {}
    StaticFindObject("/Script/Engine.Default__InputSettings").ActionMappings:ForEach(function(_, wrapped)
        local binding = wrapped:get()
        local name, key = binding.ActionName:ToString(), binding.Key.KeyName:ToString()
        local action = radioActions[name]
        if action then
            common.onKey(key, function()
                if common.netMode() ~= "client" or not isRiding() then return end
                local hm = first("BP_HighlightManager_C")
                if not (hm and hm.Enabled) then return end
                net.toHost("g.car.ctl", action)
            end)
        elseif name == "Interact" and key:find("^Gamepad_") and not abilityKeyBound["interact:" .. key] then
            abilityKeyBound["interact:" .. key] = true
            common.onKey(key, function()
                local m = common.netMode()
                if (m == "client" and isRiding()) or (m == "listen" and isHostRiding()) then setCtlWanted() end
            end)
        else
            local slotNum = name:find("Ability", 1, true) and tonumber(name:match("([1-4])$"))
            if slotNum and not abilityKeyBound[key .. ":" .. slotNum] then
                abilityKeyBound[key .. ":" .. slotNum] = true
                local slotIdx = slotNum - 1
                common.onKey(key, function()
                    if common.netMode() ~= "client" or not isRiding() then return end
                    local hm = first("BP_HighlightManager_C")
                    if not (hm and hm.Enabled) then return end
                    net.toHost("g.up.press", slotIdx .. "|1")
                    common.defer(150, function()
                        if common.netMode() == "client" then net.toHost("g.up.press", slotIdx .. "|0") end
                    end)
                end)
            end
        end
    end)

    -- Keyboard + analog gamepad + custom InputSettings reader (shared with guestauth.lua).
    do
        local DEADZONE = 0.12
        local function k(name) return { KeyName = FName(name) } end
        local kb = { W = k("W"), S = k("S"), A = k("A"), D = k("D"), SpaceBar = k("SpaceBar") }
        local gp = {
            rt = k("Gamepad_RightTriggerAxis"),
            lt = k("Gamepad_LeftTriggerAxis"),
            rtBtn = k("Gamepad_RightTrigger"),
            ltBtn = k("Gamepad_LeftTrigger"),
            lx = k("Gamepad_LeftX"),
            hbFallback = k("Gamepad_FaceButton_Right"),
        }
        local extraThrottle, extraBrake, extraSteer, extraHb = {}, {}, {}, {}
        local seen = {}
        local function addUnique(list, tag, entry)
            if seen[tag] then return end
            seen[tag] = true
            list[#list + 1] = entry
        end
        local function isAnalogKey(kn)
            return kn:find("Axis", 1, true) ~= nil or kn:find("LeftX", 1, true) ~= nil or kn:find("LeftY", 1, true) ~= nil
                or kn:find("RightX", 1, true) ~= nil or kn:find("RightY", 1, true) ~= nil
        end
        pcall(function()
            local is = StaticFindObject("/Script/Engine.Default__InputSettings")
            if is and is:IsValid() then
                if is.AxisMappings then
                    is.AxisMappings:ForEach(function(_, wrapped)
                        local b = wrapped:get()
                        local low, kn, sc = b.AxisName:ToString():lower(), b.Key.KeyName:ToString(), b.Scale or 1
                        local entry = { key = k(kn), scale = sc, analog = isAnalogKey(kn) }
                        if low:find("carthrottle", 1, true) or low == "throttle" then
                            addUnique(extraThrottle, "th:" .. kn .. ":" .. tostring(sc), entry)
                        elseif low:find("carbrake", 1, true) or low == "brake" then
                            addUnique(extraBrake, "br:" .. kn .. ":" .. tostring(sc), entry)
                        elseif low:find("carsteer", 1, true) or low == "steer" then
                            addUnique(extraSteer, "st:" .. kn .. ":" .. tostring(sc), entry)
                        elseif low:find("handbrake", 1, true) or low:find("parkingbrake", 1, true) then
                            addUnique(extraHb, "hb:" .. kn, { key = k(kn) })
                        end
                    end)
                end
                if is.ActionMappings then
                    is.ActionMappings:ForEach(function(_, wrapped)
                        local b = wrapped:get()
                        local low, kn = b.ActionName:ToString():lower(), b.Key.KeyName:ToString()
                        if low:find("handbrake", 1, true) or low:find("parkingbrake", 1, true) then
                            addUnique(extraHb, "hb:" .. kn, { key = k(kn) })
                        end
                    end)
                end
            end
        end)
        local function analog(pc, ks)
            local ok, v = pcall(function() return pc:GetInputAnalogKeyState(ks) end)
            return (ok and type(v) == "number") and v or 0
        end
        local function deadzone(x)
            local ax = math.abs(x)
            if ax < DEADZONE then return 0 end
            local scaled = (ax - DEADZONE) / (1 - DEADZONE)
            return x < 0 and -scaled or scaled
        end
        local function clamp(x, lo, hi) return x < lo and lo or (x > hi and hi or x) end

        function M.readDriveInput(pc)
            local function down(ks) return pc:IsInputKeyDown(ks) and 1 or 0 end
            local th = math.max(down(kb.W), clamp(analog(pc, gp.rt), 0, 1), down(gp.rtBtn))
            local br = math.max(down(kb.S), clamp(analog(pc, gp.lt), 0, 1), down(gp.ltBtn))
            local kst = down(kb.D) - down(kb.A)
            local gst = deadzone(clamp(analog(pc, gp.lx), -1, 1))
            local st = kst ~= 0 and kst or gst
            local hb = down(kb.SpaceBar)
            for i = 1, #extraThrottle do
                local e = extraThrottle[i]
                local v = e.analog and (analog(pc, e.key) * e.scale) or (down(e.key) * e.scale)
                if v > th then th = clamp(v, 0, 1) end
            end
            for i = 1, #extraBrake do
                local e = extraBrake[i]
                local v = e.analog and (analog(pc, e.key) * e.scale) or (down(e.key) * e.scale)
                if v > br then br = clamp(v, 0, 1) end
            end
            if st == 0 then
                for i = 1, #extraSteer do
                    local e = extraSteer[i]
                    local v = e.analog and deadzone(analog(pc, e.key) * e.scale) or (down(e.key) * e.scale)
                    if math.abs(v) > math.abs(st) then st = clamp(v, -1, 1) end
                end
            end
            if hb == 0 then
                if #extraHb > 0 then
                    for i = 1, #extraHb do
                        if down(extraHb[i].key) == 1 then hb = 1; break end
                    end
                elseif down(gp.hbFallback) == 1 then
                    hb = 1
                end
            end
            return th, br, st, hb
        end
    end

    local sentDrive, sentDriveAt = "0 0 0 0", 0
    local whyAt = {}
    local function why(reason, ...)
        if os.clock() - (whyAt[reason] or -99) < 3 then return end
        whyAt[reason] = os.clock()
        log("PT|car drive " .. reason, ...)
    end

    LoopInGameThreadWithDelay(16, function()
        if common.netMode() ~= "client" or not isRiding() or os.getenv("PT_MUTATE") == "noguestdrive" then return end
        if M.ga.mine then
            if sentDrive ~= "0 0 0 0" then
                sentDrive, sentDriveAt = "0 0 0 0", os.clock()
                net.toHost("g.car.drive", "0 0 0 0")
            end
            return
        end
        local pc = localPC()
        if not pc then return end
        local ok, d = pcall(function()
            local th, br, st, hb = M.readDriveInput(pc)
            local function q(v) return math.floor(v * 20 + 0.5) * 0.05 end
            th, br, st = q(th), q(br), q(st)
            if th == 0 and br == 0 and st == 0 and hb == 0 then return "0 0 0 0" end
            local keys = (th == 0 or th == 1) and (br == 0 or br == 1) and (st == -1 or st == 0 or st == 1)
                and string.format("%d %d %d %d", th, br, st, hb)
                or string.format("%.2f %.2f %.2f %d", th, br, st, hb)
            local me, car = pc.Pawn, theCar(false)
            local y = valid(me) and car and toLocal(car, me:K2_GetActorLocation()).Y or nil
            if not y or y >= 0 then why("keys held in the passenger seat (y=%s): not sent", tostring(y)); return "0 0 0 0" end
            if pc.bShowMouseCursor then why("keys held with the mouse cursor shown: sent anyway") end
            return keys
        end)
        if not ok then why("error %s", tostring(d)); return end
        if d ~= sentDrive or (d ~= "0 0 0 0" and os.clock() - sentDriveAt > 0.06) then
            if sentDrive == "0 0 0 0" then why("keys sent %s", d) end
            sentDrive, sentDriveAt = d, os.clock()
            net.toHost("g.car.drive", d)
        end
    end)

    local guestDrive = nil
    net.on("g.car.drive", function(pc, data)
        if common.netMode() ~= "listen" or os.getenv("PT_MUTATE") == "noguestdrive" or M.ga.host then return end
        local char, car, cm = guestChar(pc), theCar(true), carManager()
        if not (char and car and cm and same(char:GetAttachParentActor(), car)) then why("from a guest not in the car: ignored"); return end
        if M.hs(cm) ~= 0 then why("ignored: the host is in the car (PlayerCarState %d)", cm.PlayerCarState); return end
        if getDriverGuest() ~= char:GetFullName() then why("ignored: the guest is not at the wheel (driver %s)", tostring(getDriverGuest())); return end
        local th, br, st, hb = data:match("^([%d%.]+) ([%d%.]+) (%-?[%d%.]+) (%d)$")
        th, br, st, hb = tonumber(th), tonumber(br), tonumber(st), tonumber(hb)
        if not (th and br and st and hb) then return end
        local function clamp(x, lo, hi) return x < lo and lo or (x > hi and hi or x) end
        th, br, st = clamp(th, 0, 1), clamp(br, 0, 1), clamp(st, -1, 1)
        if not guestDrive then
            local okb, pb = pcall(function() return car.VehicleController:GetParkingBrakeActive() end)
            log("PT|car guest drives: ignition %d gear %d parking brake %s", cm.CarIgnitionState, cm.MyCarGearBox, okb and tostring(pb) or "?")
        end
        guestDrive = { th = th, br = br, st = st, hb = hb == 1, at = os.clock() }
        pcall(function()
            if car.VehicleController then car.VehicleController:Wake() end
            car:AccelerateBrake(guestDrive.th - guestDrive.br)
            car:SteerLeftRight(guestDrive.st)
            car:Handbrake(guestDrive.hb and 1 or 0)
        end)
    end)

    local thr = { axis = nil, hooked = false }
    LoopInGameThreadWithDelay(16, function()
        if not guestDrive then thr.axis = nil; return end
        if not thr.hooked and os.getenv("PT_MUTATE") ~= "nothrottlehook" then
            thr.hooked = probe("/Game/Systems/Controller/BP_Controller_PlayerCar.BP_Controller_PlayerCar_C:Input Car Throttle Brake", function()
                local car = thr.axis and theCar(true)
                if car then pcall(function() car:AccelerateBrake(thr.axis) end) end
            end)
        end
        local car, cm = theCar(true), carManager()
        local stale = not (car and cm) or M.hs(cm) ~= 0 or common.netMode() ~= "listen" or not getDriverGuest() or M.ga.host
        local g = (stale or os.clock() - guestDrive.at > 0.5) and { th = 0, br = 0, st = 0, hb = false } or guestDrive
        thr.axis = not stale and (g.th - g.br) or nil
        if car then
            pcall(function()
                if car.VehicleController then car.VehicleController:Wake() end
                car:AccelerateBrake(g.th - g.br)
                car:SteerLeftRight(g.st)
                car:Handbrake(g.hb and 1 or 0)
            end)
        end
        if stale then guestDrive = nil; log("PT|car guest stops driving") end
    end)

    -- Junctions with a guest at the wheel: hold PlayerCarState at 1 within 4000 uu of an active exit volume.
    local function nearJunction(car)
        local l = car:K2_GetActorLocation()
        for _, j in ipairs(FindAllOf("BP_LevelTransition_EnterExit_C") or {}) do
            if j.ExitActive then
                local p = j:K2_GetActorLocation()
                if (p.X - l.X) ^ 2 + (p.Y - l.Y) ^ 2 < 4000 ^ 2 then return true end
            end
        end
    end
    LoopInGameThreadWithDelay(250, function()
        local cm, car = carManager(), theCar(true)
        if not (cm and car) then M.lift = false; return end
        local want = (guestDrive or M.ga.host) and getDriverGuest() and common.netMode() == "listen" and os.getenv("PT_MUTATE") ~= "nojunctionfix"
            and (M.lift or cm.PlayerCarState == 0) and nearJunction(car)
        if want and not M.lift then
            M.lift = true; cm.PlayerCarState = 1; log("PT|car junction ahead, a guest drives: PlayerCarState held at 1")
        elseif not want and M.lift then
            M.lift = false
            if cm.PlayerCarState == 1 then cm.PlayerCarState = 0 end
            log("PT|car PlayerCarState back to 0")
        end
    end)

    -- Bidirectional steering wheel visual mirror (g.car.wheel): simulator -> follower (host <-> guest during guestauth)
    local wheelSent = 0
    LoopInGameThreadWithDelay(33, function()
        local mode = common.netMode()
        local isHostSim = (mode == "listen" and not M.ga.host and #net.guests() > 0)
        local isGuestSim = (mode == "client" and M.ga.mine)
        if not isHostSim and not isGuestSim then return end
        local car = theCar(isHostSim)
        local ok, v = pcall(function() return car and car.SteeringWheelRotationTarget end)
        if not (ok and v) or math.abs(v - wheelSent) < 0.01 then return end
        wheelSent = v
        local s = string.format("%.3f", v)
        if isHostSim then net.toGuests("g.car.wheel", s) else net.toHost("g.car.wheel", s) end
    end)
    net.on("g.car.wheel", function(pc, data)
        if os.getenv("PT_MUTATE") == "nowheelmirror" then return end
        local mode = common.netMode()
        local receiving = (mode == "client" and not M.ga.mine) or (mode == "listen" and M.ga.host)
        if not receiving then return end
        local v, car = tonumber(data), theCar(mode == "listen")
        if v and math.abs(v) <= 3 and car then
            pcall(function() car.SteeringWheelRotationTarget = v end)
            if mode == "listen" and M.ga.host then
                for _, gpc in ipairs(net.guests()) do
                    if not same(gpc, pc) then net.toGuest(gpc, "g.car.wheel", data) end
                end
            end
        end
    end)
end
