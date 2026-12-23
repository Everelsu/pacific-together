-- Car interior cosmetics (bobblehead, hanging ornament, ignition key) and antenna physics replication.
-- Supports batched binary C++ Frame Type 6 with text fallback. Extracted from car.lua.
local cosmeticMotion = require("itemmotion")

return function(ctx)
    local common, net = ctx.common, ctx.net
    local valid, same, vec, kml, wrap, theCar, NONE = ctx.valid, ctx.same, ctx.vec, ctx.kml, ctx.wrap, ctx.theCar, ctx.NONE

    local cosmeticBindings, cosmeticBodies = {}, {}
    local cosmeticBuffers, cosmeticSerial = {}, 0
    local cosmeticStream = { BobbleTop = "b", HangingMesh = "h", SM_Wagon_01_KeyPhysics = "k", AntenaeDummyActor = "a" }
    local SLOTS = { BobbleTop = 0, HangingMesh = 1, SM_Wagon_01_KeyPhysics = 2, AntenaeDummyActor = 3 }
    local bobbleHooked, bobbleSentAt = false, 0

    local function findBobble(car)
        if not valid(car) then return nil end
        for _, part in ipairs(FindAllOf("BP_CarPart_Cosmetic_Bobble_Base_C") or {}) do
            if valid(part) and same(part:GetAttachParentActor(), car) then return part end
        end
    end

    local function ensureBobbleHook()
        if bobbleHooked then return end
        local ok = pcall(RegisterHook,
            "/Game/Gameplay/Inventory/Items/Car/Cosmetic/Bobble_Head/BP_CarPart_Cosmetic_Bobble_Base.BP_CarPart_Cosmetic_Bobble_Base_C:BndEvt__Highlight_K2Node_ComponentBoundEvent_0_OnHighlightInteract__DelegateSignature",
            function(self)
                pcall(function()
                    local mode = common.netMode()
                    if mode ~= "client" and mode ~= "listen" then return end
                    local part = self:get()
                    local car = theCar(mode == "listen")
                    if not (valid(part) and valid(car) and same(part:GetAttachParentActor(), car)) then return end
                    local t = os.clock()
                    if t - bobbleSentAt < 0.08 then return end
                    bobbleSentAt = t
                    if mode == "client" then
                        local a = math.random() * math.pi * 2
                        local z = (math.random() - 0.5) * 0.4
                        local s = math.sqrt(math.max(0, 1 - z * z))
                        local mag = 65.0
                        net.toHost("g.car.bobble", string.format("%.2f|%.2f|%.2f", math.cos(a) * s * mag, math.sin(a) * s * mag, z * mag))
                    elseif #net.guests() > 0 then
                        net.toGuests("g.car.bobble", "sfx")
                    end
                end)
            end)
        if ok then bobbleHooked = true end
    end

    net.on("g.car.bobble", function(pc, data)
        local mode = common.netMode()
        if mode == "listen" then
            local car = theCar(true)
            local pawn = valid(pc) and pc.Pawn
            if not (valid(car) and valid(pawn)) then return end
            local cp, pp = car:K2_GetActorLocation(), pawn:K2_GetActorLocation()
            local dx, dy, dz = cp.X - pp.X, cp.Y - pp.Y, cp.Z - pp.Z
            if not same(pawn:GetAttachParentActor(), car) and (dx * dx + dy * dy + dz * dz) > 550 * 550 then return end
            local part = findBobble(car)
            if not part then return end
            local ix, iy, iz = (data or ""):match("^([%-%.%d]+)|([%-%.%d]+)|([%-%.%d]+)$")
            ix, iy, iz = tonumber(ix) or 45, tonumber(iy) or 45, tonumber(iz) or 0
            local clamp = function(v) return math.max(-80, math.min(80, v)) end
            pcall(function()
                if valid(part.BobbleTop) then
                    part.BobbleTop:AddImpulse(vec(clamp(ix), clamp(iy), clamp(iz)), NONE, false)
                end
                part:PlayHighSFX()
            end)
            for _, g in ipairs(net.guests()) do
                if g:GetAddress() ~= pc:GetAddress() then pcall(net.toGuest, g, "g.car.bobble", "sfx") end
            end
        elseif mode == "client" then
            local car = theCar(false)
            local part = findBobble(car)
            if part then pcall(function() part:PlayHighSFX() end) end
        end
    end)

    RegisterLoadMapPreHook(function()
        cosmeticBindings, cosmeticBodies = {}, {}
        cosmeticBuffers, cosmeticSerial = {}, 0
    end)

    LoopInGameThreadWithDelay(500, function()
        local mode = common.netMode()
        if mode ~= "client" and mode ~= "listen" then return end
        ensureBobbleHook()
        local car = theCar(mode == "listen")
        if not car or not valid(car.Chassis) then return end
        local keyBody = car.SM_Wagon_01_KeyPhysics
        if valid(keyBody) then
            local key = common.identity(car) .. ":key"
            cosmeticBodies[key] = { body = common.lease(keyBody), car = common.lease(car), part = common.lease(car), kind = "SM_Wagon_01_KeyPhysics", class = car:GetClass():GetFName():ToString() }
        end
        for _, entry in ipairs({
            { "BP_CarPart_Cosmetic_Bobble_Base_C", "PhysicsConstraint", "BobbleTop" },
            { "BP_CarPart_Hanging_Base_C", "PhysicsConstraint_Tree", "HangingMesh" },
            { "BP_CarPart_Cosmetic_Antenna_Base_C", "PhysicsConstraint_Antenae", "AntenaeDummyActor", "Chassis" },
        }) do
            for _, part in ipairs(FindAllOf(entry[1]) or {}) do
                if valid(part) and same(part:GetAttachParentActor(), car) and not (entry[3] == "AntenaeDummyActor" and os.getenv("PT_MUTATE") == "noantennamotion") then
                    local key = common.identity(part)
                    if key and cosmeticBindings[key] ~= common.identity(car) then
                        local constraint, body = part[entry[2]], part[entry[3]]
                        if valid(constraint) and valid(body) then
                            if mode == "client" then constraint:SetConstrainedComponents(body, entry[4] and FName(entry[4]) or NONE, car.Chassis, NONE) end
                            cosmeticBindings[key] = common.identity(car)
                            cosmeticBodies[key] = { body = common.lease(body), car = common.lease(car), part = common.lease(part), kind = entry[3], class = part:GetClass():GetFName():ToString() }
                        end
                    end
                end
            end
        end
    end)

    LoopInGameThreadWithDelay(50, function()
        if common.netMode() ~= "listen" then return end
        local guests = net.guests()
        if #guests == 0 then return end
        local allowBin = PTNative_CosmeticMotionStage ~= nil and PTNative_CosmeticMotionFlush ~= nil
            and os.getenv("PT_MUTATE") ~= "nodgramlane" and os.getenv("PT_MUTATE") ~= "nobinmotion"
        local wantBin, wantTxt = false, false
        for _, pc in ipairs(guests) do
            if allowBin and net.peerHasBinMotion(pc, "cosmetic-motion-bin") then wantBin = true
            elseif net.peerSupports(pc, "cosmetic-motion") or net.peerSupports(pc, "antenna-motion") then wantTxt = true end
        end
        if not wantBin and not wantTxt then return end
        local staged = false
        local fallback = {}
        for _, entry in pairs(cosmeticBodies) do
            local body, part = common.resolve(entry.body), common.resolve(entry.part)
            if body and part then
                local xf = part:GetTransform()
                local p = kml():InverseTransformLocation(xf, body:K2_GetComponentLocation())
                local r = kml():InverseTransformRotation(xf, body:K2_GetComponentRotation())
                local slot = SLOTS[entry.kind]
                if wantBin and slot then
                    if PTNative_CosmeticMotionStage(slot, p.X, p.Y, p.Z, r.Pitch, r.Yaw, r.Roll) then staged = true end
                end
                fallback[#fallback + 1] = { entry = entry, p = p, r = r }
            end
        end
        local binSent = staged and PTNative_CosmeticMotionFlush(net.worldToken()) or false
        if wantTxt or (wantBin and not binSent) then
            for _, item in ipairs(fallback) do
                local entry, p, r = item.entry, item.p, item.r
                cosmeticSerial = cosmeticSerial + 1
                local data = string.format("%s|%d|%s|%s|%.3f|%.3f|%.3f|%.3f|%.3f|%.3f", net.worldToken(), cosmeticSerial, entry.kind, entry.class, p.X, p.Y, p.Z, r.Pitch, r.Yaw, r.Roll)
                local feature = entry.kind == "AntenaeDummyActor" and "antenna-motion" or "cosmetic-motion"
                for _, pc in ipairs(guests) do
                    if (not binSent or not net.peerHasBinMotion(pc, "cosmetic-motion-bin")) and net.peerSupports(pc, feature) then
                        net.toGuest(pc, "g.motion.cosmetic." .. cosmeticStream[entry.kind], data)
                    end
                end
            end
        end
    end)

    local function receiveCosmetic(_, data)
        if common.netMode() ~= "client" or #data > 512 then return end
        local f = {}
        for v in data:gmatch("[^|]+") do f[#f + 1] = v end
        if #f ~= 10 or f[1] ~= net.worldToken() or not cosmeticStream[f[3]] or not f[4]:match("^[%w_]+$") then return end
        if not net.hostSupports(f[3] == "AntenaeDummyActor" and "antenna-motion" or "cosmetic-motion") then return end
        for i = 5, 10 do
            f[i] = tonumber(f[i])
            if not f[i] or f[i] ~= f[i] or math.abs(f[i]) > 500 then return end
        end
        local serial = tonumber(f[2])
        if not serial or serial % 1 ~= 0 or serial < 0 or serial > 1e9 then return end
        local b = cosmeticBuffers[f[3]]
        if b and (serial <= b.serial or b.class ~= f[4]) then
            if serial <= b.serial then return end
            b = nil
        end
        if not b then b = { class = f[4] }; cosmeticBuffers[f[3]] = b end
        b.serial, b.at = serial, os.clock()
        local p, r = vec(f[5], f[6], f[7]), { Pitch = f[8], Yaw = f[9], Roll = f[10] }
        local last = b[#b]
        cosmeticMotion.push(b, p, r, b.at, last and last.p or p, last and last.r or r)
    end
    for _, suffix in pairs(cosmeticStream) do net.on("g.motion.cosmetic." .. suffix, receiveCosmetic) end

    local function render()
        local useBin = PTNative_CosmeticMotionSample ~= nil and net.hostSupports("cosmetic-motion-bin")
        for _, entry in pairs(cosmeticBodies) do
            local body, part = common.resolve(entry.body), common.resolve(entry.part)
            if body and part then
                local p, r
                local slot = useBin and SLOTS[entry.kind]
                if slot then
                    local x, y, z, pi, ya, ro = PTNative_CosmeticMotionSample(slot)
                    if x then p, r = vec(x, y, z), { Pitch = pi, Yaw = ya, Roll = ro } end
                end
                if not p then
                    local b = cosmeticBuffers[entry.kind]
                    if b and b.class == entry.class then
                        local a, z, u = cosmeticMotion.sample(b, os.clock())
                        if a then
                            p = vec(a.p.X + (z.p.X - a.p.X) * u, a.p.Y + (z.p.Y - a.p.Y) * u, a.p.Z + (z.p.Z - a.p.Z) * u)
                            r = {}
                            for _, k in ipairs({ "Pitch", "Yaw", "Roll" }) do r[k] = a.r[k] + wrap(z.r[k] - a.r[k]) * u end
                        end
                    end
                end
                if p then
                    if body:IsSimulatingPhysics(NONE) then body:SetSimulatePhysics(false) end
                    body:K2_SetWorldLocationAndRotation(kml():TransformLocation(part:GetTransform(), p), kml():TransformRotation(part:GetTransform(), r), false, {}, true)
                    -- Antenna sway is a material offset computed from this dummy's world position.
                    if entry.kind == "AntenaeDummyActor" then part:UpdateAntennaPhysics() end
                end
            end
        end
    end

    local function carryBefore(car)
        local pose = {}
        local useBin = PTNative_CosmeticMotionSample ~= nil and net.hostSupports("cosmetic-motion-bin")
        local before = car:GetTransform()
        for key, entry in pairs(cosmeticBodies) do
            local body = common.resolve(entry.body)
            if not body or not common.resolve(entry.car) then cosmeticBodies[key] = nil
            elseif same(common.resolve(entry.car), car) and not (useBin or cosmeticBuffers[entry.kind]) then
                pose[#pose + 1] = { body = body, relative = kml():MakeRelativeTransform(body:K2_GetComponentToWorld(), before) }
            end
        end
        return pose
    end

    local function carryAfter(car, pose)
        if #pose == 0 then return end
        local after = car:GetTransform()
        for _, entry in ipairs(pose) do
            entry.body:K2_SetWorldTransform(kml():ComposeTransforms(entry.relative, after), false, {}, true)
        end
    end

    local function restorePhysics(car)
        for _, entry in pairs(cosmeticBodies) do
            local body = common.resolve(entry.body)
            if body and same(common.resolve(entry.car), car) then pcall(function() body:SetSimulatePhysics(true) end) end
        end
    end

    return {
        render = render,
        carryBefore = carryBefore,
        carryAfter = carryAfter,
        restorePhysics = restorePhysics,
    }
end
