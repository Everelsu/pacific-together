-- Car motion interpolation fallback (Lua Hermite), host-timed motion ingestion,
-- and 60 Hz adaptive host car-motion broadcaster (binary C++ Frame Type 4 with text fallback).
-- Extracted from car.lua to keep car.lua modular and below Lua's 200-local limit.
return function(ctx)
    local common, net, M, log = ctx.common, ctx.net, ctx.M, ctx.log
    local vec, theCar, getDriverGuest = ctx.vec, ctx.theCar, ctx.getDriverGuest

    local function wrap(a) return (a + 180) % 360 - 180 end

    local function hermite(a, b, s, k)
        local h = b[k] - a[k]
        local s2, s3 = s * s, s * s * s
        local h00, h10, h01, h11 = 2 * s3 - 3 * s2 + 1, s3 - 2 * s2 + s, -2 * s3 + 3 * s2, s3 - s2
        local function ax(c, vk) return h00 * a[c] + h10 * h * a[vk] + h01 * b[c] + h11 * h * b[vk] end
        local function ang(c) return a[c] + wrap(b[c] - a[c]) * s end
        return vec(ax("x", "vx"), ax("y", "vy"), ax("z", "vz")), { Pitch = ang("pitch"), Yaw = ang("yaw"), Roll = ang("roll") }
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
    local carMotion, carClock
    RegisterLoadMapPreHook(function() carMotion, carClock = nil, nil end)

    net.on("g.motion.car", function(_, data)
        if common.netMode() ~= "client" or not net.hostSupports("car-motion") then return end
        M.ga.take(data)
    end)

    -- one motion sample (g.motion.car; on the host the guest driver's g.guestauth.car) into the follower's carMotion
    function M.ga.take(data, skipNative)
        if #data > 1024 then return end
        local fields = {}
        for f in data:gmatch('[^|]+') do fields[#fields + 1] = f end
        if #fields ~= 11 or fields[1] ~= net.worldToken() then return end
        for i = 2, 11 do
            fields[i] = tonumber(fields[i])
            if not fields[i] or fields[i] ~= fields[i] or math.abs(fields[i]) > 1e9 then return end
        end
        if carMotion and fields[2] <= carMotion.source then return end
        local t = os.clock()
        local offset = t - fields[2]
        if not carClock then log('PT|car host-timed motion active') end
        -- Asymmetric min-filter PLL + pause re-anchor on Lua fallback clock as well.
        if not carClock or math.abs(offset - carClock) > 0.5 then
            carClock = offset
        else
            local diff = offset - carClock
            local step = diff < 0 and math.max(-0.005, diff * 0.08) or math.min(0.0005, diff * 0.005)
            carClock = carClock + step
        end
        carMotion = {
            source = fields[2], tm = fields[2] + carClock, t = t,
            p = vec(fields[3], fields[4], fields[5]),
            r = { Pitch = fields[6], Yaw = fields[7], Roll = fields[8] },
            v = vec(fields[9], fields[10], fields[11]),
        }
        if not skipNative and PTNative_CarMotionPush then
            PTNative_CarMotionPush(fields[2], fields[3], fields[4], fields[5], fields[6], fields[7], fields[8], fields[9], fields[10], fields[11])
        end
        return true
    end

    function M.ga.motion() return carMotion end

    function M.ga.reset()
        carMotion = nil
        if PTNative_CarMotionReset then PTNative_CarMotionReset(net.worldToken() or "") end
    end

    M.binLastAt, M.txtLastAt = 0, 0
    LoopInGameThreadWithDelay(16, function()
        if common.netMode() ~= "listen" then return end
        local guests = net.guests()
        if #guests == 0 then return end
        local wantBin, wantTxt = false, false
        local allowBin = PTNative_CarMotionSend ~= nil and os.getenv("PT_MUTATE") ~= "nodgramlane" and os.getenv("PT_MUTATE") ~= "nobincarmotion"
        for _, pc in ipairs(guests) do
            if allowBin and net.peerHasBinMotion(pc, "car-motion-bin") then wantBin = true
            elseif net.peerSupports(pc, "car-motion") then wantTxt = true end
        end
        if not wantBin and not wantTxt then return end
        local nowT = os.clock()
        -- Adaptive pacing: 60 Hz (16 ms) on clean links (~3.1 KB/s), stepping down to 30 Hz or 20 Hz under high RTT/jitter.
        local binInterval = 0.015
        if wantBin and PTNative_TunnelRtt then
            local _, avg, jitter = PTNative_TunnelRtt()
            if (avg or 0) > 160 or (jitter or 0) > 45 then binInterval = 0.048
            elseif (avg or 0) > 100 or (jitter or 0) > 25 then binInterval = 0.030 end
        end
        local doBin = wantBin and (nowT - M.binLastAt >= binInterval)
        local txtInterval = getDriverGuest() and 0.030 or 0.048
        local doTxt = wantTxt and (nowT - M.txtLastAt >= txtInterval)
        if not doBin and not doTxt then return end
        local car = theCar(true)
        if not car then return end
        local p, r, v = car:K2_GetActorLocation(), car:K2_GetActorRotation(), car:GetVelocity()
        -- When the host is kinematically following a guest driver (3-4P relay), GetVelocity() is (0,0,0);
        -- forward the guest driver's real velocity so other passengers' Hermite splines do not stutter.
        if M.ga.host then
            local binAge, bvx, bvy, bvz
            if PTNative_CarMotionLastRx then binAge, bvx, bvy, bvz = PTNative_CarMotionLastRx() end
            if binAge and binAge < 0.5 then v = vec(bvx, bvy, bvz)
            elseif carMotion and carMotion.v then v = carMotion.v end
        end
        local binSent = false
        if doBin then
            binSent = PTNative_CarMotionSend(net.worldToken(), p.X, p.Y, p.Z, r.Pitch, r.Yaw, r.Roll, v.X, v.Y, v.Z)
            if binSent then M.binLastAt = nowT else doTxt = (nowT - M.txtLastAt >= txtInterval) end
        end
        if doTxt then
            M.txtLastAt = nowT
            local qpcT = PTNative_QpcNow and PTNative_QpcNow() or nowT
            local data = string.format('%s|%.6f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f',
                net.worldToken(), qpcT, p.X, p.Y, p.Z, r.Pitch, r.Yaw, r.Roll, v.X, v.Y, v.Z)
            for _, pc in ipairs(guests) do
                if (not binSent or not net.peerHasBinMotion(pc, "car-motion-bin")) and net.peerSupports(pc, "car-motion") then
                    net.toGuest(pc, "g.motion.car", data)
                end
            end
        end
    end)

    return {
        wrap = wrap,
        sample_at = sample_at,
        motionTime = motionTime,
        getMotion = function() return carMotion end,
    }
end
