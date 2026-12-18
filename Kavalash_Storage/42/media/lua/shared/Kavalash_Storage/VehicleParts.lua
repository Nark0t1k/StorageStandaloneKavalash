-- Vehicle-specific identification shared by catalogue and storage policy.
-- No PZ APIs beyond those already used by Catalog.lua; no item scans.
local VehicleParts = {}
local serviceTools={
    ["Base.Jack"]=true,["Base.LugWrench"]=true,["Base.TirePump"]=true,
    ["Base.TireIron"]=true,["Base.CarBatteryCharger"]=true,
    ["Base.PetrolCan"]=true,["Base.JerryCan"]=true,
}
function VehicleParts.isServiceTool(fullType)
    return serviceTools[tostring(fullType or "")] == true
end
function VehicleParts.isPart(item)
    return item~=nil
        and not VehicleParts.isServiceTool(item:getFullType())
        and tostring(item:getDisplayCategory() or "")=="VehicleMaintenance"
end
return VehicleParts
