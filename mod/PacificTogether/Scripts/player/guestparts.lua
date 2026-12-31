-- Co-op tool harvesting & part durability sync (player car parts, wreck parts, and scrappable resources).
-- Pairs with the native BP_HealthComponent IsServer guards in PacificTogether.pak:
--   * Guest runs full native 60 FPS BP_HealthComponent damage, MagicHealthPoint, SE_Breaking_C, BreakHealth,
--     sparks, HUD health/break bar, and shatter VFX with ZERO ghost drops (TryDropHarvestablesOnDeath & DoCut
--     are skipped on NM_Client in the Blueprint itself).
--   * Guest forwards exact tool hits (including held tool archetype for T1/T2 harvest yield) at 60 Hz to Host
--     via g.parts.dmg, plus a residual-drift finisher g.parts.fin on local break.
--   * Host executes the real tool damage from a cached dummy harvester bound to a real ItemInstance of Guest's
--     held tool archetype, streams live 30 Hz (Health, BreakHealth, SE_Breaking_C, VisualDamage) back via
--     g.parts.hp, and pushes frame-0 shatter/removal via g.parts.broke + loot.notifyRemoved.
local UEHelpers = require("UEHelpers")
local common = require("common")
local safety = require("safety")
local net = require("net")
local car = require("car")
local loot = require("loot")
local ga = require("guestact")
local ids = require("ids")
local log = common.log

local M = {}
if os.getenv("PT_MUTATE") == "noguestparts" then
    log("PT|guestparts disabled")
    return M
end

local COMP = "/Game/Gameplay/Inventory/GenericItemProperties/Components/"
local HC_CLS = COMP .. "BP_HealthComponent.BP_HealthComponent_C"
local TOOL_CLS = "/Game/Gameplay/Inventory/Items/Tools/Scrapper/BP_Tool_Target_ItemHarvest_Scrapper.BP_Tool_Target_ItemHarvest_Scrapper_C"
local DEFAULT_SCRAPPER_ARCH = "/Game/Gameplay/Inventory/Items/Tools/Scrapper/IA_Tool_Target_ItemHarvest_Scrapper"
local SE_BREAKING_PATH = "/Game/Gameplay/StatusEffects/StatusEffects/Breaking/SE_Breaking.SE_Breaking_C"

local CLASSES = {
    Piercing_Scrapper = true,
    Impact_Hammer = true,
    Impact_HammerT2 = true,
    Prybar = true,
    Explosive_Cutter = true,
}

local VD_BURN = "Burn_2_859FDB90451C36BA2BE1468D46D216D4"
local VD_IMP  = "Impact_4_B885BEAA4EC53C0160CA52B674EFDAE2"
local VD_RAD  = "Radiation_6_C36787CB450DBA31C89F229816150CE4"

local function valid(o)
    return o ~= nil and o:IsValid() and not o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill)
end
local function guest() return common.netMode() == "client" and safety.active() end
local function host() return common.netMode() == "listen" and safety.active() end

local function healthCompOf(a)
    if not valid(a) then return nil end
    local cls = StaticFindObject(HC_CLS)
    if not valid(cls) then return nil end
    local list = a:K2_GetComponentsByClass(cls)
    return list and list[1] and list[1]:get() or nil
end

local function seBreakingClass()
    local c = StaticFindObject(SE_BREAKING_PATH)
    if not valid(c) then pcall(LoadAsset, SE_BREAKING_PATH); c = StaticFindObject(SE_BREAKING_PATH) end
    return valid(c) and c or nil
end

local function hasBreakingSE(inst)
    if not valid(inst) then return false end
    local sm = common.first("BP_StatusEffectManager_C")
    local cls = seBreakingClass()
    if not (valid(sm) and valid(cls)) then return false end
    local out = {}
    local ok = pcall(function() sm:HasStatusEffect(inst, cls, out) end)
    return ok and out.Has == true
end

