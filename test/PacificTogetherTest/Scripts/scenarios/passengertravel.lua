-- Both players use the actual doors, then travel without leaving their seats.
return function(T)
    local C = require("scenarios.carlib")(T)
    local S = require("scenarios.sessionlib")(T)
    local host = T.ROLE == "host"
    local steps = host and T.loadFixture("garage") or { T.onMap("RB_MainMenu",90) }
    local function step(run) steps[#steps + 1] = {run=run} end
    local function check(name, cond, timeout)
        steps[#steps + 1] = {check=name,cond=cond,timeout=timeout or 20}
    end
    local received = {}
    local function has(want)
        while true do
            local key=PTNative_MsgPoll("t.pass.")
            if not key then break end
            received[key]=true
        end
        return received["t.pass."..want]==true
    end
    local function send(key)
        local pc = host and S.remotePCs()[1] or T.localPC()
        if host then PTNative_MsgToGuest(pc:GetAddress(),"t.pass."..key,"")
        else PTNative_MsgToHost(pc:GetAddress(),"t.pass."..key,"") end
    end
    local function zone() return S.gameplay(T.map()) and T.map()~="RB_Garage" end
    local function seated(p, side)
        local c=C.car()
        if not (c and p and p:IsValid()) then return false end
        local parent=p:GetAttachParentActor()
        return parent:IsValid() and parent:GetAddress()==c:GetAddress()
            and C.toLocal(c,p:K2_GetActorLocation()).Y*side>20
    end
    local function entry(side)
        local c=C.car()
        local w=C.toWorld(c,C.v(56,side*175,50))
        T.myPawn():K2_SetActorLocation(w,false,{},true)
        local slot = side==1 and c.SLOT_FrontRightDoor or c.SLOT_FrontLeftDoor
        slot:GetItemActor({}):StartEntry(false)
    end
    if host then
        check("garage_guest",function() return T.map()=="RB_Garage" and S.guestChar()~=nil and has("ready") end,160)
        step(function()
            require("UEHelpers").GetGameplayStatics():SetGamePaused(T.world(),false)
            entry(-1)
        end)
        check("host_driver",function() return seated(T.myPawn(),-1) and T.first("BP_CarManager_C").PlayerCarState==1 end)
        step(function()
            local c=C.car()
            local w=C.toWorld(c,C.v(56,175,15))
            S.guestChar():K2_HandleSetCharacterLocation({ Rotation={X=0,Y=0,Z=0,W=1},
                Translation=w,Scale3D={X=1,Y=1,Z=1} },false,false)
            send("enter")
        end)
        check("both_seated_before_travel",function() return has("seated") and seated(S.guestChar(),1) and seated(T.myPawn(),-1) end,35)
        step(function()
            StaticFindObject("/Game/Systems/ScriptingLibraries/BFL_ProgressionHelpers.Default__BFL_ProgressionHelpers_C"):TravelToNextLeg(T.world())
        end)
        check("both_seated_after_travel",function() return zone() and has("camera") and seated(S.guestChar(),1) end,180)
    else
        check("joined_garage",function() return T.map()=="RB_Garage" and T.netMode()=="client" and T.cls(T.myPawn())==T.CHAR end,160)
        step(function() send("ready") end)
        check("enter_requested",function() return has("enter") end,70)
        step(function() entry(1) end)
        check("guest_passenger_before_travel",function() return seated(T.myPawn(),1) and T.first("BP_CarManager_C").PlayerCarState==1 end)
        step(function() send("seated") end)
        check("guest_passenger_after_travel",function() return zone() and T.netMode()=="client" and seated(T.myPawn(),1) end,150)
        local yaw, target
        step(function()
            local c,pc=C.car(),T.localPC()
            local ctrl=T.first("BP_Controller_PlayerCar_C")
            yaw=pc.PlayerCameraManager:GetCameraRotation().Yaw
            target=c.CameraControllerRotation_Target.Yaw
            T.log("PT|info passenger travel camera ref=%s ignored=%s", T.name(ctrl.PlayerCarReference), tostring(pc:IsLookInputIgnored()))
            for i=1,5 do C.callBP(ctrl,"InpAxisEvt_LookLeft/Right_K2Node_InputAxisEvent_6",10.0) end
        end)
        check("passenger_camera_rotates",function()
            local c,pc=C.car(),T.localPC()
            local angle=pc.PlayerCameraManager:GetCameraRotation().Yaw
            return seated(T.myPawn(),1) and pc:GetViewTarget():GetAddress()==c:GetAddress()
                and not pc:IsLookInputIgnored()
                and math.abs((c.CameraControllerRotation_Target.Yaw-target+180)%360-180)>1
                and math.abs((angle-yaw+180)%360-180)>2
        end,10)
        step(function() send("camera") end)
    end
    return steps
end
