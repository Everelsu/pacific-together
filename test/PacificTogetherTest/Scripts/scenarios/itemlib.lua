-- Read production item formats without loading the shipping mod's timers or run log in the test Lua state.
return function(T)
    local modules = {}
    local function identity(o)
        if o and o:IsValid() and not o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) then
            return PTNative_ObjectIdentity(o:GetAddress())
        end
    end
    local common = {
        identity = identity, netMode = T.netMode,
        lease = function(o) local key = identity(o); return key and { object = o, key = key } end,
        resolve = function(l) return l and PTNative_ObjectMatches(l.key) and l.object or nil end,
    }
    local env = setmetatable({}, { __index = _G })
    env.require = function(name)
        if name == "common" then return common end
        if name ~= "itemlight" and name ~= "itemtint" then return require(name) end
        if not modules[name] then modules[name] = assert(loadfile("ue4ss/Mods/PacificTogether/Scripts/" .. name .. ".lua", "t", env))() end
        return modules[name]
    end
    return assert(loadfile("ue4ss/Mods/PacificTogether/Scripts/ids.lua", "t", env))()
end