local function setBreakingSE(inst, want)
    if not valid(inst) then return end
    local sm = common.first("BP_StatusEffectManager_C")
    local cls = seBreakingClass()
    if not (valid(sm) and valid(cls)) then return end
    local cur = hasBreakingSE(inst)
    if want and not cur then
        pcall(function() sm:AddItemStatusEffect(inst, cls) end)
    elseif not want and cur then
        pcall(function() sm:RemoveItemStatusEffect(inst, cls) end)
    end
end

local function readPartHealth(hc)
    if not valid(hc) then return nil end
    local t = { {}, {}, {}, {}, {}, {}, {}, {} }
    hc:GetHealth(t[1], t[2], t[3], t[4], t[5], t[6], t[7], t[8])
    local hp = t[1].Health or 0
    local maxHp = t[2].MaxHealth or 0
    local bh = t[6].BreakHealth
    if bh == nil then
        for i = 2, #t do if t[i].BreakHealth ~= nil then bh = t[i].BreakHealth; break end end
    end
    local mbh = t[7].MaxBreakHealth
    if mbh == nil then
        for i = 2, #t do if t[i].MaxBreakHealth ~= nil then mbh = t[i].MaxBreakHealth; break end end
    end
    local breaking = t[8].Breaking
    if breaking == nil then
        for i = 2, #t do if t[i].Breaking ~= nil then breaking = t[i].Breaking; break end end
    end
    if breaking == nil then breaking = hasBreakingSE(hc.Instance) end
    local vb, vi, vr = 0, 0, 0
    if PTNative_GetVisDmg then
        local nb, ni, nr = PTNative_GetVisDmg(hc:GetAddress())
        if nb ~= nil then vb, vi, vr = nb, ni or 0, nr or 0 end
    else
        pcall(function()
            local o = {}
            hc:GetVisualDamageValues(o)
            if o.VisDamage then
                vb = tonumber(o.VisDamage[VD_BURN]) or 0
                vi = tonumber(o.VisDamage[VD_IMP]) or 0
                vr = tonumber(o.VisDamage[VD_RAD]) or 0
            end
        end)
    end
    return hp, bh or 0, breaking and true or false, vb, vi, vr, maxHp, mbh or 0
end

-- Only the guest's reconstructed wreck parts. The template's baked wear stays
-- on the mesh; zero out ST_VisualDamage via native C++ (UE4SS Lua cannot write GUID-suffixed
-- UserDefinedStruct fields reliably and previously corrupted Burn/Impact/Rad into heavy black corrosion!).
function M.resetWreckOverlay(part, retinted)
    if not guest() or not valid(part) then return end
    local cls = StaticFindObject("/Game/Gameplay/Vehicles/Templates/BaseActors/BP_BaseTemplatePart.BP_BaseTemplatePart_C")
    if not valid(cls) or not part:IsA(cls) then return end
    local hc = healthCompOf(part)
    if not valid(hc) or not valid(hc.Instance) or not valid(part.ItemInstance)
        or hc.Instance:GetAddress() ~= part.ItemInstance:GetAddress() then return end
    if PTNative_SetVisDmg then
        PTNative_SetVisDmg(hc:GetAddress(), 0.0, 0.0, 0.0)
        return
    end
    if retinted then
        hc:BuildMaterialCache()
        hc:UpdateDamageVisuals()
    end
end

local function msgClass(short)
    local p = "/Game/Systems/Messages/MSG_Damage_Physical_" .. short .. ".MSG_Damage_Physical_" .. short .. "_C"
    local c = StaticFindObject(p)
    if not valid(c) then pcall(LoadAsset, p); c = StaticFindObject(p) end
    return valid(c) and c or nil
end

