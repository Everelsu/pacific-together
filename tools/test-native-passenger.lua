local function rows(values)return {ForEach=function(_,fn)for i,v in ipairs(values)do fn(i,{get=function()return v end})end end}end
local fields={}
for _,name in ipairs({'PlayerTransformTrack_Global','TransformTrackBlendPoint','PlayerTransformTrack_EntryPoint','PlayerTransformTrack_IntoCar'})do
    fields[#fields+1]={TrackName={ToString=function()return name end},PropertyName={ToString=function()return name end}}
end
local template={TimelineLength=2,FloatTracks=rows(fields),EventTracks=rows({
    {TrackName={ToString=function()return 'DoorShutNotify'end},CurveKeys={GetTimeRange=function(_,lo,hi)lo.MinTime=1.2505;hi.MaxTime=1.2505 end}}
}),IsValid=function()return true end}
local reset
RegisterLoadMapPreHook=function(fn)reset=fn end
StaticFindObject=function()return template end
local M=assert(loadfile('mod/PacificTogether/Scripts/passenger.lua'))()
local char={PlayerTransformTrack_Global=.5,TransformTrackBlendPoint=.2,PlayerTransformTrack_EntryPoint=.9,PlayerTransformTrack_IntoCar=.4}
local calls=0
char.EnterCarTimeline={SetPlaybackPosition=function(_,t,events,update)assert(t==1 and not events and not update);calls=calls+1 end}
local profile=M.timeline(char,true)
assert(profile.data.length==2 and profile.data.events.DoorShutNotify==1.2505)
local values=M.sample(profile,1)
local k={VLerp=function(_,a,b,u)return a+(b-a)*u end}
local position,percent=M.position(k,profile,values,10,20,30)
assert(math.abs(position-23)<1e-9 and percent==.5 and calls==1)
position,percent=M.position(k,{entering=false},{PlayerTransformTrack=.8},10,nil,30)
assert(position==26 and math.abs(percent-.2)<1e-9)
local function copy(p)return {X=p.X,Y=p.Y,Z=p.Z}end
local function component(y)
    local c={p={X=0,Y=y,Z=10}}
    function c:K2_GetComponentToWorld()return {Translation=copy(self.p)}end
    function c:K2_GetComponentRotation()return {Pitch=0,Yaw=0,Roll=0}end
    function c:K2_SetWorldLocationAndRotation(p)self.p=copy(p)end
    function c:K2_SetWorldTransform(t)self.p=copy(t.Translation)end
    return c
end
k.MakeRelativeTransform=function(_,t)return t end
k.InverseTransformRotation=function(_,_,r)return r end
k.TransformRotation=function(_,_,r)return r end
k.TransformLocation=function(_,_,p)return p end
local car={TempExitLocation_StartTrace=component(-50),TempExitLocation=component(-220),GetTransform=function()return {}end}
function car:LocateSafeExitPoint(out,failed)
    assert(self.TempExitLocation_StartTrace.p.Y==50 and self.TempExitLocation.p.Y==220)
    out.Translation=copy(self.TempExitLocation.p);failed.Failed_UsingSafetyTrace=false
end
local result,failed=M.exit(car,k)
assert(result.Translation.Y==220 and not failed and car.TempExitLocation.p.Y==-220 and car.TempExitLocation_StartTrace.p.Y==-50)
car.LocateSafeExitPoint=function()error('native trace failed')end
assert(not pcall(M.exit,car,k)and car.TempExitLocation.p.Y==-220 and car.TempExitLocation_StartTrace.p.Y==-50)
reset()
print('PASS native passenger: timeline/property mapping, no global callbacks, native blend, mirrored trace and error restoration')
