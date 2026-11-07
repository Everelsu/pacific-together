-- Use the shipped driver's timelines without firing their global controller/possession callbacks.
local M = {}
local templates = {}
RegisterLoadMapPreHook(function() templates={} end)
function M.timeline(char, entering)
    local name=entering and 'EnterCarTimeline' or 'ExitCarTimeline'
    local data=templates[name]
    if not data then
        local template=StaticFindObject('/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C:'..name..'_Template')
        assert(template and template:IsValid(),'missing native passenger timeline '..name)
        data={fields={},events={},length=template.TimelineLength}
        template.FloatTracks:ForEach(function(_,entry)
            local track=entry:get();data.fields[track.TrackName:ToString()]=track.PropertyName:ToString()
        end)
        template.EventTracks:ForEach(function(_,entry)
            local track=entry:get();local lo,hi={},{}
            track.CurveKeys:GetTimeRange(lo,hi)
            data.events[track.TrackName:ToString()]=lo.MinTime
        end)
        templates[name]=data
    end
    return {char=char,component=char[name],data=data,entering=entering}
end
function M.sample(profile,time)
    profile.component:SetPlaybackPosition(math.min(time,profile.data.length),false,false)
    local values={}
    for key,property in pairs(profile.data.fields)do values[key]=profile.char[property]end
    return values
end
function M.position(k,profile,values,from,door,to)
    if not profile.entering then return k:VLerp(from,to,values.PlayerTransformTrack),1-values.PlayerTransformTrack end
    local a=k:VLerp(from,door,values.PlayerTransformTrack_EntryPoint)
    local b=k:VLerp(door,to,values.PlayerTransformTrack_IntoCar)
    return k:VLerp(b,a,values.TransformTrackBlendPoint),values.PlayerTransformTrack_Global
end
-- Mirror the native trace rig for one synchronous call; retain its obstacle/ground/radial fallback checks.
function M.exit(car,k)
    local saved={}
    for _,name in ipairs({'TempExitLocation_StartTrace','TempExitLocation'})do
        local component=car[name]
        local relative=k:MakeRelativeTransform(component:K2_GetComponentToWorld(),car:GetTransform())
        saved[#saved+1]={component=component,transform=component:K2_GetComponentToWorld(),relative=relative,
            rotation=k:InverseTransformRotation(car:GetTransform(),component:K2_GetComponentRotation())}
    end
    for _,entry in ipairs(saved)do
        local p,r=entry.relative.Translation,entry.rotation
        entry.component:K2_SetWorldLocationAndRotation(k:TransformLocation(car:GetTransform(),{X=p.X,Y=-p.Y,Z=p.Z}),
            k:TransformRotation(car:GetTransform(),{Pitch=r.Pitch,Yaw=-r.Yaw,Roll=-r.Roll}),false,{},true)
    end
    local transform,failed={},{}
    local ok,err=pcall(function()car:LocateSafeExitPoint(transform,failed)end)
    for _,entry in ipairs(saved)do entry.component:K2_SetWorldTransform(entry.transform,false,{},true)end
    assert(ok,err)
    return transform,failed.Failed_UsingSafetyTrace
end
return M