-- Host: cached hidden dummy tool actors per held tool archetype, each bound to a REAL ItemInstance so
-- BP_ItemHarvestableComponent:TryDropHarvestablesOnDeath reads exact T1/T2 HarvestSettings & HarvesterType!
local dummies = {} -- toolArch -> actor
local function sourceFor(toolArch)
    local archKey = (type(toolArch) == "string" and toolArch:sub(1, 6) == "/Game/") and toolArch or DEFAULT_SCRAPPER_ARCH
    local d = dummies[archKey]
    if valid(d) then return d end
    local world = UEHelpers.GetWorld()
    local gs = UEHelpers.GetGameplayStatics()
    local cls = StaticFindObject(TOOL_CLS)
    if not valid(cls) then pcall(LoadAsset, TOOL_CLS); cls = StaticFindObject(TOOL_CLS) end
    if not (valid(world) and valid(gs) and valid(cls)) then return nil end
    local xf = {
        Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
        Translation = { X = 0, Y = 0, Z = -50000 },
        Scale3D = { X = 1, Y = 1, Z = 1 },
    }
    local a = gs:BeginDeferredActorSpawnFromClass(world, cls, xf, 1, nil)
    if not valid(a) then return nil end
    local inst = nil
    pcall(function()
        local arch = ids.archetype(archKey) or ids.archetype(DEFAULT_SCRAPPER_ARCH)
        local lib = StaticFindObject("/Script/PenDriverInventory.Default__InventoryBlueprintLibrary")
        if valid(arch) and valid(lib) then
            inst = lib:CreateItemInstance(world, arch, 0)
        end
    end)
    if valid(inst) then
        pcall(function() a.Instance = inst end)
    end
    d = gs:FinishSpawningActor(a, xf)
    if not valid(d) then return nil end
    pcall(function()
        d:SetActorHiddenInGame(true)
        d:SetActorTickEnabled(false)
        if valid(inst) then
            d.Instance = inst
            if valid(d.BP_ItemHarvesterComponent) then
                d.BP_ItemHarvesterComponent.Instance = inst
            end
        end
    end)
    dummies[archKey] = d
    return d
end

local function targetByKindId(kind, id)
    if kind == "P" then return loot.actorOf(id) end
    local cm = car.carManager()
    return cm and car.manifestation(cm, id) or nil
end

local function dispatchToolDamage(kind, id, class, dmg, ht, ni, toolArch)
    local target = targetByKindId(kind, id)
    if not valid(target) then return false end
    local src = sourceFor(toolArch)
    local cls = msgClass(class)
    if not (cls and valid(src)) then return false end
    local msg = StaticConstructObject(cls, src)
    if not valid(msg) then return false end
    msg.Damage, msg.ToolDispatched = dmg, true
    local function set(k, v) pcall(function() msg[k] = v end) end
    if class == "Piercing_Scrapper" then set("IsDamageOverTime", true) end
    if tonumber(ht) then set("HarvesterType", tonumber(ht)) end
    if tonumber(ni) then set("Normalized Intensity", tonumber(ni)) end
    local bgu = StaticFindObject("/Script/PenDriverPro.Default__BlueprintGameUtilities")
    if not valid(bgu) then return false end
    bgu:GetMessageSystem(src):DispatchMessage(msg, target)
    if kind == "C" and car.markSlotHpDirty then
        car.markSlotHpDirty(id)
    end
    return true
end

-- Shared state & public coordination helpers ------------------------------------------------------------------------------

local fastWorldDirty = {}
local hostHpHooked, hostHpTryAt, hostHpSentAt = false, 0, 0
local lastGuestHit = {} -- host: "kind\tid" -> { class, toolArch, at }
local scrapAt = {}      -- guest: "kind\tid" -> os.clock()
local guestBroke = {}   -- guest: id -> os.clock() (prevents loot.lua from sending T|id on tool break)
local activeToolCache, activeToolAt = DEFAULT_SCRAPPER_ARCH, -10

function M.isScrapping(kind, id)
    local t = scrapAt[kind .. "\t" .. tostring(id)]
    return t ~= nil and (os.clock() - t) < 0.35
end

function M.wasBrokenByGuest(id)
    local t = guestBroke[tostring(id)]
    return t ~= nil and (os.clock() - t) < 5.0
end

