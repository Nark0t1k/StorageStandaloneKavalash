-- Server-only weight normalization for B42 items with zero actualWeight.
-- These fields are read only during deposits or reconstructed withdrawals.
local Weight = {}

local function positive(value)
    local n=tonumber(value)
    return n and n>0 and n<math.huge and n or nil
end

function Weight.of(item)
    if not item then return 0 end
    local weight=positive(item:getActualWeight()) or positive(item:getWeight())
    if weight then return weight end
    local script=item:getScriptItem()
    if script then
        weight=positive(script:getActualWeight())
        if weight then return weight end
    end
    return 0
end

return Weight
