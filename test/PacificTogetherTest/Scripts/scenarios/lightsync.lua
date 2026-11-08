-- Native ignition/toggle -> remote hand effects -> lit drop -> host-authoritative burnout, both directions.
return function(T)
    local L = require("scenarios.sessionlib")(T)
    local ids = require("scenarios.itemlib")(T)
    local got, steps = {}, {}
    local function add(s) steps[#steps + 1] = s end
    local function valid(a) return a and a:IsValid() and not a:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) end
    local function poll() while true do local k, d = PTNative_MsgPoll("t.light."); if not k then return end; got[k] = d end end
    local function has(k) poll(); return got["t.light." .. k] ~= nil end
    local function say(k, d)
        got["t.light." .. k] = d or "1"
        if T.ROLE == "host" then PTNative_MsgToGuest(L.remotePCs()[1]:GetAddress(), "t.light." .. k, d or "1")
        else PTNative_MsgToHost(T.localPC():GetAddress(), "t.light." .. k, d or "1") end
    end
    local function hand()
        local c = L.own(); if not c then return end
        local o = {}; c:GetActiveHandItem(false, o); return o["Hand Item"]
    end
    local function isOn(a)
        if not valid(a) then return false end
        local o = {}; a.BP_ToggleableLightComponent:IsLightOn(o); return o.LightOn == true
    end
    local NIAGARA = StaticFindObject("/Script/Niagara.NiagaraComponent")
    local function effects(a)
        for _, w in ipairs(a:K2_GetComponentsByClass(NIAGARA)) do if w:get():IsActive() and w:get():IsVisible() then return true end end
        return false
    end
    local function mirror(needle)
        local c = T.otherChar(); if not c then return end
        for _, a in ipairs(FindAllOf("StaticMeshActor") or {}) do
            local p = valid(a) and a:GetAttachParentActor()
            local sm = valid(a) and a.StaticMeshComponent.StaticMesh
            if valid(p) and p:GetAddress() == c:GetAddress() and valid(sm) and sm:GetFName():ToString():find(needle, 1, true) then return a end
        end
    end
    local function ground(path, p)
        for _, a in ipairs(FindAllOf("BP_WorldItem_C") or {}) do
            if valid(a) and valid(a.Instance) and ids.path(a.Instance.Archetype) == path then
                local q = a:K2_GetActorLocation()
                if (q.X-p.X)^2 + (q.Y-p.Y)^2 + (q.Z-p.Z)^2 < 350^2 then return a end
            end
        end
    end
    local function position(k)
        poll(); local s = got["t.light." .. k]; if not s then return end
        local x,y,z = s:match("([^,]+),([^,]+),([^,]+)")
        return {X=tonumber(x),Y=tonumber(y),Z=tonumber(z)}
    end
    if T.ROLE == "host" then
        for _, s in ipairs(T.loadFixture("garage")) do add(s) end
        add({check="guest_joined",timeout=240,cond=function() return L.guestChar() ~= nil end})
        add({check="guest_baseline_applied",timeout=180,cond=function()
            local f=io.open("ue4ss/UE4SS.log","rb"); if not f then return false end
            local s=f:read("a");f:close();return s:find("PT|net baseline applied",1,true)~=nil
        end})
        add({run=function() say("ready") end})
    else
        add(T.onMap("RB_MainMenu",90))
        add({check="client_in_garage",timeout=300,cond=function() return T.netMode()=="client" and T.map()=="RB_Garage" and L.own()~=nil end})
        add({check="host_ready",timeout=180,cond=function() return has("ready") end})
    end
    local tools = {
        { path="/Game/Gameplay/Inventory/Items/Tools/Flare/IA_Tool_Throw_Flare", mesh="Flare_01", flare=true },
        { path="/Game/Gameplay/Inventory/Items/Tools/Flashlight/Potato/IA_Tool_Toggle_Flashlight", mesh="Flashlight_01" },
    }
    local directions = {"host", "client"}
    if T.MUTATE == "noitemlight" then tools = {tools[1]}; directions = {"host"} end
    for direction, acting in ipairs(directions) do
        for index, tool in ipairs(tools) do
            local key = direction .. "_" .. index .. "_"
            local mine, dropped = T.ROLE == acting, nil
            if mine then
                add({run=function()
                    local im=T.first("BP_InventoryManager_C"); local cm=T.first("BP_MainCharacterManager_C")
                    local before={};local items={};im.Inventory_Player:GetAllItems(items)
                    for _,w in ipairs(items) do before[w:get():GetAddress()]=true end
                    im:GiveItemToPlayer(ids.archetype(tool.path));items={};im.Inventory_Player:GetAllItems(items)
                    for _,w in ipairs(items) do local it=w:get();if not before[it:GetAddress()] then cm:SetTemporaryHeldItem(it);return end end
                    error("new tool missing")
                end})
                add({check=key.."tool_equipped",timeout=15,cond=function() local h=hand();return valid(h) and ids.path(h.Instance.Archetype)==tool.path and not isOn(h) end})
                add({wait=2});add({run=function() say(key.."unlit") end})
                add({check=key.."unlit_observed",timeout=20,cond=function() return has(key.."unlit_ok") end})
                add({run=function() if tool.flare then hand():OnPrimingComplete() else hand():PrimaryUsePress() end end})
                add({check=key.."native_light_on",timeout=8,cond=function() return isOn(hand()) end})
                add({run=function() say(key.."lit") end})
                add({check=key.."lit_observed",timeout=20,cond=function() return has(key.."lit_ok") end})
                add({run=function()
                    local h=hand(); local im=T.first("BP_InventoryManager_C")
                    h.Instance:GetOuterSlot():TransferSingleIntoContainer(im.Inventory_PlayerHand)
                    local success,actor={},{};im:PlayerDropHandItem(success,actor)
                    dropped=actor["World Actor"];assert(success["Drop Success"] and valid(dropped) and isOn(dropped))
                    local p=dropped:K2_GetActorLocation();say(key.."drop",string.format("%f,%f,%f",p.X,p.Y,p.Z))
                end})
                add({check=key.."drop_observed",timeout=35,cond=function() return has(key.."drop_ok") end})
            else
                add({check=key.."unlit_announced",timeout=60,cond=function() return has(key.."unlit") end})
                add({check=key.."remote_unlit",timeout=8,cond=function() local a=mirror(tool.mesh);return a and not effects(a) end})
                add({run=function() say(key.."unlit_ok") end})
                add({check=key.."lit_announced",timeout=25,cond=function() return has(key.."lit") end})
                add({check=key.."remote_native_burning_effects",timeout=8,cond=function() local a=mirror(tool.mesh);return a and effects(a) end})
                if not tool.flare then
                    add({check=key.."remote_native_flashlight_beam",timeout=8,cond=function()
                        local other=T.otherChar(); if not other then return false end
                        local p=other.Mesh:GetSocketLocation(FName("head"))
                        for _,a in ipairs(FindAllOf("SpotLight") or {}) do if valid(a) then
                            local q=a:K2_GetActorLocation();local c=a.LightComponent
                            if (q.X-p.X)^2+(q.Y-p.Y)^2+(q.Z-p.Z)^2<120^2 and c:IsVisible()
                                and c.Intensity>80000 and c.Intensity<82000 and math.abs(c.AttenuationRadius-1350)<1 then return true end
                        end end
                        return false
                    end})
                end
                add({run=function() say(key.."lit_ok") end})
                add({check=key.."drop_announced",timeout=25,cond=function() return position(key.."drop")~=nil end})
                add({check=key.."remote_drop_still_burning",timeout=35,cond=function()
                    dropped=ground(tool.path,position(key.."drop"));return valid(dropped) and isOn(dropped) and effects(dropped) and dropped.SM_bboxTube:IsVisible()
                end})
                add({run=function() say(key.."drop_ok") end})
            end
            if T.ROLE == "host" then
                add({run=function()
                    local p=position(key.."drop");if p then dropped=ground(tool.path,p) end
                    assert(valid(dropped));local lib=StaticFindObject("/Script/PenDriverInventory.Default__InventoryBlueprintLibrary")
                    dropped.Instance.Archetype.Properties:ForEach(function(_,w)local a=w:get();if a:GetFName():ToString()=="IP_Durability" then lib:SetItemProperty(a,dropped.Instance,FName("Durability"),0) end end)
                    dropped.BP_ToggleableLightComponent:UpdateLightProperties();say(key.."burnout")
                end})
                add({check=key.."guest_sees_burnout",timeout=25,cond=function() return has(key.."burnout_ok") end})
                add({run=function() if valid(dropped) then dropped:K2_DestroyActor() end;say(key.."done") end})
            else
                add({check=key.."burnout_announced",timeout=35,cond=function() return has(key.."burnout") end})
                add({check=key.."remote_burnout_stops_light_and_sparks",timeout=15,cond=function()
                    return valid(dropped) and not isOn(dropped) and not effects(dropped) and not dropped.SM_bboxTube:IsVisible()
                end})
                add({run=function() say(key.."burnout_ok") end})
                add({check=key.."phase_complete",timeout=25,cond=function() return has(key.."done") end})
            end
        end
    end
    return steps
end
