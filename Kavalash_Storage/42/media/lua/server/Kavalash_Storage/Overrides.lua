-- Server-side immutable lookup table, loaded only once via require.
local Catalog=require("Kavalash_Storage/Catalog")
local rules=require("Kavalash_Storage/ClassificationOverrides")
if type(rules)~="table" then
    error("[Kavalash_Storage] ClassificationOverrides must return a table")
end
local byFullType={}
local enabled=false
for fullType,rule in pairs(rules) do
    if type(fullType)~="string" or #fullType>256
        or not fullType:match("^[A-Za-z0-9_.-]+$")
        or not fullType:find(".",1,true) or type(rule)~="table" then
        error("[Kavalash_Storage] Invalid override FullType: "..tostring(fullType))
    end
    local theme,sub=rule.theme,rule.subcategory or ""
    if not Catalog.validPath(theme,sub) then
        error("[Kavalash_Storage] Invalid destination for "..fullType..": "
              ..tostring(theme).."/"..tostring(sub))
    end
    byFullType[fullType]="ksh|"..theme.."|"..sub
    enabled=true
end
local Overrides={}
function Overrides.category(fullType) return byFullType[fullType] end
function Overrides.enabled() return enabled end
return Overrides
