-- Production SQLite item classification: declared B42 ItemType, never DisplayCategory.
-- SIMPLE intentionally discards per-instance custom state; refusal rules take priority.
local Jewelry = require("Kavalash_Storage/Jewelry")
local VehicleParts = require("Kavalash_Storage/VehicleParts")
local Policy = {}

Policy.Mode = {SIMPLE="SIMPLE", CHARGES="CHARGES", COMPLETE="COMPLETE", REFUSED="REFUSED"}

local function result(mode, reason, charges, maxUses)
    return {mode=mode, reason=reason, charges=charges or 0, maxUses=maxUses or 0}
end
local function refused(reason) return result(Policy.Mode.REFUSED, reason) end
local function simple() return result(Policy.Mode.SIMPLE) end
local function complete() return result(Policy.Mode.COMPLETE) end

local function lower(s) return string.lower(tostring(s or "")) end
-- B42 declares the script class using ItemType = base:normal, base:weapon,
-- base:clothing, etc. The display category is only a browsing label.
local function itemType(item)
    local script=item:getScriptItem()
    local raw=script and script:getItemType() or item:getItemType()
    local value=lower(raw)
    -- ItemType.toString() exposes the namespaced id. Accept the simple
    -- enum spelling too (e.g. "NORMAL") without relying on the mod namespace.
    return value:match("base:([%w_]+)") or value:match("([%w_]+)$") or ""
end
-- Narrow compatibility guard: historical SIMPLE rows of vehicle parts
-- remain withdrawable after new deposits switch to COMPLETE.
function Policy.isNormalVehiclePart(item)
    return item~=nil and itemType(item)=="normal" and VehicleParts.isPart(item)
end

local function charges(item, invalidReason)
    local max = tonumber(item:getMaxUses())
    local used = tonumber(item:getCurrentUses())
    if not max or max<=0 or max~=math.floor(max)
        or not used or used<=0 or used>max or used~=math.floor(used) then
        return refused(invalidReason)
    end
    return result(Policy.Mode.CHARGES, nil, used, max)
end

function Policy.classify(item)
    if not item then return refused("INVALID_ITEM") end
    local fullType = tostring(item:getFullType() or "")
    if fullType=="" then return refused("INVALID_FULL_TYPE") end

    -- Refusals are decided before any normalization or native snapshot.
    local kind=itemType(item)
    if kind=="key" or instanceof(item,"Key") then return refused("KEY_NOT_ALLOWED") end
    if fullType=="Base.VHS_Home" or fullType=="Base.VHS_Retail" then
        return refused("VHS_NOT_ALLOWED")
    end
    if kind=="map" or instanceof(item,"MapItem") or item:IsMap() then
        return refused("MAP_NOT_ALLOWED")
    end
    if item:isFluidContainer() then
        return item:isEmptyOfFluid() and simple() or refused("LIQUID_NOT_ALLOWED")
    end
    if instanceof(item,"InventoryContainer") and not item:isEmpty() then
        return refused("CONTAINER_NOT_EMPTY")
    end

    -- All B42 literature is SIMPLE, including books without skills or recipes.
    -- Key, map and VHS refusals above still take priority.
    if kind=="literature" then return simple() end
    if kind=="food" or instanceof(item,"Food") then
        if item:canAge() then return refused("PERISHABLE_FOOD") end
        if (tonumber(item:getMaxUses()) or 0)>1 then
            return charges(item,"INVALID_FOOD_USES")
        end
        return simple()
    end

    -- Cosmetic vanilla jewellery is the explicit clothing exception. The
    -- canonical item ID is reconstructed on withdrawal, without instance state.
    local canonical=Jewelry.canonical(item)
    if canonical then
        local entry=simple()
        entry.canonicalType=canonical
        return entry
    end

    -- Vehicle parts are a deliberate exception for base:normal: their
    -- individual condition must survive a storage round-trip. Use the same
    -- VehicleMaintenance identification as the vehicle catalog, excluding
    -- the seven service tools that remain in Workshop > Mechanics.
    if kind=="normal" and VehicleParts.isPart(item) then return complete() end

    -- The declared B42 ItemType owns the storage mode otherwise, regardless
    -- of DisplayCategory or module prefix (Base, KavalashSystem, OCP, ...).
    if kind=="weapon" or kind=="clothing" or kind=="weaponpart"
        or kind=="container" then return complete() end
    if kind=="drainable" then
        return charges(item,"INVALID_DRAINABLE_USES")
    end
    -- Other B42 normal items remain flattened, including custom ModData.
    -- SIMPLE stores fullType + count, not an item-state snapshot.
    if kind=="normal" or kind=="radio" or kind=="alarmclock"
        or kind=="alarmclockclothing" then return simple() end

    -- Unrecognised/custom ItemTypes: preserve concrete native state; do not
    -- infer a COMPLETE mode from a presentation category alone.
    if instanceof(item,"HandWeapon") or instanceof(item,"Clothing")
        or instanceof(item,"WeaponPart") or instanceof(item,"InventoryContainer") then
        return complete()
    end
    if instanceof(item,"DrainableComboItem") then
        return charges(item,"INVALID_DRAINABLE_USES")
    end
    if instanceof(item,"AlarmClock") or instanceof(item,"AlarmClockClothing")
        or instanceof(item,"Radio") then return simple() end

    -- For unknown ItemTypes, keep the original conservative state fallback.
    if item:getCondition()<item:getConditionMax() then return complete() end
    if item:isCustomName() or item:isCustomColor() or item:isCustomWeight()
        or item:hasModData() then return complete() end
    return simple()
end

return Policy
