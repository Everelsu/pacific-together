local f=assert(io.open('test/PacificTogetherTest/Scripts/main.lua','rb'));local source=f:read('*a');f:close()
local code=assert(source:match('(local function join%(.-)\n%-%- X3:'))
local commands,valid,server,mapName={},false,false,'RB_MainMenu'
local driver={IsValid=function()return valid end,ServerConnection={IsValid=function()return server end}}
local env=setmetatable({MUTATE='',HOST='127.0.0.1:7833',netMode=function()return 'client'end,
    map=function()return mapName end,world=function()assert(mapName=='RB_MainMenu');return {NetDriver=driver}end,
    console=function(s)commands[#commands+1]=s end},{__index=_G})
local join=assert(load(code..'return join','join retry','t',env))()
local step=join('connected','RB_Garage',300,30)
step.tick(0);assert(#commands==1,'stale menu client state blocked the first connection')
step.tick(1);assert(#commands==1,'retry interval ignored')
valid,server=true,true;step.tick(30);assert(#commands==1,'live connection restarted')
valid,server=false,false;step.tick(31);assert(#commands==2,'disconnected menu could not retry')
mapName='none';step.tick(100);assert(#commands==2,'attempted to connect while no menu world exists')
print('PASS join retry: stale menu state, retry interval and live connection')