local function getActiveToolArch()
    local now = os.clock()
    if now - activeToolAt < 0.2 then return activeToolCache end
    activeToolAt = now
    local res = DEFAULT_SCRAPPER_ARCH
    pcall(function()
        local mcm = common.first("BP_MainCharacterManager_C")
        if valid(mcm) then
            local oItem, oMan = {}, {}
            mcm:GetActiveItem(oItem, oMan)
            local it = oItem.Item
            if valid(it) and valid(it.Archetype) then
                local p = ids.path(it.Archetype)
                if type(p) == "string" and p:sub(1, 6) == "/Game/" then res = p end
            end
        end
    end)
    activeToolCache = res
    return res
end

-- Host network handlers ---------------------------------------------------------------------------------------------------

net.on("g.parts.heal", function(_, data)
    if not host() then return end
    local id, amount = data:match("^([^\t]*)\t(.*)$")
    amount = tonumber(amount)
    local a = loot.actorOf(id)
    if valid(a) and amount and amount > 0 and amount < 1000 then
        local hc = healthCompOf(a)
        if valid(hc) then
            hc:HealDamage(amount, false, {}, {}, {})
            fastWorldDirty[id] = true
            log("PT|parts heal P %s %.2f", id, amount)
        end
    end
end)

net.on("g.parts.dmg", function(_, data)
    if not host() or type(data) ~= "string" then return end
    local kind, id, class, dmgS, ht, ni, toolArch = data:match("^(%a)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t?(.*)$")
    local dmg = tonumber(dmgS)
    if not (kind and CLASSES[class] and dmg and dmg > 0 and dmg < 5000) then return end
    if toolArch == "" then toolArch = DEFAULT_SCRAPPER_ARCH end
    if dispatchToolDamage(kind, id, class, dmg, ht, ni, toolArch) then
        lastGuestHit[kind .. "\t" .. id] = { class = class, toolArch = toolArch, at = os.clock() }
        if kind == "P" then fastWorldDirty[id] = true end
    end
end)

-- Guest's part shattered locally: finish any small RTT / MagicHealthPoint residual on Host so drops spawn on the exact beat!
net.on("g.parts.fin", function(_, data)
    if not host() or type(data) ~= "string" then return end
    local kind, id, class, toolArch = data:match("^(%a)\t([^\t]*)\t([^\t]*)\t?(.*)$")
    if not (kind and CLASSES[class]) then return end
    if toolArch == "" then toolArch = DEFAULT_SCRAPPER_ARCH end
    local recent = lastGuestHit[kind .. "\t" .. id]
    if not recent or (os.clock() - recent.at) > 2.5 then return end
    local target = targetByKindId(kind, id)
    if not valid(target) then return end
    local hc = healthCompOf(target)
    if not valid(hc) then return end
    local ok, hp, bh, breaking, _, _, _, maxHp, maxBh = pcall(readPartHealth, hc)
    if not ok or hp == nil then return end
    local rem = math.max(0, hp) + math.max(0, maxBh - bh)
    local tol = math.max(25.0, (maxHp + maxBh) * 0.35)
    if rem > tol then
        log("PT|parts fin ignored %s %s rem=%.1f tol=%.1f", kind, id, rem, tol)
        return
    end
    pcall(function() hc.MagicHealthPointUsed = false end)
    -- If Health is still > 0 and part has BreakHealth, first take Health to 0 (enters SE_Breaking_C), then finish BreakHealth.
    if hp > 0.01 and maxBh > 0.01 then
        dispatchToolDamage(kind, id, class, hp + 1.0, "-", "-", toolArch)
        if valid(target) then
            pcall(function() hc.MagicHealthPointUsed = false end)
            dispatchToolDamage(kind, id, class, maxBh + 5.0, "-", "-", toolArch)
        end
    else
        dispatchToolDamage(kind, id, class, rem + 10.0, "-", "-", toolArch)
    end
    if kind == "P" then fastWorldDirty[id] = true end
    log("PT|parts fin %s %s %s rem=%.1f", kind, id, class, rem)
end)

-- Guest network handlers --------------------------------------------------------------------------------------------------

