local f=assert(io.open('mod/PacificTogether/Scripts/car.lua','rb'));local source=f:read('*a');f:close()
local code=assert(source:match('(local carMotion,carClock.-)LoopInGameThreadWithDelay%(50,function'))
local handler,reset,time
local env={table=table,tonumber=tonumber,math=math,ipairs=ipairs,
    os={clock=function()return time end},log=function()end,
    vec=function(x,y,z)return {X=x,Y=y,Z=z}end,
    common={netMode=function()return 'client'end},
    net={on=function(_,fn)handler=fn end,hostSupports=function()return true end,worldToken=function()return 'world'end},
    RegisterLoadMapPreHook=function(fn)reset=fn end}
local state=assert(load(code..'return function()return carMotion,carPending end','motion','t',env))()
local function packet(stamp,x,epoch)return (epoch or 'world')..'|'..stamp..'|'..(x or 0)..'|0|0|0|0|0|100|0|0'end
time=10;handler(nil,packet(1,100))
time=10.1;handler(nil,packet(1.05,105));handler(nil,packet(1.10,110));handler(nil,packet(1.15,115))
local latest,queue=state();assert(#queue==4 and latest.source==1.15,'burst lost intermediate samples')
for i=2,#queue do assert(queue[i].tm>queue[i-1].tm,'sample times rewound')end
handler(nil,packet(1.10,999));handler(nil,packet(2,999,'previous-world'))
handler(nil,packet('nan',999));handler(nil,packet('1e999',999));handler(nil,'world|2|0')
assert(#select(2,state())==4 and select(1,state()).p.X==115,'invalid/stale packet accepted')
reset();assert(select(1,state())==nil and #select(2,state())==0,'travel retained samples')
time=20;handler(nil,packet(.1));assert(select(1,state()).source==.1,'new-world clock not reset')
print('PASS car motion: burst retention, ordered time, stale/invalid rejection, travel reset')
local probeSource=assert(source:match('(local probeOk, probeLogged.-)local function hostHooks'))
local hook,received
local probe=assert(load(probeSource..'return probe','probe','t',setmetatable({
    common={netMode=function()return 'listen'end},probeN={},log=function()end,
    RegisterHook=function(_,fn)hook=fn end
},{__index=_G})))()
local self={};assert(probe('Health:SetHealth',function(actor,value)received={actor,value}end))
hook(self,42);assert(received[1]==self and received[2]==42,'car hook dropped its native arguments')
print('PASS car hooks preserve native callback arguments')
