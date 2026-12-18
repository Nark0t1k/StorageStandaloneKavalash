-- User-facing transfer feedback. Technical error codes stay in server audit logs.
-- A refused item type is provided by authoritative server validation whenever
-- one exact object is responsible. Do not guess a culprit for a batch error.
local Texts = require("Kavalash_Storage/Texts")
local Messages = {}

local reasons={
    DEPOSIT_FILTERED="DepositFiltered",
    BLACKLISTED="ErrorBlacklisted",
    MAGAZINE_NOT_EMPTY="ErrorMagazineNotEmpty",
    CONTAINER_NOT_EMPTY="ErrorContainerNotEmpty",
    CONTAINER_FULL="ErrorContainerFull",
    DESTINATION_REFUSED_ITEM="ErrorDestinationRefused",
    KEY_NOT_ALLOWED="ErrorKey",
    VHS_NOT_ALLOWED="ErrorVHS",
    MAP_NOT_ALLOWED="ErrorMap",
    LIQUID_NOT_ALLOWED="ErrorLiquid",
    PERISHABLE_FOOD="ErrorPerishable",
    INVALID_FOOD_USES="ErrorInvalidCharges",
    INVALID_DRAINABLE_USES="ErrorInvalidCharges",
    INVALID_ITEM="ErrorInvalidItem",
    INVALID_FULL_TYPE="ErrorInvalidItem",
    ITEM_NOT_FOUND="ErrorItemMoved",
    INSUFFICIENT_OR_CHANGED="ErrorStockChanged",
    GROUP_STOCK_CHANGED="ErrorStockChanged",
    CLASSIFICATION_CHANGED="ErrorItemChanged",
    ITEM_NO_LONGER_ALLOWED="ErrorItemChanged",
    INVALID_QUANTITY="ErrorInvalidQuantity",
    INVALID_SELECTION="ErrorInvalidSelection",
    INVALID_ROW="ErrorInvalidSelection",
    INVALID_ITEM_ID="ErrorInvalidSelection",
    INVALID_COMPLETE_ROW="ErrorInvalidSelection",
    INVALID_COMPLETE_ID="ErrorInvalidSelection",
    INVALID_GROUP_SELECTION="ErrorInvalidSelection",
    DUPLICATE_ROW="ErrorInvalidSelection",
    BATCH_TOO_LARGE="ErrorBatchLimit",
    STACK_BATCH_LIMIT="ErrorBatchLimit",
    COMPLETE_BATCH_LIMIT="ErrorBatchLimit",
    SQL_BATCH_LIMIT="ErrorBatchLimit",
    DEPOSIT_SELECTION_LIMIT="ErrorDepositLimit",
    STACK_UNITS_LIMIT="ErrorStackLimit",
    INCONSISTENT_MAX_USES="ErrorItemChanged",
    STORAGE_FULL="ErrorStorageFull",
    STORAGE_NOT_ACTIVE="ErrorStorageInactive",
    ACCESS_DENIED="ErrorAccessDenied",
    NO_ACCESS="ErrorAccessDenied",
    TOO_FAR="ErrorTooFar",
    VEHICLE_UPGRADE_REQUIRED="ErrorVehicleUpgradeRequired",
    VEHICLE_UNAVAILABLE="ErrorVehicleUnavailable",
    VEHICLE_INACCESSIBLE="ErrorVehicleInaccessible",
    VEHICLE_MOVING="ErrorVehicleMoving",
    VEHICLE_MOVED="ErrorVehicleMoved",
    TRANSFER_MOVED="ErrorMoved",
    TRANSFER_ALREADY_PENDING="ErrorAlreadyPending",
    TRANSFER_EXPIRED="ErrorExpired",
    SESSION_INVALID="ErrorExpired",
    TOO_EARLY="ErrorTooEarly",
    UNKNOWN_ITEM="ErrorItemChanged",
    CREATE_FAILED="ErrorItemChanged",
    MISSING_PREVIEW="ErrorItemChanged",
    PREVIEW_FAILED="ErrorItemChanged",
    DESTINATION_REFUSED_STACK="ErrorDestinationRefused",
    ITEM_REFUSED="ErrorItemDisallowed",
    DESTINATION_REFUSED="ErrorDestinationRefused",
    JAR_UPDATE_REQUIRED="ErrorServiceUnavailable",
    FILTER_JAR_UPDATE_REQUIRED="ErrorServiceUnavailable",
    BRIDGE_NOT_LOADED="ErrorTechnical",
    INSTANCE_UNAVAILABLE="ErrorTechnical",
    SQL_COMMITTED_VANILLA_FAILED="ErrorCommitted",
}
local aliases={
    R8_ITEM_NOT_FOUND="ITEM_NOT_FOUND",
    R8_INSUFFICIENT_OR_CHANGED="INSUFFICIENT_OR_CHANGED",
    R18_GROUP_STOCK_CHANGED="GROUP_STOCK_CHANGED",
    R8_DESTINATION_REFUSED_ITEM="DESTINATION_REFUSED_ITEM",
    R10_DESTINATION_REFUSED_ITEM="DESTINATION_REFUSED_ITEM",
    R13_DESTINATION_REFUSED_ITEM="DESTINATION_REFUSED_ITEM",
    R13_DESTINATION_REFUSED_STACK="DESTINATION_REFUSED_STACK",
    R8_INVALID_SELECTION="INVALID_SELECTION",
    R13_INVALID_SELECTION="INVALID_SELECTION",
    R8_CLASSIFICATION_CHANGED="CLASSIFICATION_CHANGED",
    R13_ITEM_NO_LONGER_ALLOWED="ITEM_NO_LONGER_ALLOWED",
    R10_ITEM_NO_LONGER_ALLOWED="ITEM_NO_LONGER_ALLOWED",
    R8_CONTAINER_FULL="CONTAINER_FULL",
    R10_CONTAINER_FULL="CONTAINER_FULL",
    R13_CONTAINER_FULL="CONTAINER_FULL",
    R15_DEPOSIT_SELECTION_LIMIT="DEPOSIT_SELECTION_LIMIT",
    R15_SQL_BATCH_LIMIT="SQL_BATCH_LIMIT",
    R15_STACK_UNITS_LIMIT="STACK_UNITS_LIMIT",
    R15_INCONSISTENT_MAX_USES="INCONSISTENT_MAX_USES",
    R18_JAR_UPDATE_REQUIRED="JAR_UPDATE_REQUIRED",
    R11_JAR_UPDATE_REQUIRED="JAR_UPDATE_REQUIRED",
    R11_FILTER_JAR_UPDATE_REQUIRED="JAR_UPDATE_REQUIRED",
    R16_JAR_UPDATE_REQUIRED="JAR_UPDATE_REQUIRED",
    R8_SQL_COMMITTED_VANILLA_FAILED="SQL_COMMITTED_VANILLA_FAILED",
    R10_SQL_COMMITTED_VANILLA_FAILED="SQL_COMMITTED_VANILLA_FAILED",
    R13_SQL_COMMITTED_VANILLA_FAILED="SQL_COMMITTED_VANILLA_FAILED",
}
-- Not all server codes are literal reason identifiers. R8_ITEM_REFUSED wraps
-- a safe V2Policy rejection, while R12_SQL may wrap an SQLite status.
local function normalize(code)
    code=tostring(code or "")
    local policy=code:match("^R8_ITEM_REFUSED:%s*([A-Z_0-9]+)$")
    if policy then return policy end
    if code:match("^R8_CLASSIFICATION_CHANGED:") then
        return "CLASSIFICATION_CHANGED"
    end
    -- Java bridge failures wrap SQLException status as FAIL:SQLException:CODE.
    local sql=code:match("^R%d+_SQL:FAIL:SQLException:([A-Z_0-9]+)$")
        or code:match("^R%d+_SQL:([A-Z_0-9]+)$")
    if sql and reasons[sql] then return sql end
    if aliases[code] then return aliases[code] end
    local rest=code:match("^R%d+_([A-Z_0-9]+)$")
    if rest and reasons[rest] then return rest end
    if reasons[code] then return code end
    return nil
