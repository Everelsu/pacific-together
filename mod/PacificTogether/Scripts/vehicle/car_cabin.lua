-- Both interiors live in PT_Coop_P. Only the host chooses a layout.
local M = {}
local base = "SM_PlayerCar_Interior_01"
local crew = "SM_PlayerCar_Interior_4P"
local path = "/Game/Characters/PlayerCar/Art/Meshes/"
local failed, shifted

function M.reset()
    M.four, M.ready, M.received, failed = false, false, false, nil
    shifted = {}
end
M.reset()

function M.host(lobby, guests)
    if lobby.armed then
        M.four = lobby.limit > 2
    else
        -- Direct listen servers have no menu. Keep the larger cabin after a disconnect.
        M.four = M.four or guests >= 2 or (tonumber(os.getenv("PT_LOCAL_PLAYERS")) or 2) > 2
    end
end

function M.receive(payload)
    M.four = payload:sub(1,2) == "4:"
    M.received = true
    return M.four and payload:sub(3) or payload
end

-- The two upgrade slots are children of Chassis, independent of Interior's
-- equipment sockets. Move their interaction volumes and children together.
local function alignSlot(slot, valid)
    if not valid(slot) then return end
    local id = slot:GetAddress()
    local p = slot.RelativeLocation
    if M.four and not shifted[id] then
        if p.X < -85 then return end
        shifted[id] = {X=p.X, Y=p.Y, Z=p.Z}
        slot:K2_SetRelativeLocation({X=p.X-85, Y=p.Y, Z=p.Z}, false, {}, true)
    elseif not M.four and shifted[id] then
        slot:K2_SetRelativeLocation(shifted[id], false, {}, true)
        shifted[id] = nil
    end
end

local function apply(car, valid, log)
    M.ready = false
    if not valid(car) then return end
    local interior = car.Interior
    if not valid(interior) or not valid(interior.StaticMesh) then return end
    local current = interior.StaticMesh:GetFName():ToString()
    if current ~= base and current ~= crew then return end -- leave the scripted intro alone
    local target = M.four and crew or base
    if current ~= target then
        if failed == target then return end
        local asset = path .. target .. "." .. target
        local mesh = StaticFindObject(asset)
        if not valid(mesh) then
            local ok, loaded = pcall(LoadAsset, asset)
            if ok then mesh = loaded end
        end
        if valid(mesh) then interior:SetStaticMesh(mesh) end
        if not valid(interior.StaticMesh) or interior.StaticMesh:GetFName():ToString() ~= target then
            failed = target
            log("PT|car missing interior %s, rear entry disabled", target)
            return
        end
        log("PT|car interior %s", target)
    end
    if M.four or next(shifted) then
        alignSlot(car.SLOT_BackSeatLeft, valid)
        alignSlot(car.SLOT_BackSeatRight, valid)
    end
    M.ready = M.four
end

function M.apply(car, valid, log)
    local ok, err = pcall(apply, car, valid, log)
    if not ok and not M.warned then
        M.warned = true
        log("PT|car cabin unavailable %s", tostring(err))
    end
end

return M
