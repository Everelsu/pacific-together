local cabin = dofile("mod/PacificTogether/Scripts/vehicle/car_cabin.lua")
local function mesh(name)
    return {GetFName=function() return {ToString=function() return name end} end}
end
local base = mesh("SM_PlayerCar_Interior_01")
local crew = mesh("SM_PlayerCar_Interior_4P")
local function slot(id)
    return {RelativeLocation={X=0,Y=id,Z=0}, GetAddress=function() return id end,
        K2_SetRelativeLocation=function(self,p) self.RelativeLocation=p end}
end
local car = {Interior={StaticMesh=base, SetStaticMesh=function(self,m) self.StaticMesh=m end},
    SLOT_BackSeatLeft=slot(1), SLOT_BackSeatRight=slot(2)}
local function apply()
    cabin.apply(car,function(o) return o~=nil end,print)
    assert(not cabin.warned)
end
StaticFindObject=function() return nil end
LoadAsset=function(path)
    if path == "/Game/Characters/PlayerCar/Art/Meshes/SM_PlayerCar_Interior_4P.SM_PlayerCar_Interior_4P" then return crew end
    assert(path:match("Interior_01%.SM_PlayerCar_Interior_01$"))
    return base
end
for _,limit in ipairs({2,3,4,2}) do
    for _,guests in ipairs({0,limit-1,0}) do
        cabin.host({armed=true,limit=limit},guests)
        apply()
        assert(cabin.ready == (limit>2))
        assert(car.Interior.StaticMesh == (limit>2 and crew or base))
        assert(car.SLOT_BackSeatLeft.RelativeLocation.X == (limit>2 and -85 or 0))
        assert(car.SLOT_BackSeatRight.RelativeLocation.X == car.SLOT_BackSeatLeft.RelativeLocation.X)
    end
end
cabin.reset()
assert(not cabin.received and not cabin.ready)
assert(cabin.receive("4:DPL")=="DPL")
car.Interior.StaticMesh=mesh("SM_PlayerCar_Interior_01_Intro")
apply()
assert(not cabin.ready)
car.Interior.StaticMesh=base
apply()
assert(cabin.ready and car.Interior.StaticMesh==crew)
assert(cabin.receive("P")=="P")
apply()
assert(not cabin.ready and car.Interior.StaticMesh==base)
LoadAsset=function() return nil end
cabin.receive("4:")
apply()
assert(not cabin.ready and car.Interior.StaticMesh==base)
print("Cabin checks passed")
