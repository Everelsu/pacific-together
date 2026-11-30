-- Drive the game's reset director in each process. Stop is cancellation; the
-- director's separate success event must play the partner's completion effect.
return function(T)
    local L = require("scenarios.sessionlib")(T)
    local steps, received = {}, {}
    local function add(s) steps[#steps + 1] = s end
    local function say(k)
        local pc = T.ROLE == "host" and L.remotePCs()[1] or T.localPC()
        if T.ROLE == "host" then PTNative_MsgToGuest(pc:GetAddress(), "t.tpfx." .. k, "")
        else PTNative_MsgToHost(pc:GetAddress(), "t.tpfx." .. k, "") end
    end
    local function heard(k)
        while true do
            local kind = PTNative_MsgPoll("t.tpfx.")
            if not kind then break end
            received[kind] = true
        end
        return received["t.tpfx." .. k] == true
    end
    local function logged(needle)
        local f = assert(io.open("ue4ss/UE4SS.log", "rb"))
        local log = f:read("*a")
        f:close()
        return log:find(needle, 1, true) ~= nil
    end
    local function director() return assert(T.first("BP_CarResetDirector_C")) end
    if T.ROLE == "host" then
        for _, s in ipairs(T.loadFixture("zone")) do add(s) end
        add({check="guest_connected", timeout=120, cond=function() return L.guestChar() ~= nil end})
        add({check="guest_capabilities_ready", timeout=150, cond=function()
            return logged("PT|net baseline applied")
        end})
        add({run=function() director():Start() end})
        add({check="guest_saw_host_windup", timeout=20, cond=function() return heard("host_seen") end})
        add({run=function() director():Stop() end})
        add({check="guest_saw_cancel", timeout=20, cond=function() return heard("host_cancel") end})
        add({run=function() say("guest_start") end})
        add({check="host_saw_guest_windup", timeout=20, cond=function()
            return logged("PT|carteleport mirror started")
        end})
        add({run=function() say("guest_finish") end})
        add({check="host_saw_success", timeout=20, cond=function()
            return logged("(succ=true)")
        end})
    else
        add(T.onMap("RB_MainMenu", 90))
        add({check="joined_zone_as_guest", timeout=120, cond=function()
            return T.netMode()=="client" and T.map()=="Rural_Forest_Radio_Scylla_02"
        end})
        add({check="guest_saw_host_effects", timeout=150, cond=function()
            return logged("PT|carteleport mirror started") and T.first("BP_CarTeleportDestination_C") ~= nil
                and T.first("BP_CarTeleportOrigin_C") ~= nil
        end})
        add({run=function() say("host_seen") end})
        add({check="guest_saw_host_cancel", timeout=20, cond=function() return logged("(succ=false)") end})
        add({run=function() say("host_cancel") end})
        add({check="host_requested_guest_windup", timeout=20, cond=function() return heard("guest_start") end})
        add({run=function() director():Start() end})
        add({check="host_observed_guest_windup", timeout=20, cond=function() return heard("guest_finish") end})
        add({run=function() director():OnResetSuccessful(); director():Stop() end})
    end
    add({wait=4})
    return steps
end
