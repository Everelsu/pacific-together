-- Seated car horn hotkey, keyboard/gamepad input reader (used by car_sync.lua), and junction PlayerCarState lift.
return function(ctx)
    local common, net, M, log = ctx.common, ctx.net, ctx.M, ctx.log
    local first, theCar, carManager, isRiding, getDriverGuest = ctx.first, ctx.theCar, ctx.carManager, ctx.isRiding, ctx.getDriverGuest

    local bound = {}
    StaticFindObject("/Script/Engine.Default__InputSettings").ActionMappings:ForEach(function(_, wrapped)
        local binding = wrapped:get()
        local key = binding.Key.KeyName:ToString()
        if binding.ActionName:ToString() == "HonkHorn" and not bound[key] then
            bound[key] = true
            common.onKey(key, function()
                if common.netMode() ~= "client" or not isRiding() then return end
                local hm = first("BP_HighlightManager_C")
                if hm and hm.Enabled then net.toHost("g.car.ctl", "horn") end
            end)
        end
    end)

    -- Keyboard + analog gamepad + custom InputSettings reader (used by car_sync.lua when guest is OWNER).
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
        local want = M.ga.host and getDriverGuest() and common.netMode() == "listen" and os.getenv("PT_MUTATE") ~= "nojunctionfix"
            and (M.lift or cm.PlayerCarState == 0) and nearJunction(car)
        if want and not M.lift then
            M.lift = true; cm.PlayerCarState = 1; log("PT|car junction ahead, a guest drives: PlayerCarState held at 1")
        elseif not want and M.lift then
            M.lift = false
            if cm.PlayerCarState == 1 then cm.PlayerCarState = 0 end
            log("PT|car PlayerCarState back to 0")
        end
    end)
end