-- Guest receives 30 Hz live (Health, BreakHealth, SE_Breaking_C, VisualDamage) for world wreck parts & resources.
net.on("g.parts.hp", function(_, data)
    if not guest() or type(data) ~= "string" then return end
    for line in data:gmatch("[^\n]+") do
        local id, hS, bhS, brkS, bS, iS, rS = line:match("^([^|]+)|([^|]+)|([^|]+)|([01])|([^|]+)|([^|]+)|([^|]+)$")
        if not id then
            -- Legacy 6-field fallback
            id, hS, bhS, bS, iS, rS = line:match("^([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)$")
        end
        if id then
            local a = loot.actorOf(id)
            local hc = valid(a) and healthCompOf(a) or nil
            if valid(hc) then
                local h, bh = tonumber(hS), tonumber(bhS)
                local wantBrk = brkS == "1"
                local vb, vi, vr = tonumber(bS), tonumber(iS), tonumber(rS)
                pcall(function()
                    local ch, cbh, cbrk, cb, ci, cr = readPartHealth(hc)
                    local scrapping = M.isScrapping("P", id)
                    local hostAhead = (h and ch and h < ch - 0.5)
                        or (wantBrk and not cbrk)
                        or (wantBrk and cbrk and bh and cbh and bh > cbh + 0.5)
                    local didVis = false
                    if not scrapping or hostAhead then
                        if brkS ~= nil and wantBrk ~= cbrk then
                            setBreakingSE(hc.Instance, wantBrk)
                            didVis = true
                        end
                        if h and (not ch or math.abs(ch - h) > 0.05) then
                            hc:SetHealth(h)
                            didVis = true
                        end
                        if bh and (not cbh or math.abs(cbh - bh) > 0.05) then
                            hc:SetBreakHealth(bh)
                            didVis = true
                        end
                    end
                    -- Wreck template parts (BP_BaseTemplatePart) do not render MLB_Damage on Host unless explicitly damaged;
                    -- never force PTNative_SetVisDmg onto wreck parts here (prevents blackened/over-corroded wrecks on Guest).
                    local tpCls = StaticFindObject("/Game/Gameplay/Vehicles/Templates/BaseActors/BP_BaseTemplatePart.BP_BaseTemplatePart_C")
                    local isWreckPart = valid(tpCls) and a:IsA(tpCls)
                    if not isWreckPart and vb and vi and vr and (math.abs(cb - vb) > 0.001 or math.abs(ci - vi) > 0.001 or math.abs(cr - vr) > 0.001) then
                        if PTNative_SetVisDmg then
                            PTNative_SetVisDmg(hc:GetAddress(), vb, vi, vr)
                        else
                            local t = {}
                            hc:GetVisualDamageValues(t)
                            if t.VisDamage then
                                t.VisDamage[VD_BURN], t.VisDamage[VD_IMP], t.VisDamage[VD_RAD] = vb, vi, vr
                                hc:SetVisualDamageValues(t.VisDamage)
                            else
                                hc:SetVisualDamageValues({ [VD_BURN] = vb, [VD_IMP] = vi, [VD_RAD] = vr })
                            end
                            hc:BuildMaterialCache()
                            hc:UpdateDamageVisuals()
                        end
                    elseif didVis and not isWreckPart then
                        hc:UpdateDamageVisuals()
                    end
                end)
            end
        end
    end
end)

-- Remote break VFX/SFX on Guest when Host (or another player) shatters a wreck part or resource.
net.on("g.parts.broke", function(_, id)
    if not guest() or type(id) ~= "string" or id == "" then return end
    if M.wasBrokenByGuest(id) then return end
    local a = loot.actorOf(id)
    if not valid(a) then return end
    pcall(function()
        local hc = healthCompOf(a)
        local bfl = StaticFindObject("/Game/Gameplay/Inventory/Blueprints/BFL_ItemUtils.Default__BFL_ItemUtils_C")
        if valid(bfl) then
            local inst = (valid(hc) and valid(hc.Instance)) and hc.Instance or a.ItemInstance
            bfl:CreateItemDeathObject(a, inst, 0, valid(hc) and hc or a)
        end
        if valid(hc) and valid(hc.DeathEvent) then
            local ak = StaticFindObject("/Script/AkAudio.Default__AkGameplayStatics")
            if valid(ak) then
                ak:PostEventAtLocation(hc.DeathEvent, a:K2_GetActorLocation(), { Pitch = 0, Yaw = 0, Roll = 0 }, "", hc)
            end
        end
    end)
end)

