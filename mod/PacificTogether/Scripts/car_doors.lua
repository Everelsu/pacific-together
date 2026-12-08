-- Car doors, hood and trunk physics swing replication (binary C++ Frame Type 8 with text fallback).
-- Extracted from car.lua to keep car.lua modular and below Lua's 200-local limit.
return function(ctx)
    local common, net, M, log = ctx.common, ctx.net, ctx.M, ctx.log
    local valid, vec, kml, theCar, doorsOf = ctx.valid, ctx.vec, ctx.kml, ctx.theCar, ctx.doorsOf
    local doorSwung, hostKey, getDoorHold = ctx.doorSwung, ctx.hostKey, ctx.getDoorHold
    local getSwingUntil, swingFor, hostTick, now = ctx.getSwingUntil, ctx.swingFor, ctx.hostTick, ctx.now or os.clock

    local DSLOTS = { SLOT_FrontLeftDoor = 0, SLOT_FrontRightDoor = 1, SLOT_RearLeftDoor = 2, SLOT_RearRightDoor = 3, SLOT_Hood = 4, SLOT_Trunk = 5 }
    local doorTargets = {}
    local shutSlots = {} -- suppress stale binary door poses after a confirmed shut until the door opens again
    local swingFallbackAt = 0

    function M.dw.clearTarget(slot)
        if slot then doorTargets[slot] = nil; shutSlots[slot] = true end
    end
    function M.dw.markOpen(slot)
        if slot then shutSlots[slot] = nil end
    end

    RegisterLoadMapPreHook(function() doorTargets, shutSlots, M.dw.ret = {}, {}, {} end)

    net.on("g.motion.doors", function(_, data)
        if common.netMode() ~= "client" or not net.hostSupports("door-motion") then return end
        local epoch, identity, rows = data:match("^([^\n]+)\n([^\n]+)\n(.*)$")
        if epoch ~= net.worldToken() or identity ~= hostKey() then return end
        local targets = {}
        for row in rows:gmatch("[^\n]+") do
            local f = {}
            for v in row:gmatch("[^|]+") do f[#f + 1] = v end
            if #f ~= 7 then return end
            for i = 2, 7 do
                local n = tonumber(f[i])
                if not n or n ~= n or math.abs(n) > 1e7 then return end
                f[i] = n
            end
            targets[f[1]] = { p = vec(f[2], f[3], f[4]), r = { Pitch = f[5], Yaw = f[6], Roll = f[7] } }
        end
        local t = os.clock()
        for slot, target in pairs(targets) do
            shutSlots[slot] = nil
            local old = doorTargets[slot]
            if not old then
                local part = doorsOf(theCar(false) or { GetAddress = function() return 0 end })[slot]
                if part then common.defer(400, function() M.dw.sound(part, slot, true) end) end
            end
            target.fromP, target.fromR, target.at = old and old.shownP or target.p, old and old.shownR or target.r, t
        end
        doorTargets = targets
    end)

    LoopInGameThreadWithDelay(16, function()
        -- guestauth: the guest's own car swings its doors on their hinges (a posed kinematic door pinned the simulating chassis)
        if common.netMode() ~= "client" or now() < getDoorHold() or (M.ga.mine and os.getenv("PT_MUTATE") ~= "guestauthdoors") then return end
        local car = theCar(false)
        if not car then return end
        local ct = car:GetTransform()
        local useBin = PTNative_DoorMotionSample ~= nil and net.hostSupports("door-motion-bin")
        local tr, ro, S = ct.Translation, ct.Rotation, M.doorParked or {}
        if not useBin and S.t == doorTargets and S.x == tr.X and S.y == tr.Y and S.z == tr.Z and S.qx == ro.X and S.qy == ro.Y and S.qz == ro.Z and S.qw == ro.W and os.clock() - S.at < 0.25 then return end
        local settled = true
        for slot, part in pairs(doorsOf(car)) do
            local key = part:GetAddress()
            -- Do not fight an active smooth-close tween (M.dw.ret) or a confirmed shut slot with stale open motion targets
            if M.dw.ret[key] then
                settled = false
            elseif not shutSlots[slot] then
                local bx, by, bz, bp, byaw, br, bsettled
                if useBin and DSLOTS[slot] then
                    bx, by, bz, bp, byaw, br, bsettled = PTNative_DoorMotionSample(DSLOTS[slot])
                end
                if bx and valid(part.MainMesh) then
                    if not bsettled then settled = false end
                    local mesh = part.MainMesh
                    mesh:SetSimulatePhysics(false)
                    mesh:K2_SetWorldLocationAndRotation(kml():TransformLocation(ct, vec(bx, by, bz)), kml():TransformRotation(ct, { Pitch = bp, Yaw = byaw, Roll = br }), false, {}, true)
                    doorSwung[key] = true
                else
                    local m = doorTargets[slot]
                    if m and valid(part.MainMesh) then
                        if os.clock() - m.at < 0.035 then settled = false end
                        local u = math.min(1, (os.clock() - m.at) / 0.035)
                        m.shownP = kml():VLerp(m.fromP, m.p, u)
                        m.shownR = kml():RLerp(m.fromR, m.r, u, true)
                        local mesh = part.MainMesh
                        mesh:SetSimulatePhysics(false)
                        mesh:K2_SetWorldLocationAndRotation(kml():TransformLocation(ct, m.shownP), kml():TransformRotation(ct, m.shownR), false, {}, true)
                        doorSwung[key] = true
                    end
                end
            end
        end
        M.doorParked = settled and { t = doorTargets, at = os.clock(), x = tr.X, y = tr.Y, z = tr.Z, qx = ro.X, qy = ro.Y, qz = ro.Z, qw = ro.W } or nil
    end)

    LoopInGameThreadWithDelay(16, function()
        if not next(M.dw.ret) then return end
        for key, tw in pairs(M.dw.ret) do
            local ok = pcall(function()
                local u = math.min(1, (os.clock() - tw.t0) / 0.3)
                u = u * u * (3 - 2 * u)
                tw.m:K2_SetRelativeLocationAndRotation(kml():VLerp(tw.fl, tw.rest.loc, u), kml():RLerp(tw.fr, tw.rest.rot, u, true), false, {}, true)
                if u >= 1 then M.dw.ret[key] = nil end
            end)
            if not ok then M.dw.ret[key] = nil end
        end
    end)

    M.swingWork = 0 -- debug counter for scenarios: passes that read door physics
    LoopInGameThreadWithDelay(20, function()
        if os.clock() >= getSwingUntil() then
            if os.clock() - swingFallbackAt < 2 then return end
            swingFallbackAt = os.clock()
        end
        if common.netMode() ~= "listen" or #net.guests() == 0 then return end
        local ok, err = pcall(function()
            local car = theCar(true)
            if not car then return end
            M.swingWork = M.swingWork + 1
            local guests = net.guests()
            local allowBin = PTNative_DoorMotionStage ~= nil and PTNative_DoorMotionFlush ~= nil
                and os.getenv("PT_MUTATE") ~= "nodgramlane" and os.getenv("PT_MUTATE") ~= "nobinmotion"
            local wantBin, wantTxt = false, false
            for _, pc in ipairs(guests) do
                if allowBin and net.peerHasBinMotion(pc, "door-motion-bin") then wantBin = true
                elseif net.peerSupports(pc, "door-motion") then wantTxt = true end
            end
            local rows, ct, fallback = {}, car:GetTransform(), {}
            for slot, d in pairs(doorsOf(car)) do
                local mesh = d.MainMesh
                if valid(mesh) and mesh:IsSimulatingPhysics(FName("None")) then
                    local p = kml():InverseTransformLocation(ct, mesh:K2_GetComponentLocation())
                    local r = kml():InverseTransformRotation(ct, mesh:K2_GetComponentRotation())
                    if wantBin and DSLOTS[slot] then
                        PTNative_DoorMotionStage(DSLOTS[slot], p.X, p.Y, p.Z, r.Pitch, r.Yaw, r.Roll)
                    end
                    fallback[#fallback + 1] = { slot, p.X, p.Y, p.Z, r.Pitch, r.Yaw, r.Roll }
                end
            end
            local binSent = wantBin and PTNative_DoorMotionFlush(net.worldToken()) or false
            if wantTxt or (wantBin and not binSent) then
                for _, item in ipairs(fallback) do
                    rows[#rows + 1] = string.format("%s|%.1f|%.1f|%.1f|%.1f|%.1f|%.1f", item[1], item[2], item[3], item[4], item[5], item[6], item[7])
                end
                for _, pc in ipairs(guests) do
                    if (not binSent or not net.peerHasBinMotion(pc, "door-motion-bin")) and net.peerSupports(pc, "door-motion") then
                        net.toGuest(pc, "g.motion.doors", net.worldToken() .. "\n" .. car:GetFName():ToString() .. "\n" .. table.concat(rows, "\n"))
                    end
                end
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

    return {}
end
