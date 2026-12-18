-- Storage-only vehicle cargo detection, shared by client and authoritative server.
-- B42's native trunk flag does not cover every named cargo part from vehicle mods.
local VehicleTrunks = {}

local function truckBed(value)
    return value == "TruckBed" or value:match("^TruckBed%d+$") ~= nil
end

local function roofRack(value)
    -- KI5 examples include M998Roofrack (part) and Roofrack (area).
    -- Match named roof-rack cargo variants without hard-coding vehicle models.
    return value:lower():match("^[%w_]*roofrack[%w_]*$") ~= nil
end

function VehicleTrunks.isSupported(part)
    -- The category must reference a real vehicle inventory, not a door,
    -- decorative cover, barrier, or access point without storage.
    if not part or not part:getItemContainer() then return false end
    if part:isVehicleTrunk() then return true end

    local id=tostring(part:getId() or "")
    local area=tostring(part:getArea() or "")

    -- KI5 cargo parts use M998Trunk, M101A3Trunk, TruckBed and
    -- M998Roofrack (Roofrack area). Require a real ItemContainer above;
    -- glove boxes, seats and decorative parts are not included.
    if truckBed(id) or truckBed(area) then return true end
    if roofRack(id) or roofRack(area) then return true end
    return id:match("^[%w_]*Trunk%d*$") ~= nil
end

return VehicleTrunks
