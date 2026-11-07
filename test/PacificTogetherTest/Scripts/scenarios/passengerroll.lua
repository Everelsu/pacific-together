-- Run in garage or zone; nocarlook must fail the rendered-camera orientation check.
return function(T)
    local L=require('scenarios.carlib')(T)
    local S=require('scenarios.sessionlib')(T)
    local K=StaticFindObject('/Script/Engine.Default__KismetMathLibrary')
    local got={}
    local function has(k)
        while true do local a,b=PTNative_MsgPoll('t.');if not a then break end;got[a]=b end
        return got[k]~=nil
    end
    local function send(k)
        if T.ROLE=='host' then PTNative_MsgToGuest(S.remotePCs()[1]:GetAddress(),k,'')
        else PTNative_MsgToHost(T.localPC():GetAddress(),k,'') end
    end
    local function attached(c) return c and c:GetAttachParentActor():IsValid() and c:GetAttachParentActor():GetAddress()==L.car():GetAddress() end
    local cameraParent
    local steps={};local function add(s)steps[#steps+1]=s end
    local poses={{Pitch=30,Yaw=45,Roll=115},{Pitch=85,Yaw=-170,Roll=175},{Pitch=-45,Yaw=150,Roll=-145},{Pitch=0,Yaw=0,Roll=0}}
    if T.ROLE=='host' then
        for _,s in ipairs(T.loadFixture((os.getenv('PT_FIXTURE')or'garage'):match('[^,]+')))do add(s)end
        add({check='guest_joined',timeout=180,cond=function()return S.guestChar()~=nil end})
        add({check='guest_ready',timeout=180,cond=function()return has('t.ready')end})
        add({check='passenger_seated',timeout=30,cond=function()return attached(S.guestChar())end})
        add({run=function()L.forcePossess(L.car(),T.myPawn())end})
        add({check='host_driving',timeout=15,cond=function()return L.possessing(L.car())end})
        add({check='characters_always_relevant',timeout=5,cond=function()
            for _,c in ipairs(FindAllOf('BaseCharacter')or{})do if T.inWorld(c)and not c.bAlwaysRelevant then return false end end
            return true
        end})
        add({run=function() L.car().Chassis:SetSimulatePhysics(false) end})
        for i,r in ipairs(poses)do
            add({run=function()L.car():K2_SetActorRotation(r,true);T.log('PT|info roll host car=%s',L.car():GetFullName());send('t.roll.'..i)end})
            add({check='guest_roll_'..i,timeout=25,cond=function()return has('t.roll.ok.'..i)end})
        end
        add({check='passenger_exited',timeout=40,cond=function()return has('t.exit.ok')and not attached(S.guestChar())end})
    else
        add(T.onMap('RB_MainMenu',90))
        add({check='client_joined',timeout=240,cond=function()return T.netMode()=='client'and L.car()and T.cls(T.myPawn())==T.CHAR end})
        add({run=function()T.intent('g.net.testready','')end})
        add({check='baseline_ready',timeout=180,cond=function()return has('t.baseline')end})
        add({run=function()cameraParent=T.myPawn().FP_Camera.AttachParent:GetFullName();send('t.ready');T.intent('g.car.enter','')end})
        add({check='passenger_seated',timeout=40,cond=function()return attached(T.myPawn())end})
        add({run=function()T.localPC():SetControlRotation({Pitch=12,Yaw=28,Roll=0})end})
        for i,r in ipairs(poses)do
            local stable=0
            add({check='camera_and_body_follow_roll_'..i,timeout=20,cond=function()
                if not has('t.roll.'..i)then return false end
                local car,pc=L.car(),T.localPC()
                local expected=car.FirstPersonCamera:K2_GetComponentRotation()
                local view=pc.PlayerCameraManager:GetCameraRotation()
                local up,actual=K:GetUpVector(expected),K:GetUpVector(view)
                local f,g=K:GetForwardVector(expected),K:GetForwardVector(view)
                local body=T.myPawn().RootComponent.RelativeRotation
                local cr=car:K2_GetActorRotation()
                local aligned=K:Dot_VectorVector(K:GetUpVector(cr),K:GetUpVector(r))>0.999
                local ok=aligned and pc:GetViewTarget():GetAddress()==car:GetAddress() and up.X*actual.X+up.Y*actual.Y+up.Z*actual.Z>0.999
                    and f.X*g.X+f.Y*g.Y+f.Z*g.Z>0.999 and math.abs(body.Pitch)+math.abs(body.Roll)+math.abs(body.Yaw)<0.1
                stable=ok and stable+1 or 0
                T.log('PT|info roll %d car=%.1f,%.1f,%.1f body=%.1f,%.1f,%.1f view=%.1f,%.1f,%.1f expected=%.1f,%.1f,%.1f',i,cr.Pitch,cr.Yaw,cr.Roll,body.Pitch,body.Yaw,body.Roll,view.Pitch,view.Yaw,view.Roll,expected.Pitch,expected.Yaw,expected.Roll)
                if stable>=5 then send('t.roll.ok.'..i);return true end
                return false
            end})
        end
        add({check='remote_body_drawn',timeout=10,cond=function()
            for _,c in ipairs(FindAllOf('BaseCharacter')or{})do
                if T.inWorld(c)and c:GetAddress()~=T.myPawn():GetAddress()and not c.bHidden and c.Mesh.bVisible and S.drawn(c)then return true end
            end
            return false
        end})
        add({run=function()T.intent('g.car.exit','')end})
        add({check='walking_camera_restored',timeout=25,cond=function()
            local me=T.myPawn()
            return not attached(me)and me.FP_Camera.bUsePawnControlRotation and me.FP_Camera.AttachParent:GetFullName()==cameraParent and me.CharacterMovement.MovementMode==1
        end})
        add({run=function()send('t.exit.ok')end});add({wait=4})
    end
    return steps
end
