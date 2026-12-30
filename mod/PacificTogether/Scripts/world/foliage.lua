-- Host break events remove the same visual on the guest, including unswapped mesh instances.
local common,net=require("common"),require("net")
local UEHelpers=require("UEHelpers")
local M={}
local records,pending,seen,work,admitted={}, {}, {}, nil, {}
-- not still async-loading/unreachable either: a guest crashed walking FindAllOf here while a sublevel streamed in (AV reading a
-- class at 0x100000001, soak 20261117-122320, same as the host's loot scan crash)
local SETTLING = EInternalObjectFlags.PendingKill | EInternalObjectFlags.AsyncLoading | EInternalObjectFlags.Unreachable
local function live(a) return a and a:IsValid() and not a:HasAnyInternalFlags(SETTLING) end
local function inWorld(a)
    if not live(a) then return false end
    local w=a:GetWorld()
    if not live(w)then return false end
    -- UE4SS returns a streamed actor's package world, not its level's active owning world.
    local level=w.PersistentLevel;local owner=live(level)and level.OwningWorld
    return live(owner) and owner:GetFullName()==UEHelpers.GetWorld():GetFullName()
end
local function path(a) return a:GetFullName():match("^%S+ (.+)$") end
local function close(p,q) return (p.X-q.X)^2+(p.Y-q.Y)^2+(p.Z-q.Z)^2<5^2 end
local function source(a)
    local s=a.InstanceSwappableData
    if s.Initialized_13_A81C055B4B2DB6E0D27C5292D399C857 and live(s.StaticMesh_8_8CBDF16941839081660D19B1C70D18EF) then
        local p=s.InstanceTransform_11_06A4F5C7447701E17A7210BD5DE540B7.Translation
        return {p={X=p.X,Y=p.Y,Z=p.Z},mesh=path(s.StaticMesh_8_8CBDF16941839081660D19B1C70D18EF)}
    end
    return {p=a:K2_GetActorLocation(),mesh=path(a.BaseMesh.StaticMesh)}
end
local crashRows={}
local function isCrash(a,which)
    local c=StaticFindObject('/Game/Gameplay/Destruction/Base/BP_Crash_'..which..'_Base.BP_Crash_'..which..'_Base_C')
    return live(c)and a:IsA(c)
end
local function publish(a, impulse)
    local mode = common.netMode()
    if (mode~="listen" and mode~="client") or os.getenv("PT_MUTATE")=="nofoliage" or not inWorld(a) then return end
    local cls=StaticFindObject('/Game/Gameplay/Destruction/Base/BP_Crash_Complex_Foliage_Base.BP_Crash_Complex_Foliage_Base_C')
    -- Signs, barrels, fences, floating rocks: same swap-in mechanism as foliage, so same mesh+position identity.
    local kind=live(cls)and a:IsA(cls)and"F"or isCrash(a,"Complex")and"C"or isCrash(a,"Simple")and"S"
    if not kind or os.getenv("PT_MUTATE")=="nocarbreak"and kind~="F" then return end
    if not live(a.BaseMesh) or not live(a.BaseMesh.StaticMesh) then return end
    local state=source(a);local p=state.p
    local row=string.format("%s|%s|%.1f|%.1f|%.1f",net.worldToken(),state.mesh,p.X,p.Y,p.Z)
    if records[row] then return end
    records[row]=true
    if mode=="client" then
        -- Guest drove into a bush/destructible while simulating locally: forward to host so both sides break it.
        local v={X=0,Y=0,Z=0}
        if impulse then v={X=impulse.X/1000,Y=impulse.Y/1000,Z=impulse.Z/1000} end
        local crow=string.format("%s|%s|%.3f|%.3f|%.3f",row,kind,v.X,v.Y,v.Z)
        net.toHost("g.foliage.gbreak",crow)
        return
    end
    common.log('PT|foliage break %s %.1f %.1f %.1f',kind,p.X,p.Y,p.Z)
    if kind=="F"then -- 0.9.2 guests get the plain row; newer ones the crash row with the car's velocity (impulse for the fall)
        local cm=FindFirstOf("BP_CarManager_C");local v={X=0,Y=0,Z=0}
        if impulse then
            -- Existing peers decode F vectors as impulse / 1000.
            v={X=impulse.X/1000,Y=impulse.Y/1000,Z=impulse.Z/1000}
        elseif live(cm)and live(cm.NewCarActor)then
            local ok,r=pcall(function()return cm.NewCarActor:GetVelocity()end)
            if ok and r then v=r end
        end
        local crow=string.format("%s|F|%.3f|%.3f|%.3f",row,v.X,v.Y,v.Z);crashRows[row]=crow
        for _,pc in ipairs(net.guests())do if net.peerSupports(pc,"foliage")then
            if net.peerSupports(pc,"foliage-impulse")then net.toGuest(pc,"g.foliage.crash",crow)else net.toGuest(pc,"g.foliage.break",row)end
        end end
        return
    end
    -- Physics starts after the hook returns: read the knocked-flying velocity a moment later.
    common.defer(150,function()
        local v={X=0,Y=0,Z=0}
        if kind=="S"and live(a)and live(a.BaseMesh)then local ok,r=pcall(function()return a.BaseMesh:GetComponentVelocity()end);if ok and r then v=r end end
        local crow=string.format("%s|%s|%.0f|%.0f|%.0f",row,kind,v.X,v.Y,v.Z);crashRows[row]=crow
        for _,pc in ipairs(net.guests())do if net.peerSupports(pc,"foliage")then net.toGuest(pc,"g.foliage.crash",crow)end end
    end)
end
local function listCrash()
    local l={}
    for _,n in ipairs{"BP_Crash_Simple_Base_C","BP_Crash_Complex_Base_C"}do for _,a in ipairs(FindAllOf(n)or{})do l[#l+1]=a end end
    return l
end
-- BP_FoliageManager's own swap (what an overlap does on the host): spawns the crash actor from the instance, hides the instance.
local function swapInstance(c,idx,xf)
    if os.getenv("PT_MUTATE")=="noswap" or c:GetClass():GetFName():ToString()~="FoliageInstancedStaticMeshComponent" then return false end
    local m=FindFirstOf("BP_FoliageManager_C");if not live(m) then return false end
    return (pcall(function()
        m:ConvertInstanceToSwappable({OwningComponent_14_6824D4974A5EB8C238B737B8507E9571=c,InstanceIndex_2_4C12DC584DB750C0F6F37E9B65AB16C4=idx,
            InstanceTransform_11_06A4F5C7447701E17A7210BD5DE540B7=xf,StaticMesh_8_8CBDF16941839081660D19B1C70D18EF=c.StaticMesh,
            Initialized_13_A81C055B4B2DB6E0D27C5292D399C857=false})
    end))
end
local hooked, hookedFoliage=false,false
local polled={} -- broken foliage actors the host poll already published (address)
RegisterLoadMapPreHook(function() polled={} end)
RegisterLoadMapPreHook(function() records,pending,seen,work,admitted,crashRows={},{},{},nil,{},{} end)
net.on("g.foliage.break",function(_,data)
    if common.netMode()~="client" or not net.hostSupports("foliage") or #data>4096 then return end
    local epoch,mesh,x,y,z=data:match("^([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)$")
    x,y,z=tonumber(x),tonumber(y),tonumber(z)
    if epoch~=net.worldToken() or not mesh or not mesh:find("^/Game/") or not x or not y or not z
        or x~=x or y~=y or z~=z or math.abs(x)>1e8 or math.abs(y)>1e8 or math.abs(z)>1e8 then return end
    if seen[data] or #pending>=256 then return end
    seen[data]=true;pending[#pending+1]={mesh=mesh,p={X=x,Y=y,Z=z}}
end)
net.on("g.foliage.crash",function(_,data)
    if common.netMode()~="client" or not net.hostSupports("foliage") or #data>4096 or seen[data] or #pending>=256 then return end
    local epoch,mesh,x,y,z,kind,vx,vy,vz=data:match("^([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([SCF])|([^|]+)|([^|]+)|([^|]+)$")
    local n={tonumber(x),tonumber(y),tonumber(z),tonumber(vx),tonumber(vy),tonumber(vz)}
    if epoch~=net.worldToken() or not mesh or not mesh:find("^/Game/") then return end
    for i=1,6 do if not n[i] or n[i]~=n[i] or math.abs(n[i])>1e8 then return end end
    seen[data]=true;pending[#pending+1]={mesh=mesh,p={X=n[1],Y=n[2],Z=n[3]},kind=kind,v={X=n[4],Y=n[5],Z=n[6]}}
end)
net.on("g.foliage.gbreak",function(pc,data)
    if common.netMode()~="listen" or #data>4096 or seen[data] or #pending>=256 then return end
    local epoch,mesh,x,y,z,kind,vx,vy,vz=data:match("^([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)|([SCF])|([^|]+)|([^|]+)|([^|]+)$")
    local n={tonumber(x),tonumber(y),tonumber(z),tonumber(vx),tonumber(vy),tonumber(vz)}
    if epoch~=net.worldToken() or not mesh or not mesh:find("^/Game/") then return end
    for i=1,6 do if not n[i] or n[i]~=n[i] or math.abs(n[i])>1e8 then return end end
    local row=string.format("%s|%s|%.1f|%.1f|%.1f",epoch,mesh,n[1],n[2],n[3])
    records[row]=true;crashRows[row]=data
    seen[data]=true;pending[#pending+1]={mesh=mesh,p={X=n[1],Y=n[2],Z=n[3]},kind=kind,v={X=n[4],Y=n[5],Z=n[6]}}
    for _,g in ipairs(net.guests())do
        if g:GetAddress()~=pc:GetAddress() and net.peerSupports(g,"foliage") then
            net.toGuest(g,"g.foliage.crash",data)
        end
    end
end)
LoopInGameThreadWithDelay(250,function()
    local mode = common.netMode()
    if (mode~="listen" and mode~="client") or os.getenv("PT_MUTATE")=="nofoliage" then return end
    if not hooked and os.getenv('PT_MUTATE')~='nofoliageedge' then
        -- A swapped actor can disappear between polls; its saved instance transform survives the break.
        hooked=pcall(RegisterHook,"/Game/Gameplay/Destruction/Base/BP_Crash_Base.BP_Crash_Base_C:PostBreakLogic",function(self)
            local actor=self:get()
            local cls=StaticFindObject("/Game/Gameplay/Destruction/Base/BP_Crash_Complex_Foliage_Base.BP_Crash_Complex_Foliage_Base_C")
            if hookedFoliage and live(actor) and live(cls) and actor:IsA(cls) then
                local lease=common.lease(actor)
                common.defer(20,function()
                    local plant=common.resolve(lease)
                    if plant then publish(plant) end
                end)
            else
                publish(actor)
            end
        end)
    end
    if not hookedFoliage and os.getenv("PT_MUTATE")~="nofoliageedge" then
        hookedFoliage=pcall(RegisterHook,
            "/Game/Gameplay/Destruction/Base/BP_Crash_Complex_Foliage_Base.BP_Crash_Complex_Foliage_Base_C:ComplexBreak",
            function(self, impulse)
                local actor=self:get()
                if not live(actor) or not actor.IsBroken then return end
                publish(actor, impulse:get())
            end)
    end
    if mode~="listen" then return end
    local guests=net.guests()
    -- host perf (foliage.lua:94, 2026-11-15): IsBroken first (a plain read), each broken actor published once, inWorld only then
    for _,a in ipairs(FindAllOf("BP_Crash_Complex_Foliage_Base_C") or {}) do
        if live(a) and a.IsBroken and not polled[a:GetAddress()] and inWorld(a) and live(a.BaseMesh) and live(a.BaseMesh.StaticMesh) then
            polled[a:GetAddress()]=true;publish(a)
        end
    end
    for _,pc in ipairs(guests)do
        local key=common.identity(pc)
        if key and net.peerSupports(pc,"foliage") and net.lifecycle(pc)=="active" and not admitted[key] then
            admitted[key]=true
            local impulse=net.peerSupports(pc,"foliage-impulse")
            for row in pairs(records)do
                local crash=impulse and crashRows[row]
                if crash then net.toGuest(pc,"g.foliage.crash",crash)
                else net.toGuest(pc,"g.foliage.break",row) end
            end
        end
    end
end)
-- Guest perf (2026-11-15: 5.9 ms a call, 9.8 s/min): the actor lists and the mesh -> instanced components index are built at most
-- once a second and shared by every job (retries included) instead of FindAllOf + GetFullName per job.
local scan={t=-10}
local function scanned()
    if os.clock()-scan.t<3 and os.getenv("PT_MUTATE")~="nofoliagecache" then return scan end
    local function list(actors)
        local r={}
        for _,a in ipairs(actors or {})do
            if inWorld(a) and live(a.BaseMesh) and live(a.BaseMesh.StaticMesh) then r[#r+1]={a=a,s=source(a)} end
        end
        return r
    end
    local ism={}
    for _,c in ipairs(FindAllOf("InstancedStaticMeshComponent") or {})do
        if live(c) and live(c.StaticMesh) and inWorld(c) then
            local m=path(c.StaticMesh);ism[m]=ism[m] or {};table.insert(ism[m],c)
        end
    end
    scan={t=os.clock(),foliage=list(FindAllOf("BP_Crash_Complex_Foliage_Base_C")),crash=list(listCrash()),ism=ism}
    return scan
end
RegisterLoadMapPreHook(function() scan={t=-10} end)
LoopInGameThreadWithDelay(16,function()
    local mode = common.netMode()
    if mode~="client" and mode~="listen" then return end
    if not work then
        local p=table.remove(pending,1);if not p then return end
        local sc=scanned()
        local bestActor, bestD2 = nil, 120 * 120
        for _,x in ipairs(p.kind and p.kind~="F" and sc.crash or sc.foliage)do
            local a,s=x.a,x.s
            if live(a) and live(a.BaseMesh) and s.mesh==p.mesh then
                local dx,dy,dz=s.p.X-p.p.X,s.p.Y-p.p.Y,s.p.Z-p.p.Z
                local d2=dx*dx+dy*dy+dz*dz
                if d2<bestD2 and (not a.IsBroken or d2<25) then
                    bestActor,bestD2=a,d2
                    if d2<25 then break end
                end
            end
        end
        if bestActor then
            if not bestActor.IsBroken then
                if p.kind=="S"then
                    bestActor:SimpleBreak({X=0,Y=0,Z=0})
                    if p.v.X~=0 or p.v.Y~=0 or p.v.Z~=0 then pcall(function()bestActor.BaseMesh:SetAllPhysicsLinearVelocity(p.v,false)end)end
                else -- the host's car hit it: same push (velocity x ~car mass, as the game's own hit does)
                    local v=p.v or{X=0,Y=0,Z=0};bestActor:ComplexBreak({X=v.X*1000,Y=v.Y*1000,Z=v.Z*1000},bestActor.BaseMesh)
                end
            end
            common.log('PT|foliage applied actor %.1f %.1f %.1f (d=%.1f)',p.p.X,p.p.Y,p.p.Z,math.sqrt(bestD2))
            return
        end
        local components={}
        for _,c in ipairs(sc.ism[p.mesh] or {})do
            if live(c) and live(c.StaticMesh) then
                local lease=common.lease(c)
                if lease then
                    local indices={}
                    for _,i in ipairs(c:GetInstancesOverlappingSphere(p.p,100,true))do indices[#indices+1]=i:get() end
                    components[#components+1]={lease=lease,indices=indices}
                end
            end
        end
        work={job=p,components=components,component=1,index=1,bestD2=60*60}
    end
    local w=work;local start=os.clock();local calls=0
    local function applyInstance(c,idx,xf)
        if not w.job.swapped and swapInstance(c,idx,xf)then
            common.log('PT|foliage swapped instance %.1f %.1f %.1f',w.job.p.X,w.job.p.Y,w.job.p.Z)
            w.job.swapped=true;w.job.tries=0;local j=w.job;scan.t=-10
            table.insert(pending,1,j);work=nil;return true
        end
        if c:RemoveInstance(idx) then
            common.log('PT|foliage applied instance %.1f %.1f %.1f',w.job.p.X,w.job.p.Y,w.job.p.Z)
            work=nil;return true
        end
        return false
    end
    while w.component<=#w.components and calls<64 and os.clock()-start<0.002 do
        local entry=w.components[w.component];local c=common.resolve(entry.lease)
        if live(c) and w.index<=#entry.indices then
            local idx=entry.indices[w.index]
            local xf={};local ok=c:GetInstanceTransform(idx,xf,true);calls=calls+1
            if ok then
                local dx,dy,dz=xf.Translation.X-w.job.p.X,xf.Translation.Y-w.job.p.Y,xf.Translation.Z-w.job.p.Z
                local d2=dx*dx+dy*dy+dz*dz
                if d2<25 then
                    if applyInstance(c,idx,xf) then return end
                elseif d2<w.bestD2 then
                    w.bestD2,w.bestLease,w.bestIdx,w.bestXf=d2,entry.lease,idx,xf
                end
            end
            w.index=w.index+1
        else w.component=w.component+1;w.index=1 end
    end
    if w.component>#w.components then
        if w.bestLease then
            local bc=common.resolve(w.bestLease)
            if live(bc) and applyInstance(bc,w.bestIdx,w.bestXf) then return end
        end
        -- shortcut: retry streamed-out foliage for five minutes; increase only with a streaming regression.
        w.job.tries=(w.job.tries or 0)+1
        if w.job.tries<(w.job.swapped and 10 or 300) then
            local epoch=net.worldToken()
            common.defer(1000,function()
                if net.worldToken()==epoch and #pending<256 then pending[#pending+1]=w.job end
            end)
        end
        work=nil
    end
end)
-- A saved host world can already lack foliage before any break observer runs (especially in RB_Garage!).
local presence,readyAt=nil,0
local lastPresence,lastPresenceAt,presenceWarmUntil=nil,0,0 -- see g.foliage.presence below
local hostPresData,hostPresCenter,hostPresAt,hostPresSentTo=nil,nil,0,{}
RegisterLoadMapPreHook(function()presence=nil;lastPresence=nil;lastPresenceAt=0;hostPresData=nil;hostPresCenter=nil;hostPresAt=0;hostPresSentTo={};readyAt=os.clock()+1.2;presenceWarmUntil=os.clock()+12 end)
-- Accept ALL /Game/ colliding foliage meshes (FoliageInstancedStaticMeshComponent with collision enabled, or BP_Crash_Complex_Foliage_Base_C).
-- Non-colliding grass/ground cover is skipped so the 120 m garage radius never overflows the 30 KB presence packet.
local function vegetation(mesh)
    return type(mesh)=='string' and mesh:find('^/Game/')~=nil and not mesh:find('..',1,true)
end
local function hasCollision(c)
    local ok, col = pcall(function() return c:GetCollisionEnabled() end)
    return not ok or (col ~= nil and col ~= 0)
end
local function inGarageMap()
    local w=UEHelpers.GetWorld()
    return live(w) and w:GetFName():ToString()=='RB_Garage'
end
local function inside(p,c,r)return(p.X-c.X)^2+(p.Y-c.Y)^2+(p.Z-c.Z)^2<r*r end
local function finite(v)return v and v==v and math.abs(v)<1e8 end
-- lastPresence: the host resends the same rows every second while the car stands: rebuilding the component list each time
-- (FindAllOf + GetWorld) was the guest's crash site in two soaks (AV in prepare_to_handle, 20261117-122320, -161732)
net.on('g.foliage.presence',function(_,data)
    if common.netMode()~='client' or not net.hostSupports('foliage-state')or #data>30000 then return end
    local now = os.clock()
    local warmRetry = now < presenceWarmUntil and (now - lastPresenceAt) >= 3.0
    if data==lastPresence and not warmRetry and os.getenv('PT_MUTATE')~='presenceeach' then return end
    lastPresence, lastPresenceAt = data, now
    local header,body=data:match('^([^\n]+)\n(.*)$');if not header then return end
    local epoch,x,y,z,r=header:match('^([^|]+)|([^|]+)|([^|]+)|([^|]+)|([^|]+)$')
    x,y,z,r=tonumber(x),tonumber(y),tonumber(z),tonumber(r)
    if epoch~=net.worldToken()or not finite(x)or not finite(y)or not finite(z)or not r or r~=r or r<100 or r>15000 then return end
    local groups,n,total={},0,0
    for row in body:gmatch('[^\n]+')do
        local mesh,points=row:match('^([^|]+)|(.*)$')
        if not vegetation(mesh)or #mesh>512 or groups[mesh]then return end
        n=n+1;if n>256 then return end
        local list={};groups[mesh]=list
        for point in points:gmatch('[^;]+')do
            local a,b,c=point:match('^([^,]+),([^,]+),([^,]+)$');a,b,c=tonumber(a),tonumber(b),tonumber(c)
            if not finite(a)or not finite(b)or not finite(c)then return end
            total=total+1;if total>4096 then return end
            list[#list+1]={X=a,Y=b,Z=c}
        end
    end
    presence={p={X=x,Y=y,Z=z},r=r,groups=groups,components=nil,i=1}
end)
LoopInGameThreadWithDelay(1000,function()
    if common.netMode()~='listen' or os.clock()<readyAt or os.getenv('PT_MUTATE')=='nofoliagepresence'then return end
    local guests={}
    for _,pc in ipairs(net.guests())do if net.peerSupports(pc,'foliage-state')and net.lifecycle(pc)=='active'then guests[#guests+1]=pc end end
    if #guests==0 then return end
    local cm=FindFirstOf('BP_CarManager_C');local car=live(cm)and cm.NewCarActor
    if not live(car)then return end
    -- In RB_Garage cover the whole garage + driveway (120 m) immediately so ghost bushes NEVER break as the car approaches!
    local center=car:K2_GetActorLocation()
    local now=os.clock()
    local moved=not hostPresCenter or not inside(center,hostPresCenter,150)
    local needAnyGuest=false
    for _,pc in ipairs(guests)do
        if hostPresSentTo[pc:GetAddress()]~=hostPresData then needAnyGuest=true;break end
    end
    -- Skip expensive FoliageInstancedStaticMeshComponent scan & redundant resends when car is parked!
    if hostPresData and not moved and not needAnyGuest and (now - hostPresAt) < 30.0 then return end
    local radii=inGarageMap() and {12000,7000,4500,2500,1500} or {4500,2500,1500}
    local function buildData(rad)
        local groups={}
        local function include(mesh,p)
            if not vegetation(mesh)then return end
            groups[mesh]=groups[mesh]or{}
            if p and inside(p,center,rad)then groups[mesh][#groups[mesh]+1]=string.format('%.1f,%.1f,%.1f',p.X,p.Y,p.Z)end
        end
        for _,c in ipairs(FindAllOf('FoliageInstancedStaticMeshComponent')or{})do
            if inWorld(c)and live(c.StaticMesh)and hasCollision(c)then
                local mesh=path(c.StaticMesh);include(mesh)
                if vegetation(mesh)then for _,i in ipairs(c:GetInstancesOverlappingSphere(center,rad,true))do
                    local xf={};if c:GetInstanceTransform(i:get(),xf,true)then include(mesh,xf.Translation)end
                end end
            end
        end
        for _,a in ipairs(FindAllOf('BP_Crash_Complex_Foliage_Base_C')or{})do
            if live(a)and live(a.BaseMesh)and live(a.BaseMesh.StaticMesh)then
                -- Preview actors supply mesh names only, never world instances at the origin.
                include(path(a.BaseMesh.StaticMesh))
                if inWorld(a)and not a.IsBroken then local s=source(a);include(s.mesh,s.p)end
            end
        end
        local rows={string.format('%s|%.1f|%.1f|%.1f|%d',net.worldToken(),center.X,center.Y,center.Z,rad)}
        for mesh,points in pairs(groups)do rows[#rows+1]=mesh..'|'..table.concat(points,';')end
        return table.concat(rows,'\n'),#rows
    end
    local data,nrows
    for _,rad in ipairs(radii)do
        data,nrows=buildData(rad)
        if #data<=29000 and nrows<=257 then break end
    end
    if not data or #data>30000 or nrows>257 then return end
    hostPresAt=now
    if moved or not hostPresCenter then hostPresCenter={X=center.X,Y=center.Y,Z=center.Z} end
    -- Strip the car coordinates from header when comparing body so slight suspension drift does not force a resend.
    local bodyNew=data:match('^[^\n]+\n(.*)$') or ''
    local bodyOld=hostPresData and (hostPresData:match('^[^\n]+\n(.*)$') or '') or nil
    if moved or bodyNew~=bodyOld then hostPresData=data end
    for _,pc in ipairs(guests)do
        local addr=pc:GetAddress()
        if hostPresSentTo[addr]~=hostPresData then
            hostPresSentTo[addr]=hostPresData
            net.toGuest(pc,'g.foliage.presence',hostPresData)
        end
    end
end)
-- Silently vanish already-broken/non-existent host foliage on Guest (NEVER play ComplexBreak snap/crumble FX on approach!)
local function silentRemoveFoliageActor(a)
    pcall(function()
        a.IsBroken=true
        a:SetActorHiddenInGame(true)
        a:SetActorEnableCollision(false)
        if live(a.BaseMesh) then
            a.BaseMesh:SetVisibility(false,true)
            a.BaseMesh:SetCollisionEnabled(0)
        end
        a:K2_DestroyActor()
    end)
end
LoopInGameThreadWithDelay(16,function()
    local w=presence
    if common.netMode()~='client' or not w then return end
    local function missing(mesh,p)
        local list=w.groups[mesh]
        if not list or not inside(p,w.p,w.r-5)then return false end
        for _,q in ipairs(list)do if close(p,q)then return false end end
        return true
    end
    if not w.components then
        w.components={}
        for _,c in ipairs(FindAllOf('FoliageInstancedStaticMeshComponent')or{})do
            if inWorld(c)and live(c.StaticMesh)and hasCollision(c)and w.groups[path(c.StaticMesh)]then w.components[#w.components+1]=common.lease(c)end
        end
        for _,a in ipairs(FindAllOf('BP_Crash_Complex_Foliage_Base_C')or{})do
            if inWorld(a)and not a.IsBroken and live(a.BaseMesh)and live(a.BaseMesh.StaticMesh)then
                local s=source(a);if missing(s.mesh,s.p)then
                    silentRemoveFoliageActor(a)
                    common.log('PT|foliage saved actor silently removed %.1f %.1f %.1f',s.p.X,s.p.Y,s.p.Z)
                end
            end
        end
    end
    local start,removed=os.clock(),0
    while w.i<=#w.components and os.clock()-start<0.002 do
        local c=common.resolve(w.components[w.i]);local done=true
        if live(c)and live(c.StaticMesh)then
            local mesh=path(c.StaticMesh);local indices={}
            for _,i in ipairs(c:GetInstancesOverlappingSphere(w.p,w.r,true))do indices[#indices+1]=i:get()end
            table.sort(indices,function(a,b)return a>b end)
            for _,i in ipairs(indices)do
                local xf={}
                if c:GetInstanceTransform(i,xf,true)and missing(mesh,xf.Translation)and c:RemoveInstance(i)then
                    removed=removed+1
                    common.log('PT|foliage saved instance removed %.1f %.1f %.1f',xf.Translation.X,xf.Translation.Y,xf.Translation.Z)
                    if removed>=16 then done=false;break end
                end
            end
        end
        if done then w.i=w.i+1 end
    end
    if w.i>#w.components then presence=nil end
end)
return M