-- Guest local damage capture & break hooks --------------------------------------------------------------------------------

local acc = {}      -- "kind\tid\tclass" -> { dmg, ht, ni, tool }
local lastHit = {}  -- "kind\tid" -> { class, tool, at }
local hitTarget

RegisterLoadMapPreHook(function()
    hitTarget, dummies, acc, lastHit, fastWorldDirty, lastGuestHit, scrapAt, guestBroke = nil, {}, {}, {}, {}, {}, {}, {}
    activeToolCache, activeToolAt = DEFAULT_SCRAPPER_ARCH, -10
end)

local function targetOf(owner)
    if hitTarget and os.clock() < hitTarget.untilAt and valid(owner) and hitTarget.actor.key == common.identity(owner) then
        return hitTarget.kind, hitTarget.id
    end
    local id = loot.idOf(owner)
    local kind = "P"
    if not id then kind, id = "C", ga.slotOf and ga.slotOf(owner) end
    local lease = id and common.lease(owner)
    if lease then
        hitTarget = { actor = lease, kind = kind, id = id, untilAt = os.clock() + 0.2 }
        return kind, id
    end
end

local function mine(msg)
    local short = msg:GetClass():GetFName():ToString():match("^MSG_Damage_Physical_(.+)_C$")
    return short and CLASSES[short] and short
end

local function flushAcc()
    for key, e in pairs(acc) do
        net.toHost("g.parts.dmg", string.format("%s\t%.4f\t%s\t%s\t%s", key, e.dmg, e.ht, e.ni, e.tool))
    end
    acc = {}
end

-- Observe Guest's native tool hits WITHOUT modifying m.Damage!
-- Native BP_HealthComponent runs full 60 FPS Health/BreakHealth/HUD bar/VFX, while our pak patch
-- skips TryDropHarvestablesOnDeath/DoCut on NM_Client so ZERO ghost loot ever spawns.
local function onGuestDamagePre(self, msg)
    if not guest() then return end
    local hc, m = self:get(), msg:get()
    if not (valid(hc) and valid(m)) then return end
    local short = mine(m)
    if not short then return end
    local kind, id = targetOf(hc:GetOwner())
    if not kind then return end
    local dmg = m.Damage
    if not dmg or dmg <= 0 then return end
    local ht, ni = "-", "-"
    pcall(function() ht = tostring(m.HarvesterType) end)
    pcall(function() ni = tostring(m["Normalized Intensity"]) end)
    local tool = getActiveToolArch()
    local k = table.concat({ kind, id, short }, "\t")
    local tid = kind .. "\t" .. id
    scrapAt[tid] = os.clock()
    lastHit[tid] = { class = short, tool = tool, at = os.clock() }
    local e = acc[k] or { dmg = 0 }
    e.dmg, e.ht, e.ni, e.tool = e.dmg + dmg, ht, ni, tool
    acc[k] = e
end

local function onGuestBreak(self, isHealthZero)
    if not guest() then return end
    local hc = self:get()
    local owner = valid(hc) and hc:GetOwner() or nil
    if not valid(owner) then return end
    local kind, id = targetOf(owner)
    if not kind then return end
    if isHealthZero then
        local ok, _, _, _, _, _, _, _, maxBh = pcall(readPartHealth, hc)
        if not ok or (maxBh and maxBh > 0.01) then return end
    end
    local tid = kind .. "\t" .. id
    local lh = lastHit[tid]
    if not lh or (os.clock() - lh.at) > 1.5 then return end
    if kind == "P" then guestBroke[id] = os.clock() end
    flushAcc()
    net.toHost("g.parts.fin", string.format("%s\t%s\t%s\t%s", kind, id, lh.class, lh.tool))
    log("PT|parts guest broke %s %s (%s)", kind, id, lh.class)
end

