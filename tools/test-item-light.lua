local world, ticks, actorTicks = false, true, true
local it, actor, component = {}, {}, {}
local cls = { IsValid = function() return true end }
local function valid(o) return type(o) == "table" and o.IsValid and o:IsValid() and "alive" or nil end
local function object(o) o.IsValid = function() return true end; o.GetAddress = function() return 1 end; return o end
object(it); object(actor); object(component)
it.GetActorManifestation = function() return actor end
component.Instance, component.IsOn = it, false
component.IsLightOn = function(self, out) out.LightOn = self.IsOn end
component.SetOn = function(self) self.IsOn = true; ticks = true end
component.SetOff = function(self) self.IsOn = false; ticks = false end
component.UpdateLightProperties = function() end
component.SetComponentTickEnabled = function(_, on) ticks = on end
actor.K2_GetComponentsByClass = function() return {{get = function() return component end}} end
actor.IsA = function() return world end
actor.SetActorTickEnabled = function(_, on) actorTicks = on end
actor.GetClass = function() return {GetFName = function() return {ToString = function() return "BP_WorldItem_Flashlight_C" end} end} end
local env = setmetatable({
    StaticFindObject = function() return cls end,
    require = function(name)
        if name == "common" then return { identity = valid, netMode = function() return "client" end } end
        assert(name == "UEHelpers"); return {}
    end,
}, {__index = _G})
local M = assert(loadfile("mod/PacificTogether/Scripts/itemlight.lua", "t", env))()
assert(M.spec(it) == ":l0")
M.set(it, ":d300:l1")
assert(M.spec(it) == ":l1" and ticks and actorTicks, "local guest hand stopped draining")
world = true
M.set(it, ":d250:l1")
assert(not ticks and not actorTicks, "remote world copy still runs gameplay or drains durability")
M.set(it, ":d0:l0")
assert(M.spec(it) == ":l0" and not ticks)
M.set(it, ":d100")
assert(M.spec(it) == ":l0", "legacy item spec changed light state")
print("PASS item light: native state, own-hand drain, remote tick isolation, burnout and legacy specs")
