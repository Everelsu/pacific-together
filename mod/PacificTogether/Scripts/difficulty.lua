-- Host-authoritative Gameplay Difficulty & Preset sync + Guest lock.
--   * Host streams its UDrivingGameUserSettings gameplay/difficulty preset & sliders to Guests (g.world.diff).
--   * Guest snapshots its own single-player difficulty settings before applying the Host's (without writing to disk!),
--     locks UMG_SettingsPage_Gameplay_C controls while in co-op, and restores its own single-player difficulty
--     cleanly when leaving the co-op session!
local common = require("common")
local net = require("net")
local safety = require("safety")
local log = common.log

local M = {}

local function valid(o) return o ~= nil and o:IsValid() and not o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) end
local function userSettings()
    local u = FindFirstOf("DrivingGameUserSettings")
    return valid(u) and u or nil
end

-- Exact gameplay/difficulty properties from UMG_SettingsPage_Gameplay.uasset (never touches Graphics/Audio/Controls/Language!)
local BOOL_KEYS = {
    "AmbientRadiationAlwaysOn", "EquippedCarPartsNoBreak", "HazardsNoBounce", "HazardsNoGrab",
    "IroncarMode", "TrunkBonkInstantKills", "bAutoFillResourcesOnReturn", "bBlockHarmfulStatusEffects",
    "bDisableFatigueEffects", "bDisableGatewayStorms", "bDisableInstabilityStorms", "bEnableAmbientDamage",
    "bEnableDamage", "bEnableEmergencyGasCan", "bEnableHazards", "bEnableInfiniteGas",
    "bEnablePlayerDamage", "bEnablePlayerDeath", "bFreeQuirkGuesses", "bFreeQuirkHints",
    "bFreeRepairOnSuccessfulReturn", "bHeadlightsWorkWithoutBattery", "bInfiniteCosmetics",
    "bInvisibleRadiation", "bInvulnerableToAmbientDamageWhileInMenus", "bKeepCraftedItemsOnDeath",
    "bQuirkConsistency", "bRainAffectsDriving", "bRetainFuelCan", "bTODFasterNights",
}
local NUM_KEYS = {
    "AbandonRunConsequences", "CarMaintenanceItemCraftingRequirement", "CarProtectionMode",
    "HardcoreMode", "QuirkFrequency",
    "AnchorEnergyResearchCostScale", "AtmosphericShiftSizeScale", "BatteryConsumptionScale",
    "BlownGasketSeverityScale", "CarAcidDamageScale", "CarElectricalDamageScale",
    "CarEnginePowerScale", "CarExplosiveDamageScale", "CarHandlingScale", "CarImpactDamageScale",
    "CarMaintenanceItemsCraftingCostScale", "CarPartCraftingCostScale", "CarRadiationDamageScale",
    "CarTeleportCostScale", "ExitStormCollapseSpeedScale", "FatigueRateScale",
    "FlatTireSeverityScale", "FuelConsumptionScale", "FuelSpawnAmountScale",
    "GarageStationCraftingCostScale", "GatewayStormSpeedScale", "InstabilityAmountScale",
    "InstabilityStormSpeedScale", "InstabilityStormStartTimerScale", "MudSeverityScale",
    "OffroadSeverityScale", "PlayerAcidDamageScale", "PlayerElectricalDamageScale",
    "PlayerExplosiveDamageScale", "PlayerImpactDamageScale", "PlayerRadiationDamageScale",
    "RockyCarDamageScale", "RockyPlayerDamageScale", "SummonGatewayRadiusScale",
    "SwampCarDamageScale", "SwampPlayerDamageScale", "ToolCraftingCostScale", "WaterSeverityScale",
}

local function snapshot(u)
    local out = {}
    pcall(function()
        local p = u.ActiveGamePresetName
        if p ~= nil then
            local s = type(p) == "string" and p or (p.ToString and p:ToString() or tostring(p))
            out.ActiveGamePresetName = s
        end
    end)
    for _, k in ipairs(BOOL_KEYS) do
        local ok, v = pcall(function() return u[k] end)
        if ok and type(v) == "boolean" then out[k] = v end
    end
    for _, k in ipairs(NUM_KEYS) do
        local ok, v = pcall(function() return u[k] end)
        if ok and type(v) == "number" then out[k] = v end
    end
    return out
end

