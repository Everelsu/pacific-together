-- Unified native-feel car boarding, seated mode (holster + HUD + uncrouch), and guaranteed door latch.
-- Built directly from BP_CarPart_Door_Base, PDP_MainCharacter, BP_CarManager, BP_MainCharacterManager,
-- PDP_HotbarHUD, UMG_HeldItemStatus, UMG_GenericActionPrompt, and UMG_PlayerStatus Blueprints.
-- Shared across ALL non-vanilla seats: Host-Passenger, Guest-Passenger, Guest-Driver, Guest-Rear.
return function(ctx)
    local common, M, log = ctx.common, ctx.M, ctx.log
    local valid, vec, toLocal, doorParts, swingFor, carManager = ctx.valid, ctx.vec, ctx.toLocal, ctx.doorParts, ctx.swingFor, ctx.carManager
    local doorSwung, onHostDoorLatched = ctx.doorSwung, ctx.onHostDoorLatched

    local ARROW_CLS = nil
    local function arrowClass()
        if not valid(ARROW_CLS) then ARROW_CLS = StaticFindObject("/Script/Engine.ArrowComponent") end
        return ARROW_CLS
    end

    -- Exact ECarDoorLocation byte enum used by BP_CarManager:SetDoorState
    local DOOR_LOC_BY_SLOT = {
        SLOT_FrontLeftDoor = 0,
        SLOT_FrontRightDoor = 1,
        SLOT_RearLeftDoor = 2,
        SLOT_RearRightDoor = 3,
        SLOT_Hood = 4,
        SLOT_Trunk = 5,
    }

    -- Exact foot-only HUD widget classes verified from pakchunk0-WindowsNoEditor.pak.
    -- Note: UMG_ContextualActionPrompts_C ([E] interact highlight prompts) and UMG_PlayerStatus_C (health/radiation)
    -- are deliberately NOT hidden here so dashboard/door/ARC prompts and vitals stay visible just like vanilla.
    local FOOT_HUD_CLASSES = {
        "PDP_HotbarHUD_C",              -- top-level hotbar HUD (has BINDING_GetVisibilityHotBar)
        "UMG_Hotbar_Group_C",
        "UMG_Hotbar_Group_KBM_C",
        "UMG_Hotbar_Group_DPad_C",
        "UMG_Hotbar_Hand_C",
        "UMG_Hotbar_Menu_C",
        "UMG_SlotWidget_PlayerHand_C",
        "UMG_HeldItemStatus_C",         -- bottom-left held tool hexagon, name & durability bar
        "UMG_GenericActionPrompt_C",    -- bottom-right LMB/RMB/F tool & kick prompt (has BINDING_GetVisibilityGenericActionPrompt)
    }

    local seatedUiActive = false
    local hiddenWidgets = {} -- { lease, vis, op, addr }
    local hiddenByAddr = {}
    local crouchHolders = {} -- { lease }
    local maintainAt = 0
    local shutGen = {}       -- doorAddr -> monotonic generation token (cancels stale close/latch timers on reopen)
    local shutStartedAt = {} -- doorAddr -> os.clock() of last AttemptShut impulse (deduplicates double-pulses)

    RegisterLoadMapPreHook(function()
        seatedUiActive = false
        hiddenWidgets = {}
        hiddenByAddr = {}
        crouchHolders = {}
        maintainAt = 0
        shutGen = {}
        shutStartedAt = {}
    end)

    local function slotNameOfDoor(door)
        if not valid(door) then return nil end
        local ok, s = pcall(function() return door.RootComponent.AttachParent:GetFName():ToString() end)
        return ok and s or nil
    end

    local function doorOpenAngle(door)
        if not valid(door) then return 90 end
        local cls = door:GetClass():GetFName():ToString()
        if cls:find("EmptyDoor", 1, true) then return 90 end
        local ok, ang = pcall(function()
            local m = door.MainMesh
            if not valid(m) then return 90 end
            local r = m.RelativeRotation
            local y = ((r.Yaw + 180) % 360) - 180
            return math.abs(y)
        end)
        return ok and ang or 0
    end

    local function entryThreshold(door)
        local ok, thr = pcall(function() return door.FrontDoorAngleOfEnter end)
        if ok and type(thr) == "number" and thr > 5 and thr < 90 then return thr end
        return 25
    end

    local function setDoorPawnCollision(door, block)
        if not valid(door) then return end
        pcall(function()
            local m = door.MainMesh
            if valid(m) then m:SetCollisionResponseToChannel(2, block and 2 or 0) end
        end)
    end

    local function collapseCrouchIndicators()
        if #crouchHolders == 0 then
            for _, ps in ipairs(FindAllOf("UMG_PlayerStatus_C") or {}) do
                if valid(ps) then
                    pcall(function()
                        if valid(ps.CrouchHolder) then
                            crouchHolders[#crouchHolders + 1] = common.lease(ps.CrouchHolder)
                        end
                    end)
                end
            end
        end
        for _, lease in ipairs(crouchHolders) do
            local ch = common.resolve(lease)
            if valid(ch) then
                pcall(function()
                    if ch:GetVisibility() ~= 2 then ch:SetVisibility(2) end -- Collapsed; vanilla restores on next C crouch
                end)
            end
        end
    end

    local function uncrouchChar(char)
        if not valid(char) then return end
        pcall(function() char["Player Desires to Crouch"] = false end)
        pcall(function() char:UnCrouch(false) end)
        collapseCrouchIndicators()
    end

    local function prepCharForBoard(char)
        if not valid(char) then return end
        uncrouchChar(char)
        pcall(function()
            if char.Zooming then char:Zoom(false) end
        end)
        pcall(function()
            if valid(char.CapsuleComponent) then char.CapsuleComponent:SetCollisionEnabled(0) end
            if valid(char.Mesh) then char.Mesh:SetCollisionEnabled(0) end
        end)
    end

    local function restoreCharAfterExit(char)
        if not valid(char) then return end
        pcall(function()
            if valid(char.CapsuleComponent) then char.CapsuleComponent:SetCollisionEnabled(3) end
            if valid(char.Mesh) then char.Mesh:SetCollisionEnabled(1) end
        end)
    end

    local function collectAndHideFootHud()
        for _, cls in ipairs(FOOT_HUD_CLASSES) do
            for _, w in ipairs(FindAllOf(cls) or {}) do
                if valid(w) then
                    pcall(function()
                        local addr = w:GetAddress()
                        if not hiddenByAddr[addr] then
                            local vis = w:GetVisibility()
                            local op = w.RenderOpacity
                            hiddenByAddr[addr] = true
                            hiddenWidgets[#hiddenWidgets + 1] = {
                                lease = common.lease(w),
                                vis = vis,
                                op = (type(op) == "number" and op > 0.01) and op or 1,
                                addr = addr,
                            }
                        end
                        -- SetRenderOpacity(0) stays invisible even when Slate visibility bindings (BINDING_GetVisibility*) re-run every frame!
                        w:SetRenderOpacity(0)
                        w:SetVisibility(2) -- ESlateVisibility::Collapsed
                    end)
                end
            end
        end
    end

    -- Toggle vanilla-equivalent seated presentation for local non-driver seats (Host-Passenger, Guest-Passenger, Guest-Driver):
    --   * BP_MainCharacterManager:BeginForcedHolster(true) / EndForcedHolster() -> hides 3D held tool & disables kick/use
    --   * UnCrouch(false) + UMG_PlayerStatus.CrouchHolder Collapsed -> clears "На корточках" / Crouch status on HUD
    --   * Zeroes RenderOpacity & collapses foot-only HUD widgets (Hotbar 1..6, HeldItemStatus, GenericActionPrompt)
    --     while preserving Health/Radiation, Quests, and [E] ContextualActionPrompts.
    local function setSeatedMode(char, on)
        if on then
            uncrouchChar(char)
            if not seatedUiActive then
                seatedUiActive = true
                hiddenWidgets = {}
                hiddenByAddr = {}
                crouchHolders = {}
                local holstered = false
                pcall(function()
                    local mcm = common.first("BP_MainCharacterManager_C")
                    if valid(mcm) then mcm:BeginForcedHolster(true); holstered = mcm.ForcedHolsterActive == true end
                end)
                collectAndHideFootHud()
                collapseCrouchIndicators()
                if log then log("PT|car seatedMode on=true hidden=%d holster=%s", #hiddenWidgets, tostring(holstered)) end
                -- One delayed re-scan in case a HUD widget was constructed/refreshed right after BeginForcedHolster
                common.defer(400, function()
                    if seatedUiActive then
                        collectAndHideFootHud()
                        collapseCrouchIndicators()
                    end
                end)
            end
        else
            if seatedUiActive then
                seatedUiActive = false
                for _, rec in ipairs(hiddenWidgets) do
                    local w = common.resolve(rec.lease)
                    if valid(w) then
                        pcall(function()
                            w:SetRenderOpacity(rec.op or 1)
                            w:SetVisibility(rec.vis or 4)
                        end)
                    end
                end
                hiddenWidgets = {}
                hiddenByAddr = {}
                crouchHolders = {}
                pcall(function()
                    local mcm = common.first("BP_MainCharacterManager_C")
                    if valid(mcm) and mcm.ForcedHolsterActive then mcm:EndForcedHolster() end
                end)
            end
        end
    end

    -- Lightweight per-frame guard (throttled to ~20 Hz, zero FindAllOf scans):
    -- keeps crouch off and keeps foot-only HUD invisible even if Slate visibility bindings re-run while seated.
    local function maintainSeatedMode(char)
        if not seatedUiActive then return end
        local nowT = os.clock()
        if nowT - maintainAt < 0.05 then return end
        maintainAt = nowT
        uncrouchChar(char)
        pcall(function()
            local mcm = common.first("BP_MainCharacterManager_C")
            if valid(mcm) and not mcm.ForcedHolsterActive then mcm:BeginForcedHolster(true) end
        end)
        for _, rec in ipairs(hiddenWidgets) do
            local w = common.resolve(rec.lease)
            if valid(w) then
                pcall(function()
                    if (w.RenderOpacity or 1) > 0.01 then w:SetRenderOpacity(0) end
                    if w:GetVisibility() ~= 2 then w:SetVisibility(2) end
                end)
            end
        end
    end

    -- Trace ground below a candidate exit spot and ensure the character's capsule sits cleanly above the floor
    -- so enabling collision never pushes the player beneath the garage/terrain mesh.
    local function safeGroundPos(car, char, pos)
        if not pos then return pos end
        local halfH = 92
        pcall(function()
            if valid(char) and valid(char.CapsuleComponent) then
                local h = char.CapsuleComponent:GetScaledCapsuleHalfHeight()
                if type(h) == "number" and h > 30 and h < 160 then halfH = h end
            end
        end)
        local groundZ = nil
        pcall(function()
            local KSL = StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
            if not valid(KSL) then return end
            local ignore = {}
            if valid(car) then ignore[#ignore + 1] = car end
            if valid(char) then ignore[#ignore + 1] = char end
            local h = {}
            local hit = KSL:LineTraceSingle(car or char,
                vec(pos.X, pos.Y, pos.Z + 180), vec(pos.X, pos.Y, pos.Z - 400),
                0, false, ignore, 0, h, true, {}, {}, 0)
            local out = h.OutHit or h
            if hit and out and out.ImpactPoint then groundZ = out.ImpactPoint.Z end
        end)
        if groundZ then
            local minZ = groundZ + halfH + 8
            if pos.Z < minZ then
                return vec(pos.X, pos.Y, minZ)
            end
        else
            if valid(car) then
                local cz = car:K2_GetActorLocation().Z + halfH + 20
                if pos.Z < cz then return vec(pos.X, pos.Y, cz) end
            end
        end
        return pos
    end

    local function cancelShut(door)
        if not valid(door) then return end
        local addr = door:GetAddress()
        shutGen[addr] = (shutGen[addr] or 0) + 1
        shutStartedAt[addr] = nil
    end

    -- Open the door (if shut) and wait for it to swing open before starting the glide,
    -- matching BP_CarPart_Door_Base:StartEntry -> FrontDoorAngleOfEnter -> EnterCar.
    local function openAndWaitDoor(door, onReady, opts)
        opts = opts or {}
        if not valid(door) or opts.instant then
            onReady()
            return
        end
        local cls = door:GetClass():GetFName():ToString()
        if cls:find("EmptyDoor", 1, true) then
            onReady()
            return
        end
        cancelShut(door)
        local thr = entryThreshold(door)
        setDoorPawnCollision(door, false)
        if doorOpenAngle(door) >= thr then
            onReady()
            return
        end
        -- Open if not already swinging open (even if opts.alreadyOpening, verify physics actually started)
        M.localDoorAction = true
        pcall(function()
            local sim = valid(door.MainMesh) and door.MainMesh:IsSimulatingPhysics(FName("None"))
            if not sim and (not opts.alreadyOpening or doorOpenAngle(door) < 5) then
                door:AttemptOpen()
            end
        end)
        M.localDoorAction = false
        if swingFor then swingFor(4) end
        local doorLease = common.lease(door)
        local t0 = os.clock()
        local maxWait = opts.maxWait or 0.34
        local done = false
        local h
        h = LoopInGameThreadWithDelay(16, function()
            if done then if h then CancelDelayedAction(h) end return end
            local d = common.resolve(doorLease)
            local elapsed = os.clock() - t0
            if not valid(d) or elapsed >= maxWait or doorOpenAngle(d) >= thr then
                done = true
                if h then CancelDelayedAction(h) end
                onReady()
            end
        end)
    end

    -- Force the exact vanilla shut latch (BP_CarPart_Door_Base lines 7979-8441) if a door bounced ajar.
    local function forceLatchDoor(door, slotHint)
        if not valid(door) then return end
        local cls = door:GetClass():GetFName():ToString()
        if cls:find("EmptyDoor", 1, true) then return end
        local addr = door:GetAddress()
        local slot = slotHint or slotNameOfDoor(door)
        local loc = slot and DOOR_LOC_BY_SLOT[slot] or nil
        setDoorPawnCollision(door, false)
        pcall(function()
            door.PlayerStartedEnteringCar = false
            door.FrontDoorMotorAnimating = false
            door.PlayerAttemptingToExit = false
            door.CanBeShut = true
        end)
        if M.dw and M.dw.clearTarget and slot then M.dw.clearTarget(slot) end
        if doorSwung then doorSwung[addr] = nil end
        local cm = carManager and carManager() or common.first("BP_CarManager_C")
        if loc ~= nil and valid(cm) then
            M.localDoorAction = true
            pcall(function() cm:SetDoorState(loc, false) end)
            M.localDoorAction = false
        end
        -- Fallback direct latch in case SetDoorState was already false while physics bounced the mesh ajar
        pcall(function()
            local m = door.MainMesh
            if valid(m) and (m:IsSimulatingPhysics(FName("None")) or doorOpenAngle(door) > 3) then
                pcall(function() door:UpdateConstraintOrientation(0.0) end)
                if valid(door.PhysicsConstraint) then pcall(function() door.PhysicsConstraint:BreakConstraint() end) end
                m:SetSimulatePhysics(false)
                if valid(door.DefaultSceneRoot) then
                    m:K2_AttachToComponent(door.DefaultSceneRoot, FName("None"), 2, 2, 2, true)
                end
                m:K2_SetRelativeLocationAndRotation(vec(0, 0, 0), { Pitch = 0, Yaw = 0, Roll = 0 }, false, {}, true)
                pcall(function() door:InitializePhysicsConstraint() end)
            end
        end)
        if onHostDoorLatched and common.netMode() == "listen" then
            pcall(onHostDoorLatched, slot)
        end
    end

    -- Verify a manual or vanilla AttemptShut actually latched; cancelled automatically if the door is re-opened.
    local function verifyLatchAfter(door, delayMs, slotHint)
        if not valid(door) then return end
        local cls = door:GetClass():GetFName():ToString()
        if cls:find("EmptyDoor", 1, true) then return end
        local addr = door:GetAddress()
        local slot = slotHint or slotNameOfDoor(door)
        local gen = (shutGen[addr] or 0) + 1
        shutGen[addr] = gen
        local doorLease = common.lease(door)
        common.defer(delayMs or 600, function()
            if shutGen[addr] ~= gen then return end
            local d = common.resolve(doorLease)
            if not valid(d) then return end
            setDoorPawnCollision(d, false)
            pcall(function() d.CanBeShut = true end)
            local ajar = false
            pcall(function()
                ajar = (valid(d.MainMesh) and d.MainMesh:IsSimulatingPhysics(FName("None"))) or (doorOpenAngle(d) > 4)
            end)
            if ajar then
                forceLatchDoor(d, slot)
                if log then log("PT|car door latch guard snapped %s shut", tostring(slot or "?")) end
            end
        end)
    end

    -- Single authoritative door close + guaranteed latch (deduplicated & cancellable on reopen):
    --   1. Enables door.CanBeShut = true (AttemptOpen sets it false!) and keeps ECC_Pawn ignored
    --   2. Calls AttemptShut() once if actually open (plays natural closing swing + sound)
    --   3. After 550 ms verifies the door latched; if physics bounced it back ajar, forces the vanilla latch!
    local function shutDoorAfter(door, delayMs, slotHint)
        if not valid(door) then return end
        local cls = door:GetClass():GetFName():ToString()
        if cls:find("EmptyDoor", 1, true) then return end
        local addr = door:GetAddress()
        local slot = slotHint or slotNameOfDoor(door)
        local gen = (shutGen[addr] or 0) + 1
        shutGen[addr] = gen
        local doorLease = common.lease(door)
        common.defer(delayMs or 240, function()
            if shutGen[addr] ~= gen then return end
            local d = common.resolve(doorLease)
            if not valid(d) then return end
            setDoorPawnCollision(d, false)
            pcall(function() d.CanBeShut = true end)
            local stillOpen = false
            pcall(function()
                stillOpen = (valid(d.MainMesh) and d.MainMesh:IsSimulatingPhysics(FName("None"))) or (doorOpenAngle(d) > 4)
            end)
            local nowT = os.clock()
            if stillOpen and (not shutStartedAt[addr] or nowT - shutStartedAt[addr] > 0.7) then
                shutStartedAt[addr] = nowT
                M.localDoorAction = true
                pcall(function() d:AttemptShut() end)
                M.localDoorAction = false
                if swingFor then swingFor(3) end
            end
            -- Verify latch after the swing completes: if it bounced ajar, snap-latch cleanly like vanilla 7979
            common.defer(550, function()
                if shutGen[addr] ~= gen then return end
                local d2 = common.resolve(doorLease)
                if not valid(d2) then return end
                local ajar = false
                pcall(function()
                    ajar = (valid(d2.MainMesh) and d2.MainMesh:IsSimulatingPhysics(FName("None"))) or (doorOpenAngle(d2) > 4)
                end)
                if ajar then
                    forceLatchDoor(d2, slot)
                    if log then log("PT|car door latch guard snapped %s shut", tostring(slot or "?")) end
                end
            end)
        end)
    end

    -- Pick the exact EntranceLogicPoint for the door & seat side (matching BPI_CarDoor:PickClosestEntryInterpPoint).
    -- If the passenger door lacks its own EntranceLogicPoint arrow, mirror the driver door's arrow across Y=0.
    local function entryPointFor(car, fromLocal, door, seatLocal)
        local arrow = arrowClass()
        local wantRight = seatLocal and (seatLocal.Y >= 0) or (fromLocal.Y >= 0)
        local function bestOn(d)
            if not (valid(d) and valid(arrow)) then return nil end
            local best, bd
            for _, c in ipairs(d:K2_GetComponentsByClass(arrow) or {}) do
                local o = c.get and c:get() or c
                if valid(o) and o:GetFName():ToString():find("EntranceLogicPoint", 1, true) then
                    local l = toLocal(car, o:K2_GetComponentLocation())
                    local dd = (l.X - fromLocal.X) ^ 2 + (l.Y - fromLocal.Y) ^ 2
                    if not bd or dd < bd then best, bd = l, dd end
                end
            end
            return best
        end

        local pt = bestOn(door)
        if pt and ((wantRight and pt.Y >= 0) or (not wantRight and pt.Y <= 0)) then
            return pt
        end
        local parts = doorParts(car)
        local prefSlot = wantRight and "SLOT_FrontRightDoor" or "SLOT_FrontLeftDoor"
        local oppSlot = wantRight and "SLOT_FrontLeftDoor" or "SLOT_FrontRightDoor"
        pt = bestOn(parts[prefSlot])
        if pt and ((wantRight and pt.Y >= 0) or (not wantRight and pt.Y <= 0)) then
            return pt
        end
        local opp = bestOn(parts[oppSlot])
        if opp then
            return vec(opp.X, -opp.Y, opp.Z)
        end
        return vec(seatLocal and seatLocal.X or 45, wantRight and 135 or -135, (seatLocal and seatLocal.Z or -12) + 75)
    end

    local cachedExitIcon, cachedEnterIcon = nil, nil
    local lastDoorHlSig = nil
    -- Apply native Enter/Exit Car icons & localized action text (matching BP_CarPart_Door_Base:UpdateHighlight)
    -- onto the passenger door (SLOT_FrontRightDoor) so it looks & feels identical to the driver door!
    local function syncPassengerDoorHighlight(car, seatedLocal)
        if not valid(car) then return end
        local parts = doorParts(car)
        local fr = parts.SLOT_FrontRightDoor
        if not (valid(fr) and valid(fr.Highlight) and valid(fr.Highlight.ExtraData)) then return end
        pcall(function()
            local ed = fr.Highlight.ExtraData
            local wantIcon
            if seatedLocal then
                if not valid(cachedExitIcon) then cachedExitIcon = StaticFindObject("/Game/UI/Textures/HUD/HUD-Exit-Car.HUD-Exit-Car") end
                wantIcon = valid(cachedExitIcon) and cachedExitIcon or fr["Enter Door Action"]
            else
                wantIcon = fr["Enter Door Action"]
                if not valid(wantIcon) then
                    if not valid(cachedEnterIcon) then cachedEnterIcon = StaticFindObject("/Game/UI/Textures/HUD/HUD-Enter-Car.HUD-Enter-Car") end
                    wantIcon = cachedEnterIcon
                end
            end
            local curIcon = ed.ActionIcon
            local iconMatch = valid(curIcon) and valid(wantIcon) and curIcon:GetAddress() == wantIcon:GetAddress()
            local sig = tostring(fr:GetAddress()) .. ":" .. tostring(seatedLocal == true)
            if iconMatch and lastDoorHlSig == sig then return end
            lastDoorHlSig = sig
            if valid(wantIcon) then ed.ActionIcon = wantIcon end
            if not seatedLocal then
                local fl = parts.SLOT_FrontLeftDoor
                if valid(fl) and valid(fl.Highlight) and valid(fl.Highlight.ExtraData) and doorOpenAngle(fl) < 5 then
                    -- Copy localized FText ("Сесть в машину" / "Enter Car") from driver door
                    ed.ActionText = fl.Highlight.ExtraData.ActionText
                end
            end
            local hm = common.first("BP_HighlightManager_C")
            if valid(hm) and valid(hm.CurrentHighlight) and hm.CurrentHighlight:GetAddress() == fr.Highlight:GetAddress() then
                hm["Refresh Highlight"](hm, fr.Highlight)
            end
        end)
    end

    return {
        openAndWaitDoor = openAndWaitDoor,
        shutDoorAfter = shutDoorAfter,
        verifyLatchAfter = verifyLatchAfter,
        cancelShut = cancelShut,
        forceLatchDoor = forceLatchDoor,
        entryPointFor = entryPointFor,
        prepCharForBoard = prepCharForBoard,
        restoreCharAfterExit = restoreCharAfterExit,
        setSeatedMode = setSeatedMode,
        maintainSeatedMode = maintainSeatedMode,
        safeGroundPos = safeGroundPos,
        setDoorPawnCollision = setDoorPawnCollision,
        doorOpenAngle = doorOpenAngle,
        entryThreshold = entryThreshold,
        syncPassengerDoorHighlight = syncPassengerDoorHighlight,
    }
end
