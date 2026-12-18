-- One session-local basket, keyed by the server's exact item-state key.
local C = require("Kavalash_Storage/Config")
local Texts = require("Kavalash_Storage/Texts")
local Selection = {}
Selection.__index = Selection
function Selection.new() return setmetatable({entries={},order={}},Selection) end
function Selection:clear() self.entries={}; self.order={} end
function Selection:get(key) return self.entries[key] end
function Selection:remove(key)
    self.entries[key]=nil
    for i=#self.order,1,-1 do if self.order[i]==key then table.remove(self.order,i) end end
end
function Selection:set(row, text)
    local number=tonumber(text)
    if number == 0 or text == "" then self:remove(row.key); return true end
    if not self.entries[row.key] then
        if #self.order>=2*C.MAX_BATCH then return false end
        self.order[#self.order+1]=row.key
    end
    -- Preserve invalid text/shortages for correction; never silently withdraw
    -- a different quantity to the one the player entered.
    self.entries[row.key]={row=row,text=tostring(text),quantity=number}
    return true
end
function Selection:refresh(rows)
    for _, row in ipairs(rows or {}) do
        local entry=self.entries[row.key]
        if entry then
            if row.fullType then entry.row=row else entry.row.count=0 end
        end
    end
end
function Selection:totals(exclude)
    local out={count=0,completeCount=0,stackCount=0,weight=0,references=0,
        completeReferences=0,stackReferences=0,invalid=false,shortage=false,unknownWeight=false}
    for _,key in ipairs(self.order) do
        local e=self.entries[key]
        if e and key~=exclude then
            out.references=out.references+1
            local n=e.quantity
            if not n or n~=n or n==math.huge or n<1 or n~=math.floor(n) then out.invalid=true
            else
                -- CHARGES stock and requested amounts count resource units.
                -- Each full/partial restored object occupies one physical
                -- item and the UI weight is an estimate, checked by server.
                local max=tonumber(e.row.maxUses) or 1
                local physical=e.row.mode=="CHARGES"
                    and math.ceil(n/math.max(1,max)) or n
                out.count=out.count+physical
                if e.row.mode=="COMPLETE" then
                    out.completeCount=out.completeCount+physical
                    out.completeReferences=out.completeReferences+1
                elseif e.row.mode=="SIMPLE" or e.row.mode=="CHARGES" then
                    out.stackCount=out.stackCount+physical
                    out.stackReferences=out.stackReferences+1
                    if e.row.mode=="CHARGES" and n>C.MAX_CHARGE_TRANSFER_UNITS then
                        out.invalid=true
                    end
                else
                    out.invalid=true
                end
                out.weight=out.weight+physical*(tonumber(e.row.weight) or 0)
                if n>(tonumber(e.row.count) or 0) then out.shortage=true end
                if e.row.weightKnown==false or not tonumber(e.row.weight) then out.unknownWeight=true end
            end
        end
    end
    return out
end
function Selection:maximum(row,available)
    local t=self:totals(row.key)
    if t.invalid or t.shortage or t.unknownWeight or row.weightKnown==false then return 0 end
    local weight=tonumber(row.weight)
    if not weight or weight<0 then return 0 end
    local isComplete=row.mode=="COMPLETE"
    local remaining=math.max(0,(isComplete and C.MAX_BATCH or C.MAX_STACK_ITEMS)
        -(isComplete and t.completeCount or t.stackCount))
    -- Preserve the SQL reference cap independently for each family.
    if (isComplete and t.completeReferences>=C.MAX_BATCH)
        or (not isComplete and t.stackReferences>=C.MAX_BATCH) then return 0 end
    local byWeight=weight>0 and math.floor((available-t.weight+0.000001)/weight) or remaining
    local items=math.max(0,math.min(remaining,byWeight))
    local uses=row.mode=="CHARGES" and math.max(1,tonumber(row.maxUses) or 1) or 1
    local amount=math.min(tonumber(row.count) or 0,items*uses)
    if row.mode=="CHARGES" then amount=math.min(amount,C.MAX_CHARGE_TRANSFER_UNITS) end
    return math.max(0,amount)
end
function Selection:requests(available)
    local t=self:totals()
    if t.invalid then return nil,Texts.get("InvalidSelectionQuantity") end
    if t.shortage then return nil,Texts.get("InsufficientStock") end
    if t.unknownWeight then return nil,Texts.get("UnknownWeight") end
    if t.count==0 then return nil,Texts.get("NeedSelection") end
    if t.completeCount>C.MAX_BATCH or t.completeReferences>C.MAX_BATCH
        or t.stackCount>C.MAX_STACK_ITEMS or t.stackReferences>C.MAX_BATCH then
        return nil,Texts.get("ErrorBatchLimit")
    end
    if t.weight>available+0.000001 then return nil,Texts.get("TooHeavy") end
    local result={}
    for _,key in ipairs(self.order) do result[#result+1]={key=key,quantity=self.entries[key].quantity} end
    return result
end
return Selection