end

function Messages.isStorageFull(code)
    return normalize(code)=="STORAGE_FULL"
end

function Messages.reason(code)
    return Texts.get(reasons[normalize(code)] or "ErrorTechnical")
end

local function localizedItemName(fullType)
    if type(fullType)~="string" or #fullType>256 or
        not fullType:match("^[%w_%.%-]+$") or not fullType:find(".",1,true)
        then return nil end
    local name
    if type(getItemNameFromFullType)=="function" then
        local ok,translated=pcall(getItemNameFromFullType,fullType)
        if ok and translated and translated~="" and translated~=fullType then
            name=tostring(translated)
        end
    end
    if not name and getScriptManager then
        local ok,script=pcall(function()
            return getScriptManager():FindItem(fullType)
        end)
        if ok and script and script.getDisplayName then
            local good,display=pcall(script.getDisplayName,script)
            if good and display and display~="" then name=tostring(display) end
        end
    end
    return name or fullType
end

function Messages.transfer(code,itemType,operation)
    local action=operation=="deposit" and "ErrorDeposit"
        or operation=="withdraw" and "ErrorWithdrawal" or "ErrorTransfer"
    local name=localizedItemName(itemType)
    local subject=name and (" « "..name.." »") or ""
    return Texts.get(action)..subject.." : "..Messages.reason(code)
end

function Messages.page(code)
    if code=="R11_JAR_UPDATE_REQUIRED" or code=="R11_FILTER_JAR_UPDATE_REQUIRED" then
        return Texts.get("ErrorServiceUnavailable")
    end
    return Texts.get("ReadErrorFriendly")..Messages.reason(code)
        .." "..Texts.get("ReadRefresh")
end

return Messages