-- Fast 16 ms (60 Hz) loop: flushes Guest tool hits immediately, streams Host HP at 30 Hz + frame-0 breaks.
local hooked, hookTryAt = false, 0
LoopInGameThreadWithDelay(16, function()
    if host() then
        if not hostHpHooked and os.clock() - hostHpTryAt >= 1 and valid(car.theCar(true)) and valid(FindFirstOf("BP_HealthComponent_C")) then
            hostHpTryAt = os.clock()
            local okAny = false
            for _, fn in ipairs({ "ModifyHealth", "SetHealth", "SetBreakHealth", "TakeDamage", "HealDamage", "SetVisualDamageValues", "IncrementVisualDamageValues" }) do
                if pcall(RegisterHook, HC_CLS .. ":" .. fn, function(self)
                    if not host() or #net.guests() == 0 then return end
                    local hc = self:get()
                    local owner = valid(hc) and hc:GetOwner() or nil
                    if valid(owner) then
                        local id = loot.idOf(owner)
                        if id then fastWorldDirty[id] = true end
                    end
                end) then okAny = true end
            end
            local function hostBrokeCb(self, isHealthZero)
                if not host() or #net.guests() == 0 then return end
                local hc = self:get()
                local owner = valid(hc) and hc:GetOwner() or nil
                if not valid(owner) then return end
                if isHealthZero then
                    local ok, _, _, _, _, _, _, _, maxBh = pcall(readPartHealth, hc)
                    if not ok or (maxBh and maxBh > 0.01) then return end
                end
                local id = loot.idOf(owner)
                if id then
                    fastWorldDirty[id] = nil
                    net.toGuests("g.parts.broke", id)
                    if loot.notifyRemoved then
                        common.defer(0, function() if host() then loot.notifyRemoved(id) end end)
                    end
                end
            end
            for _, fn in ipairs({ "HandleBroken", "HandleCut" }) do
                pcall(RegisterHook, HC_CLS .. ":" .. fn, function(self) pcall(hostBrokeCb, self, false) end)
            end
            pcall(RegisterHook, HC_CLS .. ":HandleHealthZero", function(self) pcall(hostBrokeCb, self, true) end)
            hostHpHooked = okAny
        end
        local nowT = os.clock()
        if next(fastWorldDirty) and #net.guests() > 0 and nowT - hostHpSentAt >= 0.032 then
            hostHpSentAt = nowT
            local batch = fastWorldDirty
            fastWorldDirty = {}
            local rows = {}
            for id in pairs(batch) do
                local a = loot.actorOf(id)
                local hc = valid(a) and healthCompOf(a) or nil
                if valid(hc) then
                    local ok, h, bh, brk, vb, vi, vr = pcall(readPartHealth, hc)
                    if ok and h then
                        rows[#rows + 1] = string.format("%s|%.1f|%.1f|%d|%.4f|%.4f|%.4f", id, h, bh or 0, brk and 1 or 0, vb or 0, vi or 0, vr or 0)
                    end
                end
            end
            if #rows > 0 then net.toGuests("g.parts.hp", table.concat(rows, "\n")) end
        end
        return
    end
    if not guest() then acc = {}; return end
    if not hooked and os.clock() - hookTryAt >= 1 and valid(car.theCar(false)) then
        hookTryAt = os.clock()
        if valid(FindFirstOf("BP_HealthComponent_C")) then
            local okDmg = pcall(RegisterHook, HC_CLS .. ":Process Damage Message", function(...)
                local ok, err = pcall(onGuestDamagePre, ...)
                if not ok then log("PT|error guestparts pre %s", tostring(err)) end
            end, function() end)
            pcall(RegisterHook, HC_CLS .. ":HandleBroken", function(self) pcall(onGuestBreak, self, false) end)
            pcall(RegisterHook, HC_CLS .. ":HandleCut", function(self) pcall(onGuestBreak, self, false) end)
            pcall(RegisterHook, HC_CLS .. ":HandleHealthZero", function(self) pcall(onGuestBreak, self, true) end)
            hooked = okDmg
            if hooked then log("PT|guestparts hooked") end
        end
    end
    if next(acc) then flushAcc() end
end)

return M
