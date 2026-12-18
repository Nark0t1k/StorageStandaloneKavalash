if not isServer or not isServer() then return end
local C = require("Kavalash_Storage/Config")
local Core = require("Kavalash_SafehouseClaim/Core")
local Store = require("Kavalash_SafehouseClaim/Store")
local Upgrades = require("Kavalash_SafehouseClaim/Upgrades")
local Json = require("Kavalash_Base/JsonFile")
-- Private ACL only. Never publish this file to a web root.
-- The external reader checks freshness, world and the actual whitelist.
local PATH = "Kavalash_Storage_WebAccess.json"
local last = 0
local function export()
    local now = getTimestamp()
    local rows = {}
    if C.allowAccess() and Store.canWrite() then
        for _, house in ipairs(Core.safehouseList()) do
            local key = Core.keyForSafehouse(house)
            local setting = Store.setting(key)
            local id = setting.propertyId
            local owner = tostring(house:getOwner() or "")
            if type(id) == "string" and id:match("^ksh%-%d+$")
                and owner ~= "" and setting.upgrades.storageEnabled then
                local users = {[owner] = {view=true, withdraw=C.allowWithdraw()}}
                for _, member in ipairs(Core.membersOf(house)) do
                    if member ~= owner and Core.isSafehouseMember(house, member) then
                        local access = Store.memberStorageAccess(key, member)
                        if access.view then
                            users[member] = {view=true, withdraw=C.allowWithdraw() and access.withdraw}
                        end
                    end
                end
                rows[#rows+1] = {id=id, title=tostring(house:getTitle() or ""),
                    owner=owner, users=users, capacity=Upgrades.capacity(setting.upgrades.capacityLevel)}
            end
        end
    end
    local ok = Json.write(PATH, {version=1, world=getServerName(),
        generatedAt=now, properties=rows})
    if not ok then error("ACL_WRITE_FAILED") end
end
local function publish(force)
    local now = getTimestamp()
    if not force and now-last < 15 then return end
    last=now
    local ok = pcall(export)
    if not ok then
        -- Do not keep refreshing old authorizations on errors.
        pcall(Json.write, PATH, {version=1, world=getServerName(),
            generatedAt=0, properties={}})
        print("[Kavalash_Storage] Web ACL export failed")
    end
end
Events.OnInitGlobalModData.Add(function() publish(true) end)
Events.EveryOneMinute.Add(function() publish(false) end)
