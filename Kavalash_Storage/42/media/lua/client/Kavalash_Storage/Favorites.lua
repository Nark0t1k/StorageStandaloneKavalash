-- Client-only, user-editable favorites. Never stored in a character, claim or server save.
-- Disk I/O happens only when the menu opens or when a favorite changes.
local C = require("Kavalash_Storage/Config")
local Favorites = {}
Favorites.__index = Favorites

local function validType(value)
    return type(value)=="string" and #value>2 and #value<=128
        and not value:find("[%c%s/\\]") and value:find("^[^%.]+%..+$")~=nil
end

local function escape(value)
    return '"'..value:gsub('\\','\\\\'):gsub('"','\\"')..'"'
end

-- A deliberately small reader for the only JSON shape we persist:
-- {"version":1,"favorites":["Base.Nails",...]}.
-- Other document fields are ignored to permit manual additions by players.
local function parse(content)
    if type(content)~="string" or #content>C.MAX_FAVORITES*160+2048
        or not content:match("^%s*{") or not content:match("}%s*$") then
        return nil,"INVALID_JSON"
    end
    local array=content:match('"favorites"%s*:%s*(%b[])')
    if not array then return nil,"MISSING_FAVORITES" end
    local entries,position={},2
    while position<#array do
        local gap=array:sub(position):match("^%s*") or ""
        position=position+#gap
        if position>=#array then break end
        if array:sub(position,position)~='"' then return nil,"INVALID_ENTRY" end
        position=position+1
        local result={}
        local closed=false
        while position<#array do
            local ch=array:sub(position,position)
            if ch=='"' then position=position+1;closed=true;break end
            if ch=="\\" then
                position=position+1
                local escaped=array:sub(position,position)
                if escaped=='"' or escaped=="\\" or escaped=="/" then
                    ch=escaped
                else
                    return nil,"INVALID_ESCAPE"
                end
            end
            result[#result+1]=ch
            position=position+1
        end
        if not closed then return nil,"UNCLOSED_STRING" end
        entries[#entries+1]=table.concat(result)
        if #entries>C.MAX_FAVORITES then return nil,"TOO_MANY_FAVORITES" end
        local spaces=array:sub(position):match("^%s*") or ""
        position=position+#spaces
        if position<#array then
            if array:sub(position,position)~="," then return nil,"EXPECTED_COMMA" end
            position=position+1
            if not array:sub(position):match('^%s*"') then return nil,"TRAILING_COMMA" end
        end
    end
    local windowPart=content:match('"window"%s*:%s*(%b{})')
    local geometry
    if windowPart then
        local x=tonumber(windowPart:match('"x"%s*:%s*(-?%d+)'))
        local y=tonumber(windowPart:match('"y"%s*:%s*(-?%d+)'))
        local w=tonumber(windowPart:match('"width"%s*:%s*(%d+)'))
        local h=tonumber(windowPart:match('"height"%s*:%s*(%d+)'))
        if x and y and w and h and w>=650 and w<=8000
            and h>=450 and h<=5000 then
            geometry={x=x,y=y,width=w,height=h}
        end
    end
    local depositPart=content:match('"deposit"%s*:%s*(%b{})')
    local deposit={}
    if depositPart then
        for _,key in ipairs({"autoPack","allowSellable","allowUnwanted"}) do
            local value=depositPart:match('"'..key..'"%s*:%s*(%a+)')
            if value=="true" or value=="false" then deposit[key]=value=="true" end
        end
    end
    return entries,geometry,deposit
end

function Favorites.new(path)
    return setmetatable({path=path,order={},setByType={},windowLayout=nil,deposit={},readError=nil,saveError=nil},Favorites)
end

function Favorites.pathFor(username)
    local id=tostring(username or ""):gsub("[^%w_%-]","_")
    if id=="" then id="local" end
    return "Kavalash_Storage_Favorites_"..id:sub(1,64)..".json"
end

function Favorites.load(username)
    local self=Favorites.new(Favorites.pathFor(username))
    if not getFileReader then self.readError="READER_UNAVAILABLE";return self end
    local reader
    local opened,err=pcall(function() reader=getFileReader(self.path,false) end)
    if not opened then self.readError=tostring(err);return self end
    if not reader then return self end -- New profile; create only on first change.
    local lines,size={},0
    local ok,reason=pcall(function()
        while true do
            local line=reader:readLine()
            if line==nil then break end
            size=size+#line
            if size>C.MAX_FAVORITES*160+2048 then error("FILE_TOO_LARGE") end
            lines[#lines+1]=line
        end
    end)
    pcall(function() reader:close() end)
    if not ok then self.readError=tostring(reason);return self end
    local entries,layoutOrError,deposit=parse(table.concat(lines,"\n"))
    if not entries then self.readError=layoutOrError;return self end
    self.windowLayout=layoutOrError
    self.deposit=deposit or {}
    for _,fullType in ipairs(entries) do
        if validType(fullType) and not self.setByType[fullType] then
            self.setByType[fullType]=true
            self.order[#self.order+1]=fullType
        end
    end
    return self
end

function Favorites:has(fullType)
    return self.setByType[fullType]==true
end

function Favorites:types()
    local copy={}
    for i,fullType in ipairs(self.order) do copy[i]=fullType end
    return copy
end

function Favorites:save()
    if not self.path then return true end -- In-memory test/profile.
    -- Protect an unreadable user-edited file instead of silently replacing it.
    if self.readError then return false,self.readError end
    if not getFileWriter then return false,"WRITER_UNAVAILABLE" end
    local quoted={}
    for _,fullType in ipairs(self.order) do quoted[#quoted+1]=escape(fullType) end
    local layout=self.windowLayout
    local geometry=""
    if layout then
        geometry=',"window":{"x":'..layout.x..',"y":'..layout.y
            ..',"width":'..layout.width..',"height":'..layout.height..'}'
    end
    local content='{"version":1,"favorites":['..table.concat(quoted,",")..']'
        ..geometry..',"deposit":{'..
        '"autoPack":'..tostring(self:getDepositOption("autoPack"))..
        ',"allowSellable":'..tostring(self:getDepositOption("allowSellable"))..
        ',"allowUnwanted":'..tostring(self:getDepositOption("allowUnwanted"))..'}}\n'
    local writer
    local opened,openError=pcall(function() writer=getFileWriter(self.path,true,false) end)
    if not opened or not writer then return false,tostring(openError or "OPEN_FAILED") end
    local writeOk,writeError=pcall(function() writer:write(content) end)
    local closeOk,closeError=pcall(function() writer:close() end)
    if not writeOk then return false,tostring(writeError) end
    if not closeOk then return false,tostring(closeError) end
    return true
end

-- B42 ModOptions.ini stores tickbox|modOptionsID|optionID|boolean.
-- Read the former preference once, before native ModOptions can rewrite it.
local legacyAutoPack=true
if getFileReader then
    local reader
    pcall(function()
        reader=getFileReader("ModOptions.ini",false)
        if not reader then return end
        while true do
            local line=reader:readLine()
            if not line then break end
            local value=line:match("tickbox|Kavalash_Storage|AutoPack|(%a+)")
            if value=="true" or value=="false" then legacyAutoPack=value=="true";break end
        end
    end)
    if reader then pcall(function() reader:close() end) end
end

function Favorites:getDepositOption(key)
    local value=self.deposit[key]
    if value~=nil then return value end
    if key=="autoPack" then return legacyAutoPack end
    return true
end

function Favorites:setDepositOption(key,value)
    if key~="autoPack" and key~="allowSellable" and key~="allowUnwanted" then return false end
    if self:getDepositOption(key)==value then return true end
    local old=self.deposit[key]
    self.deposit[key]=value
    local ok,reason=self:save()
    if not ok then self.deposit[key]=old end
    return ok,reason
end

function Favorites:getWindowLayout()
    return self.windowLayout
end

function Favorites:setWindowLayout(x,y,w,h)
    x,y,w,h=math.floor(x),math.floor(y),math.floor(w),math.floor(h)
    local old=self.windowLayout
    if old and old.x==x and old.y==y
        and old.width==w and old.height==h then return true end
    self.windowLayout={x=x,y=y,width=w,height=h}
    return self:save()
end

function Favorites:toggle(fullType)
    if not validType(fullType) then return false,"INVALID_ITEM_TYPE" end
    if self:has(fullType) then
        self.setByType[fullType]=nil
        for i=#self.order,1,-1 do
            if self.order[i]==fullType then table.remove(self.order,i);break end
        end
    else
        if #self.order>=C.MAX_FAVORITES then return false,"LIMIT_REACHED" end
        self.setByType[fullType]=true
        self.order[#self.order+1]=fullType
    end
    local saved,reason=self:save()
    self.saveError=saved and nil or reason
    return true,reason
end

return Favorites
