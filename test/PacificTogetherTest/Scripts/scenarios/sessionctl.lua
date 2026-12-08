-- S8 session management: F9 Session submenu shows status, host can close the session to new joins,
-- kick a connected guest cleanly, and reopen the session.
-- Run: tools/run-test.ps1 -Scenario sessionctl -Fixture garage -Headless
return function(T)
    local L = require("scenarios.sessionlib")(T)

    local function cardTitle()
        for _, t in ipairs(FindAllOf("TextBlock") or {}) do
            if t:IsValid() and t:GetFName():ToString() == "PTCardTitle" then
                local frame
                for _, b in ipairs(FindAllOf("Border") or {}) do
                    if b:IsValid() and b:GetFName():ToString() == "PTCardFrame" then frame = b; break end
                end
                if frame and frame:GetVisibility() == 3 then return t:GetText():ToString() end
            end
        end
        return nil
    end

    if T.ROLE == "host" then
        local steps = {}
        local function add(s) steps[#steps + 1] = s end
        for _, s in ipairs(T.loadFixture("garage")) do add(s) end
        add({ check = "host_listen", timeout = 60, cond = function() return T.netMode() == "listen" and T.listening() end })
        add({ check = "host_guest_in", timeout = 240, cond = function() return L.guestChar() ~= nil and T.pcs() == 2 end })
        add({ wait = 3 })
        add({ run = function() T.console("ptrescue session") end })
        add({ check = "host_session_menu_shown", timeout = 10, cond = function() return cardTitle() == "SESSION" end })
        add({ run = function() T.console("ptrescue menu") end })
        add({ run = function() T.console("ptrescue close") end })
        add({ wait = 1 })
        add({ run = function() T.console("ptrescue kick 1") end })
        add({ check = "host_guest_kicked", timeout = 30, cond = function() return L.guestChar() == nil and T.pcs() == 1 end })
        add({ run = function() T.console("ptrescue open") end })
        add({ check = "host_still_listening", timeout = 15, cond = L.holds(5, function() return T.netMode() == "listen" and T.listening() and T.pcs() == 1 end) })
        return steps
    end

    return {
        T.onMap("RB_MainMenu", 90),
        { check = "client_in_garage", timeout = 400, cond = function() return T.netMode() == "client" and T.map() == "RB_Garage" and T.cls(T.myPawn()) == T.CHAR end },
        { check = "client_kicked_to_menu", timeout = 90, cond = function() return T.map() == "RB_MainMenu" end },
        { wait = 3 },
    }
end
