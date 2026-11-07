-- Native camera bob plus repeated entry/exit and forbidden door removal, including a rolled car.
return function(T)
    local C=require('scenarios.carlib')(T)
    local S=require('scenarios.sessionlib')(T)
    local got={}
    local function has(k)
        while true do local a,b=PTNative_MsgPoll('t.');if not a then break end;got[a]=b end
        return got[k]~=nil
    end
    local function send(k,d)
        if T.ROLE=='host'then PTNative_MsgToGuest(S.remotePCs()[1]:GetAddress(),k,d or'')
        else PTNative_MsgToHost(T.localPC():GetAddress(),k,d or'')end
    end
    local function attached(char)return char and char:GetAttachParentActor():IsValid()and char:GetAttachParentActor():GetAddress()==C.car():GetAddress()end
    local function doorSlot()
        for _,a in ipairs(FindAllOf('BP_CarPart_Interactive_C')or{})do if T.inWorld(a)then
            local slot,name={},{};a:GetSlot(slot,name)
            if name.TagName:ToString()=='Car.Equip.Body.DoorsFR'then return a,slot.ItemSlot end
        end end
    end
    local function carriedDoors()
        local im=T.first('BP_InventoryManager_C');local n=0
        for _,box in ipairs({im.Inventory_Player,im.Inventory_PlayerHand})do
            local all={};box:GetAllItems(all)
            for _,entry in ipairs(all)do if entry:get().Archetype:GetFName():ToString():find('Door',1,true)then n=n+1 end end
        end
        return n
    end
    local steps={};local function add(s)steps[#steps+1]=s end
    local lo,hi,error,count=1e9,-1e9,0,0
    local measuring=false
    LoopInGameThreadWithDelay(16,function()
        if not measuring then return end
        local car=C.car();local cam=car.FirstPersonCamera
        lo=math.min(lo,cam.RelativeLocation.Z);hi=math.max(hi,cam.RelativeLocation.Z)
        error=math.max(error,C.d(cam:K2_GetComponentLocation(),T.localPC().PlayerCameraManager:GetCameraLocation()))
        count=count+1
    end)
    if T.ROLE=='host'then
        for _,s in ipairs(T.loadFixture('garage'))do add(s)end
        add({check='guest_ready',timeout=180,cond=function()return S.guestChar()and has('t.ready')end})
        add({run=function()C.enterCar(C.car())end})
        add({check='host_native_driver_view',timeout=15,cond=function()return T.localPC():GetViewTarget():GetAddress()==C.car():GetAddress()end})
    else
        add(T.onMap('RB_MainMenu',90))
        add({check='client_joined',timeout=240,cond=function()return T.netMode()=='client'and C.car()and T.cls(T.myPawn())==T.CHAR end})
        add({run=function()T.intent('g.net.testready','')end})
        add({check='baseline_ready',timeout=180,cond=function()return has('t.baseline')end})
        add({run=function()send('t.ready')end})
    end
    local origin
    for i,roll in ipairs({0,35,115})do
        if T.ROLE=='host'then
            add({run=function()
                local car=C.car();car.Chassis:SetSimulatePhysics(false)
                origin=origin or car:K2_GetActorLocation()
                car:K2_SetActorLocationAndRotation({X=origin.X,Y=origin.Y,Z=origin.Z+150},{Pitch=0,Yaw=0,Roll=roll},false,{},true)
                local p=S.guestChar();p:K2_SetActorLocation({X=origin.X+150,Y=origin.Y+200,Z=origin.Z+100},false,{},true)
            end})
            add({wait=2});add({run=function()send('t.enter.'..i)end})
            add({check='host_seated_'..i,timeout=40,cond=function()return attached(S.guestChar())end})
            add({check='guest_seat_ack_'..i,timeout=30,cond=function()return has('t.seated.'..i)end})
            if i==1 then
                add({run=function()
                    local car=C.car();local p=car:K2_GetActorLocation();local t=os.clock();local loop;local low,high=1e9,-1e9
                    send('t.bob')
                    loop=LoopInGameThreadWithDelay(16,function()
                        local u=os.clock()-t
                        local z=car.FirstPersonCamera.RelativeLocation.Z;low=math.min(low,z);high=math.max(high,z)
                        if u>5 then CancelDelayedAction(loop);car:K2_SetActorLocation(p,false,{},true);send('t.bob.reference',tostring(high-low));return end
                        car:K2_SetActorLocation({X=p.X,Y=p.Y,Z=p.Z+25*math.sin(u*6)},false,{},true)
                    end)
                end})
                add({check='guest_native_bob_ack',timeout=30,cond=function()return has('t.bob.ok')end})
            end
            add({check='host_exit_'..i,timeout=50,cond=function()return has('t.out.'..i)and not attached(S.guestChar())end})
            add({check='host_door_not_duplicated_'..i,timeout=5,cond=function()local _,slot=doorSlot();return slot and slot:GetNumItems()==1 and carriedDoors()==0 end})
            add({run=function()send('t.conserved.'..i)end})
        else
            add({check='ready_to_enter_'..i,timeout=90,cond=function()return has('t.enter.'..i)end})
            add({run=function()local d=C.car().SLOT_FrontRightDoor:GetItemActor({});d:StartEntry(false)end})
            add({wait=0.4})
            add({check='swap_rejected_during_entry_'..i,timeout=1,cond=function()
                local actor,slot=doorSlot();local result={};local cm=T.first('BP_CarManager_C')
                cm['Swap Equipment'](cm,1,actor,result)
                return not result.Success and slot:GetNumItems()==1 and carriedDoors()==0
            end})
            add({check='guest_seated_'..i,timeout=30,cond=function()return attached(T.myPawn())end})
            add({check='native_view_'..i,timeout=5,cond=function()local pc=T.localPC();return pc:GetViewTarget():GetAddress()==C.car():GetAddress()and not pc:IsLookInputIgnored()end})
            add({check='replica_hinge_cannot_spawn_door_'..i,timeout=1,cond=function()
                local _,slot=doorSlot();local id=slot:GetItem(0):GetAddress()
                local door=C.car().SLOT_FrontRightDoor:GetItemActor({})
                door:OnConstraintBroken_Event_0(0)
                return slot:GetNumItems()==1 and slot:GetItem(0):GetAddress()==id and carriedDoors()==0
            end})
            add({run=function()send('t.seated.'..i)end})
            if i==1 then
                add({check='bob_started',timeout=20,cond=function()return has('t.bob')end})
                add({run=function()measuring=true end});add({wait=6});add({run=function()measuring=false end})
                add({check='native_camera_bounces',timeout=5,cond=function()
                    has('t.bob.reference')
                    local host=tonumber(got['t.bob.reference'])or 0
                    T.log('PT|info native camera samples=%d range=%.3f host=%.3f error=%.3f',count,hi-lo,host,error)
                    return count>30 and host>1 and hi-lo>1 and hi-lo<50 and math.abs(hi-lo-host)<5 and error<3
                end})
                add({run=function()send('t.bob.ok')end})
            end
            local exitRejected
            add({run=function()
                T.intent('g.car.exit','')
                if i<3 then
                    local start=os.clock();local loop
                    loop=LoopInGameThreadWithDelay(16,function()
                        if os.clock()-start>5 then CancelDelayedAction(loop);return end
                        local me=T.myPawn();local t=me.ExitCarTimeline:GetPlaybackPosition()
                        if not attached(me)and me.CharacterMovement.MovementMode==1 then
                            local _,slot=doorSlot();exitRejected=slot:GetNumItems()==1 and carriedDoors()==0
                            T.log('PT|info native safety trace used instant exit; no swap attempted after leaving')
                            CancelDelayedAction(loop);return
                        end
                        if attached(me)and t>0 and t<1.8 then
                            local actor,slot=doorSlot();local result={};local cm=T.first('BP_CarManager_C');cm['Swap Equipment'](cm,1,actor,result)
                            exitRejected=not result.Success and slot:GetNumItems()==1 and carriedDoors()==0
                            CancelDelayedAction(loop)
                        end
                    end)
                end
            end})
            if i<3 then add({check='swap_rejected_during_exit_'..i,timeout=6,cond=function()return exitRejected==true end})end
            add({check='guest_out_'..i,timeout=30,cond=function()
                local me=T.myPawn();return not attached(me)and me.CharacterMovement.MovementMode==1 and T.localPC():GetViewTarget():GetAddress()==me:GetAddress()
            end})
            add({check='client_door_not_duplicated_'..i,timeout=5,cond=function()local _,slot=doorSlot();return slot and slot:GetNumItems()==1 and carriedDoors()==0 end})
            add({run=function()send('t.out.'..i)end})
            add({check='host_conserved_ack_'..i,timeout=20,cond=function()return has('t.conserved.'..i)end})
        end
    end
    if T.ROLE=='host'then
        add({check='outside_removal_applied',timeout=40,cond=function()local _,slot=doorSlot();return slot and slot:GetNumItems()==0 end})
        add({run=function()send('t.removed')end})
        add({check='outside_install_applied',timeout=40,cond=function()local _,slot=doorSlot();return slot and slot:GetNumItems()==1 and has('t.installed')end})
    else
        add({run=function()local actor=doorSlot();local result={};local cm=T.first('BP_CarManager_C');cm['Swap Equipment'](cm,1,actor,result);assert(result.Success,'normal outside removal denied')end})
        add({check='outside_has_exactly_one_door',timeout=10,cond=function()local _,slot=doorSlot();return slot:GetNumItems()==0 and carriedDoors()==1 end})
        add({check='outside_host_removed_ack',timeout=30,cond=function()return has('t.removed')end})
        add({wait=6})
        add({check='outside_door_not_restored_twice',timeout=1,cond=function()local _,slot=doorSlot();return slot:GetNumItems()==0 and carriedDoors()==1 end})
        add({run=function()
            local im=T.first('BP_InventoryManager_C')
            if im.Inventory_PlayerHand:GetNumItems()==0 then
                for j=0,im.Inventory_Player:GetNumSlots()-1 do local slot=im.Inventory_Player:GetSlot(j)
                    if slot:GetNumItems()>0 and slot:GetCurrentArchetype():GetFName():ToString():find('Door',1,true)then slot:TransferStackIntoContainer(im.Inventory_PlayerHand,{});break end
                end
            end
            local actor=doorSlot();local result={};local cm=T.first('BP_CarManager_C');cm['Swap Equipment'](cm,0,actor,result);assert(result.Success,'normal outside install denied')
        end})
        add({check='outside_install_consumed_one_door',timeout=10,cond=function()local _,slot=doorSlot();return slot:GetNumItems()==1 and carriedDoors()==0 end})
        add({run=function()send('t.installed')end});add({wait=5})
    end
    return steps
end
