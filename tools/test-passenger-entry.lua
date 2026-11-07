local f=assert(io.open('mod/PacificTogether/Scripts/car.lua','rb'));local source=f:read('*a');f:close()
local code=assert(source:match('(local pendingEnter.-)local function sendExit'))
local function context()
    local s={ready=false,t=0,sent=0,predicted=0,tasks={},distance=100}
    local absent={IsValid=function()return false end}
    local char={IsValid=function()return true end,GetAttachParentActor=function()return absent end,K2_GetActorLocation=function()return {}end}
    local car={K2_GetActorLocation=function()return {}end}
    local pc={Pawn=char}
    local env={os={clock=function()return s.t end},log=function()end,tostring=tostring,
        localPC=function()return pc end,theCar=function()return car end,valid=function(o)return o and o.IsValid and o:IsValid()end,
        same=function(a,b)return a==b end,dist=function()return s.distance end,gliding=function()return false end,
        predictEnter=function(a,b)assert(a==char and b==car);s.predicted=s.predicted+1 end,
        RegisterLoadMapPreHook=function(fn)s.reset=fn end,
        common={lease=function(o)return o end,resolve=function(o)return not s.invalid and o or nil end,
            netMode=function()return 'client'end,defer=function(_,fn)s.tasks[#s.tasks+1]=fn end},
        net={lifecycle=function()return s.ready and 'active'or'loading'end,toHost=function(k)assert(k=='g.car.enter');s.sent=s.sent+1;return true end}}
    s.send=assert(load(code..'return sendEnter','entry','t',env))()
    function s.step()local tasks=s.tasks;s.tasks={};for _,fn in ipairs(tasks)do fn()end end
    return s
end
local s=context();assert(s.send()==nil);s.send();assert(#s.tasks==1 and s.sent==0)
s.step();assert(s.sent==0 and #s.tasks==1)
s.ready=true;s.step();assert(s.sent==1 and s.predicted==1 and #s.tasks==0)
for _,cancel in ipairs({function(s)s.invalid=true end,function(s)s.distance=601 end,function(s)s.t=181 end,function(s)s.reset()end})do
    s=context();s.send();cancel(s);s.ready=true;s.step();assert(s.sent==0 and s.predicted==0 and #s.tasks==0)
end
s=context();s.ready=true;assert(s.send()~=nil and s.sent==1 and #s.tasks==0)
print('PASS passenger entry: waits for baseline, coalesces requests, cancels stale/far/expired/travel requests')
local file=assert(io.open('mod/PacificTogether/Scripts/session.lua','rb'));local session=file:read('*a');file:close()
local isolation=assert(session:match('(local LOCAL_ONLY.-)local function refreshBodies'))
local mode,last,unmuted='client',nil,0
local env={common={netMode=function()return mode end},PTNative_Mute=function(_,names)last=names end,
    PTNative_Unmute=function()unmuted=unmuted+1 end}
local isolate=assert(load(isolation..'return isolate','isolation','t',env))()
local char={GetAddress=function()return 42 end}
isolate(char,false);assert(last=='CommandEnterCar|Exit Car'and unmuted==0)
isolate(char,false);assert(last=='CommandEnterCar|Exit Car'and unmuted==0,'body refresh removed passenger guard')
isolate(char,true);assert(last:find('On player Burst feedback',1,true)and unmuted==0)
mode='listen';isolate(char,false);assert(unmuted==1,'host native driver was muted')
print('PASS passenger isolation: persistent client guard, remote isolation, native host driver allowed')
