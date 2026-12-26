-- Weather, Storm & Garage/World Lights v3 (world_lights.lua):
--   1. BP_Garage_LightSwitch: instant bidirectional breaker flip (ThrowSwitchAnim + sfx_item_largeSwitch_on +
--      SwapVisuals) + BatteryCharger_KillPower / RestorePower flicker sync + initial power state on join.
--   2. Weather & Storm Director authority: prevents Guest's BP_ToDDirector from rolling independent mismatched
--      random weather events and relays Host's weather event triggers/clears immediately.
local common = require("common")
local safety = require("safety")
local net = require("net")

local M = { enabled = os.getenv("PT_MUTATE") ~= "noworldlights" }
if not M.enabled then return M end

local function live(o) return o ~= nil and o:IsValid() and not o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) end
local function fpath(o) return (o:GetFullName():gsub("^%S+ ", "")) end

local replaying = false
local hooked = {}
local guestWeatherPaused = false
local lastPowerSent = nil

RegisterLoadMapPreHook(function()
    guestWeatherPaused = false
    lastPowerSent = nil
end)

-- ====================================================================================================================
-- 1. GARAGE LIGHT SWITCH & POWER CYCLE SYNC
-- ====================================================================================================================

local LS_PATH = "/Game/Gameplay/CarGarage/PowerSwitch/BP_Garage_LightSwitch.BP_Garage_LightSwitch_C"
local LS_INT = "BndEvt__Highlight_K2Node_ComponentBoundEvent_0_OnHighlightInteract__DelegateSignature"

local function findLightSwitch()
    local a = FindFirstOf("BP_Garage_LightSwitch_C")
    return (live(a) and not fpath(a):find("/Engine/Transient", 1, true)) and a or nil
end

net.on("g.light.sw", function(pc, verb)
    if not safety.active() then return end
    local ls = findLightSwitch()
    if live(ls) then
        replaying = true
        pcall(function()
            if verb == "flip" then
                if live(ls.Highlight) then
                    ls.Highlight:InteractPressed(nil)
                    ls.Highlight:InteractReleased(nil)
                end
            elseif verb == "kill" then
                ls:BatteryCharger_KillPower()
            elseif verb == "restore" then
                ls:BatteryCharger_RestorePower()
            elseif verb == "on" then
                ls:SwapVisuals(true)
                if live(ls.Highlight) then ls.Highlight:SetActive(false, false) end
            elseif verb == "off" then
                ls:SwapVisuals(false)
                if live(ls.Highlight) then ls.Highlight:SetActive(true, false) end
            end
        end)
        replaying = false
    end
    if common.netMode() == "listen" and (verb == "flip" or verb == "kill" or verb == "restore") then
        for _, g in ipairs(net.guests()) do
            if not pc or g:GetAddress() ~= pc:GetAddress() then pcall(net.toGuest, g, "g.light.sw", verb) end
        end
    end
end)

-- ====================================================================================================================
-- 2. WEATHER DIRECTOR AUTHORITY (Host -> Guest instant weather clear/sync)
-- ====================================================================================================================

net.on("g.weather.ev", function(_, verb)
    if not safety.guest() then return end
    local dir = FindFirstOf("BP_ToDDirector_C")
    if not live(dir) then return end
    replaying = true
    pcall(function()
        if verb == "clear" then dir:ClearWeatherEvent() end
    end)
    replaying = false
end)

local function ensureHooks()
    local ls = findLightSwitch()
    if live(ls) then
        for _, spec in ipairs({
            { fn = LS_INT, verb = "flip" },
            { fn = "BatteryCharger_KillPower", verb = "kill" },
            { fn = "BatteryCharger_RestorePower", verb = "restore" },
        }) do
            local full = LS_PATH .. ":" .. spec.fn
            if not hooked[full] and StaticFindObject(full):IsValid() then
                hooked[full] = true
                pcall(RegisterHook, full, function()
                    if not safety.active() or replaying then return end
                    if common.netMode() == "listen" then
                        if #net.guests() > 0 then net.toGuests("g.light.sw", spec.verb) end
                    elseif safety.guest() and spec.verb == "flip" then
                        net.toHost("g.light.sw", spec.verb)
                    end
                end)
            end
        end
    end

    local clearFn = "/Game/Systems/Directors/BP_ToDDirector.BP_ToDDirector_C:ClearWeatherEvent"
    if not hooked[clearFn] and StaticFindObject(clearFn):IsValid() then
        hooked[clearFn] = true
        pcall(RegisterHook, clearFn, function()
            if not safety.active() or replaying then return end
            if common.netMode() == "listen" and #net.guests() > 0 then
                net.toGuests("g.weather.ev", "clear")
            end
        end)
    end
end

LoopInGameThreadWithDelay(1500, function()
    if not safety.active() then return end
    local mode = common.netMode()
    if mode ~= "listen" and mode ~= "client" then return end
    pcall(ensureHooks)

    -- Keep Guest's ToDDirector from rolling independent mismatched random weather events
    if mode == "client" and not guestWeatherPaused then
        local dir = FindFirstOf("BP_ToDDirector_C")
        if live(dir) then
            pcall(function()
                if dir.WeatherEventsPaused == false then
                    dir:ToggleWeatherEventsPaused()
                end
                guestWeatherPaused = true
            end)
        end
    end

    -- Host reconciles Garage LightSwitch initial power state on join
    if mode == "listen" and #net.guests() > 0 then
        local ls = findLightSwitch()
        if live(ls) and live(ls.PointLight_PowerOn) then
            local ok, on = pcall(function() return ls.PointLight_PowerOn:IsVisible() and true or false end)
            if ok then
                local st = on and "on" or "off"
                if st ~= lastPowerSent then
                    lastPowerSent = st
                    net.toGuests("g.light.sw", st)
                end
            end
        end
    end
end)

return M
