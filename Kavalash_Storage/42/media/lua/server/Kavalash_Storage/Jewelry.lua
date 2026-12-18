-- Server-only policy for vanilla B42 cosmetic jewellery. No snapshots are
-- retained: every accepted item is represented by a vanilla FullType and count.
-- A family whitelist prevents glasses, watches, scarves and modded accessories
-- from being flattened simply because the script advertises Cosmetic=true.
local Jewelry = {}

local prefixes = {
    "Ring_", "Bracelet_", "Earring_", "Necklace_", "NecklaceLong_",
    "NoseRing_", "NoseStud_", "BellyButton_", "Choker_", "LipRing_",
    "LipStud_", "Piercing_", "Anklet_",
}

local function isJewelryName(name)
    if name=="Locket" or name=="Choker" then return true end
    for _,prefix in ipairs(prefixes) do
        if name:sub(1,#prefix)==prefix then return true end
    end
    return false
end

local function cosmeticClothing(script)
    if not script or not script:isCosmetic() then return false end
    local kind=tostring(script:getItemType() or ""):lower()
    return kind=="base:clothing" or kind=="clothing"
end

local function normalizedName(name)
    local suffix=name:match("^Ring_Left_MiddleFinger_(.+)$")
        or name:match("^Ring_Left_RingFinger_(.+)$")
        or name:match("^Ring_Right_MiddleFinger_(.+)$")
        or name:match("^Ring_Right_RingFinger_(.+)$")
    if suffix then return "Ring_Left_MiddleFinger_"..suffix end

    -- Only known alternate wearing slots are equivalent physical models.
    local left=name:gsub("^Bracelet_BangleRight","Bracelet_BangleLeft")
        :gsub("^Bracelet_ChainRight","Bracelet_ChainLeft")
        :gsub("^Bracelet_RightFriendship","Bracelet_LeftFriendship")
    if left~=name then return left end

    -- B42 small loop earrings can be switched between earlobe and ear top.
    local earring=name:match("^Earring_LoopSmall_(.+)_Top$")
    if earring then return "Earring_LoopSmall_"..earring.."_Both" end
    return name
end

-- Returns nil for anything outside the cosmetic vanilla jewellery policy.
-- Missing/changed canonical scripts never produce an invalid stored FullType.
function Jewelry.canonical(item)
    if not item then return nil end
    local fullType=tostring(item:getFullType() or "")
    local name=fullType:match("^Base%.([%w_]+)$")
    if not name or not isJewelryName(name) then return nil end
    if not cosmeticClothing(item:getScriptItem()) then return nil end

    local target="Base."..normalizedName(name)
    if target~=fullType then
        local manager=getScriptManager and getScriptManager() or nil
        local script=manager and manager:FindItem(target) or nil
        -- Keep the original valid jewellery SIMPLE, rather than saving
        -- a canonical item which might not exist on this B42 revision.
        if not cosmeticClothing(script) then return fullType end
    end
    return target
end

return Jewelry