local function encode(tbl)
    local parts = {}
    if tbl.ActiveGamePresetName then
        parts[#parts + 1] = "S:ActiveGamePresetName=" .. tbl.ActiveGamePresetName:gsub("[|\r\n=]", "")
    end
    for _, k in ipairs(BOOL_KEYS) do
        if tbl[k] ~= nil then parts[#parts + 1] = "B:" .. k .. "=" .. (tbl[k] and "1" or "0") end
    end
    for _, k in ipairs(NUM_KEYS) do
        if tbl[k] ~= nil then parts[#parts + 1] = string.format("N:%s=%.4g", k, tbl[k]) end
    end
    return table.concat(parts, "|")
end

local function decode(data)
    local tbl = {}
    for entry in (data or ""):gmatch("[^|]+") do
        local t, k, v = entry:match("^([SBN]):([^=]+)=(.*)$")
        if t == "S" then tbl[k] = v
        elseif t == "B" then tbl[k] = (v == "1")
        elseif t == "N" then
            local n = tonumber(v)
            if n then tbl[k] = n end
        end
    end
    return tbl
end

local skippedKeys = {}
local lastApplyAt = 0

local function applyTable(u, tbl, allowApplyCall)
    local changed = 0
    for k, want in pairs(tbl) do
        if not skippedKeys[k] then
            local okCur, cur = pcall(function() return u[k] end)
            if okCur and cur ~= nil then
                if k == "ActiveGamePresetName" then
                    local cs = type(cur) == "string" and cur or (cur.ToString and cur:ToString() or tostring(cur))
                    if cs ~= want then
                        local ok = pcall(function() u[k] = FName(want) end)
                        local _, after = pcall(function() return u[k] end)
                        local as = after and (type(after) == "string" and after or (after.ToString and after:ToString() or tostring(after))) or ""
                        if not ok or as ~= want then
                            pcall(function() u[k] = want end)
                            _, after = pcall(function() return u[k] end)
                            as = after and (type(after) == "string" and after or (after.ToString and after:ToString() or tostring(after))) or ""
                        end
                        if as == want then changed = changed + 1 else skippedKeys[k] = true end
                    end
                elseif type(want) == "boolean" then
                    if (cur == true) ~= want then
                        pcall(function() u[k] = want end)
                        local _, after = pcall(function() return u[k] end)
                        if (after == true) == want then changed = changed + 1 else skippedKeys[k] = true end
                    end
                elseif type(want) == "number" then
                    if type(cur) == "number" and math.abs(cur - want) > 1e-3 then
                        pcall(function() u[k] = want end)
                        local _, after = pcall(function() return u[k] end)
                        if type(after) == "number" and math.abs(after - want) <= 1e-3 then
                            changed = changed + 1
                        else
                            skippedKeys[k] = true
                        end
                    end
                end
            end
        end
    end
    if changed > 0 and (allowApplyCall or os.clock() - lastApplyAt > 5) then
        lastApplyAt = os.clock()
        pcall(function() u:ApplyNonResolutionSettings() end)
    end
    return changed
end

local savedLocal = nil
local hostState = nil
local lastSent, lastSentAt = nil, 0

local function lockGuestGameplayPage(locked)
    for _, page in ipairs(FindAllOf("UMG_SettingsPage_Gameplay_C") or {}) do
        if valid(page) then
            pcall(function()
                if valid(page.UMG_SettingsCategory) then page.UMG_SettingsCategory:SetIsEnabled(not locked) end
                if valid(page.UMG_Setting_Difficulty) then page.UMG_Setting_Difficulty:SetIsEnabled(not locked) end
                if valid(page.UMG_Sub_Preset) then page.UMG_Sub_Preset:SetIsEnabled(not locked) end
            end)
        end
    end
end

net.on("g.world.diff", function(_, data)
    if not safety.guest() or not data or data == "" then return end
    local u = userSettings()
    if not u then return end
    if not savedLocal then
        savedLocal = snapshot(u)
        log("PT|diff saved guest local gameplay settings (%s)", tostring(savedLocal.ActiveGamePresetName))
    end
    hostState = decode(data)
    skippedKeys = {}
    local n = applyTable(u, hostState, true)
    lockGuestGameplayPage(true)
    if n > 0 then
        log("PT|diff applied %d host gameplay difficulty setting(s) (preset=%s)", n, tostring(hostState.ActiveGamePresetName))
    end
end)

-- Host: broadcast difficulty settings whenever changed or every 15 s (so late joiners always sync immediately).
-- Guest: keep Gameplay Settings page locked and revert any local override; restore local settings on disconnect!
LoopInGameThreadWithDelay(1500, function()
    local ok, err = pcall(function()
        local mode = common.netMode()
        local u = userSettings()
        if not u then return end

        if mode == "listen" and #net.guests() > 0 then
            local enc = encode(snapshot(u))
            if enc ~= lastSent or os.clock() - lastSentAt > 15 then
                lastSent, lastSentAt = enc, os.clock()
                net.toGuests("g.world.diff", enc)
            end
            return
        end

        if mode == "client" and safety.active() then
            lockGuestGameplayPage(true)
            if hostState then
                local n = applyTable(u, hostState)
                if n > 0 then log("PT|diff enforced %d host gameplay difficulty setting(s)", n) end
            end
            return
        end

        -- Returned to standalone / main menu: restore guest's own single-player settings & unlock UI!
        if savedLocal then
            skippedKeys = {}
            local n = applyTable(u, savedLocal, true)
            savedLocal, hostState = nil, nil
            lockGuestGameplayPage(false)
            log("PT|diff restored guest local gameplay settings (%d fields)", n)
        end
    end)
    if not ok then log("PT|error difficulty %s", tostring(err)) end
end)

RegisterLoadMapPreHook(function()
    lastSent = nil
end)

return M
