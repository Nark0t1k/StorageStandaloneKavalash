-- Production V1: storage identity is the persistent Safehouse propertyId.
-- The abandoned JSON V1 index and claims/*.json are never read or migrated.
if not isServer or not isServer() then return {} end
local SafeStore=require("Kavalash_SafehouseClaim/Store")
local SafeCore=require("Kavalash_SafehouseClaim/Core")
local Store={}
function Store.resolve(house)
    if not house then return nil,"NO_CLAIM" end
    local propertyId,err=SafeStore.propertyId(SafeCore.keyForSafehouse(house))
    if not propertyId then return nil,"PROPERTY_ID_ERROR:"..tostring(err) end
    if not tostring(propertyId):match("^ksh%-%d+$") then
        return nil,"INVALID_PROPERTY_ID"
    end
    return tostring(propertyId)
end
return Store
