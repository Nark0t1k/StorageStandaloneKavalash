-- Storage production audit. No dependency on Kavalash_Logging.
-- Writes one aggregated native PZ log entry per batch *state* (PENDING_SQL, OK,
-- REFUSED or FAILED_AFTER_SQL), never one per individual item.
if not isServer or not isServer() then return {} end

local GameLogger = require("Kavalash_Base/GameLogger")
local Audit = {}
-- writeLog is the native PZ logger (with its own rotation per mask).
-- One mask per permanent propertyId; release/extension never renames logs.
local function maskForStorage(storageId)
    local id = tostring(storageId or "")
    if id:match("^ksh%-%d+$") then
        return "Kavalash_Storage_" .. id
    end
    -- Requests rejected before the claim could be resolved still need a trace.
    return "Kavalash_Storage_Unresolved"
end

local function clean(value)
    local text = tostring(value == nil and "" or value)
    return (text:gsub("[\r\n\t]", " "):gsub('"', "'"):sub(1, 256))
end

local function identity(player)
    if not player then return "unknown", "unknown" end
    local user = clean(player:getUsername())
    -- The B42 lookup returns a string: do not round-trip a 64-bit SteamID via Lua number.
    local steam = "unknown"
    if getSteamIDFromUsername then
        local ok, id = pcall(getSteamIDFromUsername, user)
        if ok and type(id)=="string" and id:match("^%d+$") and id~="0" then
            steam = clean(id)
        end
    end
    -- B42 Lua numbers are doubles. A Steam64 ID must never pass through
    -- tostring(player:getSteamID()), which silently loses low-order digits.
    if steam=="unknown" and type(KavalashStorageR10SteamId)=="function" then
        local ok, id = pcall(KavalashStorageR10SteamId,player)
        if ok and type(id)=="string" and id:match("^%d+$") and id~="0" then
            steam = clean(id)
        end
    end
    return user, steam
end

local function position(player)
    if not player then return "unknown" end
    return math.floor(player:getX()) .. ","
        .. math.floor(player:getY()) .. ","
        .. math.floor(player:getZ())
end

-- entries: { {fullType="Base.Nails", quantity=30, objects=30, mode="SIMPLE"}, ... }
-- For CHARGES, quantity is the number of resource units and objects is the
-- number of physical items. All values come from server-validated transfers.
function Audit.write(player, storageId, tx, action, result, entries, reason)
    local name, steam = identity(player)
    local aggregated, chargeUnits, unitModes = {}, {}, {}
    for _, entry in ipairs(type(entries) == "table" and entries or {}) do
        local typ = clean(entry.fullType)
        local amount = tonumber(entry.quantity)
        local objects = tonumber(entry.objects) or amount
        if typ ~= "" and amount and amount > 0 and amount == math.floor(amount)
            and objects and objects > 0 and objects == math.floor(objects) then
            aggregated[typ] = (aggregated[typ] or 0) + objects
            local mode = tostring(entry.mode or "")
            if mode == "CHARGES" then
                chargeUnits[typ] = (chargeUnits[typ] or 0) + amount
            end
            if mode == "SIMPLE" or mode == "CHARGES" or mode == "COMPLETE" then
                if unitModes[typ] and unitModes[typ] ~= mode then
                    unitModes[typ] = "MIXED"
                else
                    unitModes[typ] = mode
                end
            end
        end
    end
    local summary, modes, chargeSummary, count = {}, {}, {}, 0
    for typ, objects in pairs(aggregated) do
        count = count + objects
        summary[#summary + 1] = typ .. "=" .. tostring(objects)
        if unitModes[typ] then
            modes[#modes + 1] = typ .. "=" .. unitModes[typ]
        end
    end
    for typ, units in pairs(chargeUnits) do
        chargeSummary[#chargeSummary + 1] = typ .. "=" .. tostring(units)
    end
    table.sort(summary)
    table.sort(modes)
    table.sort(chargeSummary)
    local line = "v=3 action=" .. clean(action)
        .. " result=" .. clean(result)
        .. ' user="' .. name .. '"'
        .. " steam=" .. steam
        .. ' storageId="' .. clean(storageId) .. '"'
        .. " tx=" .. clean(tx)
        .. " total=" .. tostring(count)
        .. " items={" .. table.concat(summary, ";") .. "}"
        .. " chargeUnits={" .. table.concat(chargeSummary, ";") .. "}"
        .. " unitModes={" .. table.concat(modes, ";") .. "}"
        .. " pos=" .. position(player)
    if reason and tostring(reason) ~= "" then
        line = line .. ' reason="' .. clean(reason) .. '"'
    end
    local ok, err = GameLogger.write(maskForStorage(storageId), line)
    if not ok then
        print("[Kavalash_Storage/V2] AUDIT_WRITE_FAILED: " .. tostring(err))
    end
    return ok, err
end

return Audit
