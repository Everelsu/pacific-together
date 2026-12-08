-- Wheel phase, steering and suspension replication (binary C++ Frame Type 5 with text fallback).
-- Extracted from car.lua to keep car.lua modular and below Lua's 200-local limit.
local wheelMotion = require("wheelmotion")

return function(ctx)
    local common, net, M = ctx.common, ctx.net, ctx.M
    local valid, same, vec, kml, toLocal, theCar = ctx.valid, ctx.same, ctx.vec, ctx.kml, ctx.toLocal, ctx.theCar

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

    RegisterLoadMapPreHook(function()
        wheelCar, wheelMeshes, wheelBodies, wheelBuffer, wheelHostKey = nil, {}, {}, {}, nil
    end)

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
        if common.netMode() ~= "listen" then return end
        local guests = net.guests()
        if #guests == 0 then return end
        local car = theCar(true)
        if not car then return end
        local wantBin, wantTxt = false, false
        local allowBin = PTNative_WheelMotionSend ~= nil and os.getenv("PT_MUTATE") ~= "nodgramlane" and os.getenv("PT_MUTATE") ~= "nobinmotion"
        for _, pc in ipairs(guests) do
            if allowBin and net.peerHasBinMotion(pc, "wheel-motion-bin") then wantBin = true else wantTxt = true end
        end
        local ct, vals, lines = car:GetTransform(), {}, {}
        for i, mesh in ipairs(wheelMeshesOf(car)) do
            local wheel = wheelBodies[i]
            if not (valid(mesh) and valid(wheel)) then return end
            local p = toLocal(car, mesh:K2_GetComponentLocation())
            local r = kml():InverseTransformRotation(ct, mesh:K2_GetComponentRotation())
            local phase, omega = wheel:GetAngularPosition(), wheel:GetAngularVelocity()
            local steering = kml():ComposeRotators({ Pitch = math.deg(phase), Yaw = 0, Roll = 0 }, r)
            if wantBin then
                local b = (i - 1) * 8
                vals[b + 1], vals[b + 2], vals[b + 3] = p.X, p.Y, p.Z
                vals[b + 4], vals[b + 5], vals[b + 6] = steering.Pitch, steering.Yaw, steering.Roll
                vals[b + 7], vals[b + 8] = phase, omega
            end
            if wantTxt then
                lines[#lines + 1] = string.format("%d,%.2f,%.2f,%.2f,%.3f,%.3f,%.3f,%.6f,%.6f", i, p.X, p.Y, p.Z, steering.Pitch, steering.Yaw, steering.Roll, phase, omega)
            end
        end
        local binSent = false
        if wantBin then
            binSent = PTNative_WheelMotionSend(net.worldToken(), table.unpack(vals, 1, 32))
            if not binSent and not wantTxt then
                wantTxt = true
                for i = 1, 4 do
                    local b = (i - 1) * 8
                    lines[i] = string.format("%d,%.2f,%.2f,%.2f,%.3f,%.3f,%.3f,%.6f,%.6f", i, vals[b + 1], vals[b + 2], vals[b + 3], vals[b + 4], vals[b + 5], vals[b + 6], vals[b + 7], vals[b + 8])
                end
            end
        end
        if wantTxt then
            local rows = table.concat(lines, "\n")
            if rows ~= wheelLast or os.clock() - wheelSentAt > 1 then
                local data = string.format("%s|%.6f\n%s", car:GetFName():ToString(), os.clock(), rows)
                for _, pc in ipairs(guests) do
                    if not binSent or not net.peerHasBinMotion(pc, "wheel-motion-bin") then net.toGuest(pc, "g.motion.wheels", data) end
                end
                wheelLast, wheelSentAt = rows, os.clock()
            end
        end
    end)

    LoopInGameThreadWithDelay(16, function()
        if common.netMode() ~= "client" then return end
        if M.physicalProxyActive() or M.ga.mine then return end
        local car = valid(wheelCar) and wheelCar or theCar(false)
        if not valid(car) then return end
        wheelMeshesOf(car)
        if PTNative_WheelMotionSample and net.hostSupports("wheel-motion-bin") then
            local w = { PTNative_WheelMotionSample() }
            if w[1] then
                local ct = car:GetTransform()
                local still = w[29]
                local S = wheelBuffer.parked or {}
                local tr, ro = ct.Translation, ct.Rotation
                local carSame = S.x == tr.X and S.y == tr.Y and S.z == tr.Z and S.qx == ro.X and S.qy == ro.Y and S.qz == ro.Z and S.qw == ro.W
                if still and carSame and S.at and os.clock() - S.at < 0.25 then return end
                wheelBuffer.parked = { at = os.clock(), x = tr.X, y = tr.Y, z = tr.Z, qx = ro.X, qy = ro.Y, qz = ro.Z, qw = ro.W }
                for i = 1, 4 do
                    local mesh = wheelMeshes[i]
                    if valid(mesh) then
                        local b = (i - 1) * 7
                        local p = vec(w[b + 1], w[b + 2], w[b + 3])
                        local steering = { Pitch = w[b + 4], Yaw = w[b + 5], Roll = w[b + 6] }
                        local rolling = { Pitch = -math.deg(w[b + 7]), Yaw = 0, Roll = 0 }
                        mesh:K2_SetWorldLocation(kml():TransformLocation(ct, p), false, {}, true)
                        mesh:K2_SetWorldRotation(kml():TransformRotation(ct, kml():ComposeRotators(rolling, steering)), false, {}, true)
                    end
                end
                return
            end
        end
        local a, b, u, extrapolate = wheelMotion.sample(wheelBuffer, os.clock())
        if not a then return end
        local ct = wheelCar:GetTransform()
        local fa, fb, spin, S = 0, 0, 0, wheelBuffer.parked or {}
        for i, target in pairs(b.wheels) do
            local f = a.wheels[i] or target
            fa = fa + f.p.X + f.p.Y + f.p.Z + f.r.Pitch + f.r.Yaw + f.r.Roll + f.phase
            fb = fb + target.p.X + target.p.Y + target.p.Z + target.r.Pitch + target.r.Yaw + target.r.Roll + target.phase
            spin = spin + math.abs(target.omega) + math.abs(f.omega)
        end
        local tr, ro = ct.Translation, ct.Rotation
        local still = spin == 0 and fa == fb and S.fb == fb and S.x == tr.X and S.y == tr.Y and S.z == tr.Z and S.qx == ro.X and S.qy == ro.Y and S.qz == ro.Z and S.qw == ro.W
        if still and os.clock() - S.at < 0.25 then return end
        if not (still and S.at) then wheelBuffer.parked = { at = os.clock(), fb = fb, x = tr.X, y = tr.Y, z = tr.Z, qx = ro.X, qy = ro.Y, qz = ro.Z, qw = ro.W }
        else S.at = os.clock() end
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

    return {
        setHostKey = function(k)
            if k and k ~= wheelHostKey then wheelHostKey, wheelBuffer = k, {} end
        end,
        hostKey = function() return wheelHostKey end,
    }
end
