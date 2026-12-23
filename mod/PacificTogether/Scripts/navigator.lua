-- Optional local Navigator package (tools/navigator). These assets are absent from the base registry.
local H = require("UEHelpers")
local folder = "/Game/Gameplay/Inventory/Items/Car/Internal/Gobbler/"

local function valid(o)
    return o ~= nil and type(o) ~= "boolean" and o:IsValid()
end

local function findFast(path)
    if PTNative_Find then
        local ok, obj = pcall(PTNative_Find, path)
        if ok and valid(obj) then return obj end
        return nil
    end
    local obj = StaticFindObject(path)
    return valid(obj) and obj or nil
end

local function mesh(path)
    path = path .. "." .. path:match("[^/]+$")
    local obj = findFast(path)
    if not valid(obj) then
        local ok, loaded = pcall(function()
            local sys = H.GetKismetSystemLibrary()
            return sys:LoadAsset_Blocking(sys:Conv_SoftObjPathToSoftObjRef(sys:MakeSoftObjectPath(path)))
        end)
        if ok and valid(loaded) then obj = loaded end
    end
    if valid(obj) then return obj end
    return nil
end

-- Cache asset lookup per map load so players without PT_Navigator.pak do not pay
-- repeated LoadAsset_Blocking / StaticFindObject stalls every 5 seconds.
local cached, checked, cachedMat = nil, false, nil
RegisterLoadMapPreHook(function()
    cached, checked, cachedMat = nil, false, nil
end)

local function assets()
    if checked then return cached end
    checked = true
    local body = mesh(folder .. "SK_CarPart_Internal_Gobbler_Basic_PT")
    if not body then cached = nil; return nil end
    local screen = mesh(folder .. "SK_CarPart_Internal_Gobbler_Screen_Basic_PT")
    local seat = mesh("/Game/Characters/PlayerCar/Art/Meshes/SM_PlayerCar_Interior_PT")
    local support = mesh("/Game/PacificTogether/PT_Navigator")
    if body and screen and seat and support then
        cached = { body = body, screen = screen, seat = seat, support = support }
    else
        cached = nil
    end
    return cached
end

-- Both unmodified slots have identity transforms in car space. The children include
-- the game's camera, collision, capsule, light, sound and anchor effects.
local function mount(car, a)
    local interior = car.Interior
    if not valid(interior) then return false end
    if not valid(interior.StaticMesh) or interior.StaticMesh:GetAddress() ~= a.seat:GetAddress() then
        if not valid(interior.StaticMesh) or not interior.StaticMesh:GetFullName():find("SM_PlayerCar_Interior_01", 1, true) then
            return false
        end
        interior:SetStaticMesh(a.seat)
    end
    -- pack.py patches LOD0 only; force LOD0 (index 1 in UE4) so the seat does not pop back at distance.
    pcall(function() interior:SetForcedLOD(1) end)

    local cls = StaticFindObject("/Script/Engine.StaticMeshComponent")
    for _, ref in ipairs(car:K2_GetComponentsByClass(cls) or {}) do
        local c = ref:get()
        if valid(c) and valid(c.StaticMesh) and c.StaticMesh:GetAddress() == a.support:GetAddress() then
            return true
        end
    end
    -- FBX import produced 100 UE units per study centimetre.
    local xf = {
        Translation = { X = 0, Y = 0, Z = 0 },
        Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
        Scale3D = { X = 0.01, Y = 0.01, Z = 0.01 },
    }
    local c = car:AddComponentByClass(cls, false, xf, false)
    if not valid(c) then return false end
    c:SetMobility(2)
    c:SetCollisionEnabled(0)
    c:SetCastShadow(false)
    c:SetStaticMesh(a.support)
    if not valid(cachedMat) then
        cachedMat = mesh("/Game/Characters/PlayerCar/Art/Materials/MI_PlayerCar_Plastic_Black")
    end
    if valid(cachedMat) then c:SetMaterial(0, cachedMat) end
    return true
end

local function place(car, actor, slot, screen)
    local a = assets()
    if not a then return false end
    if not (valid(a.body) and valid(a.screen) and valid(a.seat) and valid(a.support)) then
        cached, checked = nil, false
        return false
    end
    local sk = actor:GetComponentByClass(StaticFindObject("/Script/Engine.SkeletalMeshComponent"))
    if not valid(sk) or not valid(sk.SkeletalMesh) then return false end
    local target = screen and a.screen or a.body
    if sk.SkeletalMesh:GetAddress() ~= target:GetAddress() then
        if not sk.SkeletalMesh:GetFullName():find("Basic_01$", 1) then return false end
        if not mount(car, a) then return false end
        sk:SetSkeletalMesh(target, false)
        sk:SetForcedLOD(1)
    end
    local scale = screen and 0.8 or 1
    local p = screen and { X = 35.62091, Y = -1.31980, Z = -13.039 } or { X = -80, Y = -40.25, Z = 46 }
    local r = screen and { Pitch = 12, Yaw = 4, Roll = 0 } or { Pitch = 0, Yaw = 0, Roll = 0 }
    slot:SetRelativeScale3D({ X = scale, Y = scale, Z = scale })
    slot:K2_SetRelativeLocationAndRotation(p, r, false, {}, true)
    return true
end

return { place = place }
