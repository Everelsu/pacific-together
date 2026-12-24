-- Verify that a real first-aid interaction animates the other client's cabinet.
return function(T)
    local S = require("scenarios.sessionlib")(T)
    local function aid() return T.first("BP_Garage_FirstAid_T1_C") end
    local function leg(key)
        for _, widget in ipairs(FindAllOf("UMG_RouteShape_Leg_C") or {}) do
            if widget:IsValid() and widget.LegState:IsValid() and widget.LegState.ShapeLeg:IsValid()
                and widget.QuestIcon:IsValid() then
                local name = widget.LegState.ShapeLeg:GetFName():ToString()
                if not key or key == name then return widget, name end
            end
        end
    end
    local ready, seen, injected, cleaned = false, false, false, false
    local function poll()
        local key
        repeat
            key = PTNative_MsgPoll("t.aid.")
            if key == "t.aid.ready" then ready = true end
            if key == "t.aid.seen" then seen = true end
            if key == "t.aid.injected" then injected = true end
            if key == "t.aid.cleaned" then cleaned = true end
        until not key
    end
    if T.ROLE == "host" then
        local steps = T.loadFixture("garage")
        steps[#steps + 1] = {check="guest_ready",timeout=120,cond=function()
            poll()
            return ready and S.guestChar() ~= nil and aid() ~= nil
        end}
        steps[#steps + 1] = {run=function()
            require("UEHelpers").GetGameplayStatics():SetGamePaused(T.world(),false)
            local station = aid()
            station:BndEvt__Highlight_K2Node_ComponentBoundEvent_1_OnHighlightInteract__DelegateSignature(station.Highlight,nil)
        end}
        steps[#steps + 1] = {check="host_aid_timeline",timeout=3,cond=function() return aid().Door:IsPlaying() end}
        steps[#steps + 1] = {check="guest_saw_aid",timeout=15,cond=function() poll(); return seen end}
        steps[#steps + 1] = {run=function()
            local pm=T.first("BP_ProgressionManager_C")
            pm["Open Map UI"](pm)
        end}
        steps[#steps + 1] = {check="host_board_ready",timeout=10,cond=function() return leg()~=nil end}
        local selected
        steps[#steps + 1] = {run=function()
            local name
            selected,name=leg()
            selected.QuestIcon:SetVisibility(1)
            PTNative_MsgToGuest(S.remotePCs()[1]:GetAddress(),"t.map.extra",name)
        end}
        steps[#steps + 1] = {check="host_has_one_less_marker",timeout=12,cond=function()
            poll()
            return injected and cleaned and selected and not selected.QuestIcon:IsVisible()
        end}
        return steps
    end
    local extra
    return {
        T.onMap("RB_MainMenu",90),
        {check="joined",timeout=120,cond=function() return T.netMode()=="client" and T.cls(T.myPawn())==T.CHAR and aid()~=nil end},
        {run=function()
            local pc=T.localPC()
            LoopInGameThreadWithDelay(50,function()
                local a=aid()
                if not seen and a and a.Door:IsPlaying() then
                    seen=true
                    PTNative_MsgToHost(pc:GetAddress(),"t.aid.seen","")
                end
            end)
            PTNative_MsgToHost(pc:GetAddress(),"t.aid.ready","")
        end},
        {check="client_aid_timeline",timeout=40,cond=function() return seen end},
        {check="guest_board_ready",timeout=12,cond=function()
            local kind, name=PTNative_MsgPoll("t.map.")
            if kind then extra=name end
            return extra~=nil and leg(extra)~=nil
        end},
        {run=function()
            local widget=leg(extra)
            local pc=T.localPC()
            widget.QuestIcon:SetVisibility(0)
            assert(widget.QuestIcon:IsVisible())
            PTNative_MsgToHost(pc:GetAddress(),"t.aid.injected","")
        end},
        {check="guest_extra_marker_removed",timeout=10,cond=function() return not leg(extra).QuestIcon:IsVisible() end},
        {run=function() PTNative_MsgToHost(T.localPC():GetAddress(),"t.aid.cleaned","") end},
    }
end
