require "ISUI/ISCollapsableWindow"
require "ISUI/ISTextEntryBox"
require "ISUI/ISButton"
require "ISUI/ISContextMenu"
require "ISUI/ISModalDialog"

local C = require("Kavalash_Storage/Config")
local Catalog = require("Kavalash_Storage/Catalog")
local Texts = require("Kavalash_Storage/Texts")
local TransferMessages = require("Kavalash_Storage/TransferMessages")
local Selection = require("Kavalash_Storage/Selection")
local PageRequests = require("Kavalash_Storage/PageRequests")
local Favorites = require("Kavalash_Storage/Favorites")
local GridView = require("Kavalash_Storage/GridView")
local UITheme = require("Kavalash_Base/UITheme")
local UIEffects = require("Kavalash_Base/UIEffects")
local Window = ISCollapsableWindow:derive("KavalashStorageWindow")
-- Personal views use the existing server-side FullType filter, not new storage categories.
local themes={}
for _,theme in ipairs(Catalog.themes) do
    themes[#themes+1]=theme
    if theme.id=="favorites" then
        themes[#themes+1]={id="unwanted",labelKey="ThemeUnwanted"}
        themes[#themes+1]={id="wanted",labelKey="ThemeWanted"}
    end
end
local function browseTheme(id)
    for _,theme in ipairs(themes) do if theme.id==id then return theme end end
    return Catalog.theme("all")
end
local function personalTypes(win)
    local result={}
    if win.theme=="wanted" then
        local provider=KavalashCraftWantedTypes
        if type(provider)=="function" then result=provider() end
    elseif win.theme=="unwanted" then
        local player=win.client.linked and getSpecificPlayer(win.client.linked.playerNum)
        if player then
            local items=getAllItems()
            for i=0,items:size()-1 do
                local item=items:get(i)
                if item:isUnwanted(player) then result[#result+1]=item:getFullName() end
            end
        end
    else return win.favorites:types() end
    table.sort(result)
    return result
end
local skin = {
    background=UITheme.colors.background,
    panel=UITheme.colors.panel,
    selected=UITheme.colors.hover,
    line=UITheme.colors.border,
    text=UITheme.colors.text,
    muted=UITheme.colors.muted,
    green=UITheme.colors.accent,
    -- High-contrast transfer progress only; weight colors remain unchanged.
    transferProgress={r=0.24,g=0.91,b=0.48,a=1},
    orange=UITheme.colors.warning,
    red=UITheme.colors.error,
}
local function rect(ui,x,y,w,h,color)
    ui:drawRect(x,y,w,h,color.a,color.r,color.g,color.b)
end
-- Generic 26x26 cabinet pictogram, drawn only on visible furniture rows.
-- No sprite lookup, extra asset, instance reconstruction or network metadata.
local function furnitureIcon(ui,x,y)
    rect(ui,x+2,y+1,22,3,skin.muted)     -- cabinet top
    rect(ui,x+3,y+4,20,18,skin.muted)    -- body / outer frame
    rect(ui,x+5,y+6,8,14,skin.panel)    -- left door
    rect(ui,x+14,y+6,7,14,skin.panel)   -- right door
    rect(ui,x+11,y+12,1,3,skin.text)    -- handles
    rect(ui,x+15,y+12,1,3,skin.text)
    rect(ui,x+4,y+22,3,3,skin.muted)    -- feet
    rect(ui,x+19,y+22,3,3,skin.muted)
end
-- Update a reusable tint instead of allocating a new color on each render.
-- The withdrawal weight label goes from green (empty) through orange
-- (half capacity) to red (full capacity).
local function withdrawalWeightTint(ratio,out)
    local t=math.max(0,math.min(1,ratio))
    local from,to
    if t<=0.5 then
        from,to=skin.green,skin.orange
        t=t*2
    else
        from,to=skin.orange,skin.red
        t=(t-0.5)*2
    end
    out.r=from.r+(to.r-from.r)*t
    out.g=from.g+(to.g-from.g)*t
    out.b=from.b+(to.b-from.b)*t
    return out
end

local function text(ui,value,x,y,color,font)
    ui:drawText(value,x,y,color.r,color.g,color.b,color.a,font or UIFont.Small)
end
local function right(ui,value,x,y,color,font)
    ui:drawTextRight(value,x,y,color.r,color.g,color.b,color.a,font or UIFont.Small)
end
local function now() return getTimestampMs() end

-- Align the displayed equivalent-object count with SQLite reserve accounting.
local function stockQuantityText(row)
    local amount=tonumber(row.count) or 0
    local shown=Catalog.number(amount)
    if row.mode=="CHARGES" then
        local max=math.max(1,tonumber(row.maxUses) or 1)
        return shown.." ("..Catalog.number(math.ceil(amount/max))..")"
    end
    return shown
end

-- PZ represents picked-up furniture by its world sprite in the fullType
-- (e.g. Base.carpentry_01_16), not by a normal Item script.
-- Build the vanilla inventory texture once per sprite on the client.
local function furnitureSprite(fullType)
    return tostring(fullType or ""):match("^[%w_]+%.([%a_][%w_]*_%d+_%d+)$")
end
function Window:resolveFurnitureTexture(fullType)
    local sprite=furnitureSprite(fullType)
    if not sprite or type(instanceItem)~="function" then return nil end
    local cached=self.furnitureTextureCache[sprite]
    if cached~=nil then return cached or nil end

    local texture=nil
    local ok,item=pcall(instanceItem,"Moveables.Moveable")
    if ok and item then
        local read,valid=pcall(function() return item:ReadFromWorldSprite(sprite) end)
        if read and valid then
            local loaded,result=pcall(function() return item:getTexture() end)
            if loaded then texture=result end
        end
    end

    -- Bounded per-window cache, including failed lookups.
    if #self.furnitureTextureOrder>=64 then
        local evicted=table.remove(self.furnitureTextureOrder,1)
        self.furnitureTextureCache[evicted]=nil
    end
    self.furnitureTextureOrder[#self.furnitureTextureOrder+1]=sprite
    self.furnitureTextureCache[sprite]=texture or false
    return texture
end

function Window:new(client)
    local screenW,screenH=getCore():getScreenWidth(),getCore():getScreenHeight()
    local saved=client.favorites and client.favorites:getWindowLayout() or nil
    -- Default: centered; only user-moved windows use persisted geometry.
    local w=math.min(screenW-20,saved and saved.width or 1040)
    local h=math.min(screenH-20,saved and saved.height or
        math.max(770,math.floor(screenH*0.82)))
    w=math.max(math.min(850,screenW-20),w)
    h=math.max(math.min(700,screenH-20),h)
    local x=saved and saved.x or math.floor((screenW-w)/2)
    local y=saved and saved.y or math.floor((screenH-h)/2)
    x=math.max(0,math.min(x,screenW-w))
    y=math.max(0,math.min(y,screenH-h))
    local o=ISCollapsableWindow.new(self,x,y,w,h)
    o.client=client
    o.title="Kavalash Stockage"
    o.resizable=true
    o.minimumWidth=math.min(850,screenW-20)
    o.minimumHeight=math.min(700,screenH-20)
    o.maximumWidth=math.max(w,screenW-20)
    o.maximumHeight=math.max(h,screenH-20)
    -- Initial visible geometry, used only once when the player closes.
    o.openX=x;o.openY=y;o.openWidth=w;o.openHeight=h
    o.layoutWidth=w;o.layoutHeight=h
    o.backgroundColor=skin.background
    o.borderColor=skin.line
    o.rows={};o.scrollBuffer={};o.bufferOffset=0;o.rowControls={};o.navButtons={};o.subButtons={}
    o.furnitureTextureCache={};o.furnitureTextureOrder={}
    o.selection=Selection.new()
    o.favorites=client.favorites or Favorites.new()
    o.requests=PageRequests.new()
    -- Navigation lives only in the current multiplayer client session.
    -- Restore the last visited category, but start on its first page.
    local browse=client.lastBrowse
    local samePlayer=browse and client.linked
        and browse.playerNum==client.linked.playerNum
    o.theme=samePlayer and browseTheme(browse.theme).id or "all"
    o.subcategory=""
    if samePlayer then
        for _,child in ipairs(Catalog.theme(o.theme).children or {}) do
            if child[1]==browse.subcategory then
                o.subcategory=child[1]
                break
            end
        end
    end
    o.offset=0;o.reviewOffset=0;o.displayOffset=0
    o.sortMode="name";o.sortDescending=false;o.reviewMode=false
    o.gridRequested=client.storageIconView==true
    o.detailCache={}
    o.detailOrder={} -- Bounded per-window cache, not a history of the entire stock.
    o.totalRows=0;o.storageCount=0;o.storageCapacity=0
    o.capacityAvailable=0;o.canWithdraw=false;o.pageStale=true
    o.statusMessage=Texts.get("Loading")
    o.lastWeightSample=0
    o.withdrawalWeightTint={r=skin.green.r,g=skin.green.g,b=skin.green.b,a=1}
    -- B42 can fire the text callback before the entry exposes its new value.
    o.pendingQuantityEdits={}
    o.hasPendingQuantityEdits=false
    return o
end

function Window:button(x,y,w,h,label,action)
    local b=ISButton:new(x,y,w,h,label,self,Window.action)
    b:initialise();self:addChild(b)
    b.internal=action
    b.backgroundColor=skin.panel;b.backgroundColorMouseOver=skin.selected
    b.borderColor=skin.line;b.textColor=skin.text
    return b
end
function Window:entry(x,y,w,h,value,callback)
    local e=ISTextEntryBox:new(value,x,y,w,h)
    e:initialise();self:addChild(e)
    e.backgroundColor=skin.panel;e.borderColor=skin.line
    e:setTextRGBA(skin.text.r,skin.text.g,skin.text.b,1)
    e.target=self;e.onTextChangeFunction=callback
    return e
end

function Window:measureLayout()
    self.smallHeight=getTextManager():MeasureStringY(UIFont.Small,"Ag")
    self.mediumHeight=getTextManager():MeasureStringY(UIFont.Medium,"Ag")
    self.largeHeight=getTextManager():MeasureStringY(UIFont.Large,"Ag")
    self.controlHeight=math.max(30,self.smallHeight+12)
    self.sideWidth=180
    for _,theme in ipairs(themes) do
        self.sideWidth=math.max(self.sideWidth,getTextManager():MeasureStringX(UIFont.Small,Catalog.themeLabel(theme))+32)
    end
    self.mainX=self.sideWidth+24
    self.mainWidth=self.width-self.mainX-18
    self.headerY=self:titleBarHeight()+8
    self.searchY=self.headerY+self.mediumHeight+self.smallHeight+10
    self.crumbY=self.searchY+self.controlHeight+6
    self.subY=self.crumbY+self.smallHeight+4
    -- Only reserve space for subcategories of the current view.
    local subLines=0
    for _,theme in ipairs({browseTheme(self.theme)}) do
        if not self.reviewMode and #(theme.children or {})>0 then
        local used,lines=getTextManager():MeasureStringX(UIFont.Small,Texts.get("SubAll"))+28,1
        for _,child in ipairs(theme.children or {}) do
            local width=getTextManager():MeasureStringX(UIFont.Small,Catalog.label(child[2]))+22
            if used+width>self.mainWidth then used=0;lines=lines+1 end
            used=used+width+6
        end
        subLines=math.max(subLines,lines)
        end
    end
    self.tableY=self.subY+subLines*(self.controlHeight+2)+3
    self.rowY=self.tableY+self.smallHeight+5
    self.rowHeight=math.max(self.smallHeight*2+8,self.mediumHeight+12,self.controlHeight+6)
    -- Two status lines must fit entirely ABOVE the fixed bottom action row.
    -- Summary, weight label, bar, destination/status, then action buttons.
    -- Keep a visible transfer-progress track between status and action buttons.
    self.footerHeight=self.smallHeight*3+self.largeHeight+self.controlHeight+76
    self.footerY=self.height-self.footerHeight
    self.navStep=math.min(self.controlHeight+3,math.max(18,math.floor((self.footerY-self.searchY-self.controlHeight-18)/#themes)))
    self.pageSize=math.max(1,math.min(C.PAGE_SIZE,math.floor((self.footerY-self.rowY-10)/self.rowHeight)))
    self.pageY=self.rowY+self.pageSize*self.rowHeight+7
    -- Withdrawal quantity + Max + favorite star occupy one right-aligned group.
    -- Keep the stock count and clickable item name free from overlap.
    self.quantityX=self.width-214
    self.favoriteX=self.width-46
    self.stockRight=self.quantityX-20
    self.labelX=self.mainX+73
    self.nameWidth=math.max(70,self.stockRight-self.labelX-94)
    GridView.measure(self,C.GRID_MAX_PAGE_SIZE)
end

function Window:ensureRowControls()
    for i=#self.rowControls+1,math.max(C.PAGE_SIZE,self.pageSize) do
        local y=self.rowY+(i-1)*self.rowHeight
        local tick=self:button(self.mainX+4,y+7,27,self.controlHeight,"","TOGGLE")
        tick.rowIndex=i
        local hit=self:button(self.mainX+35,y,self.labelX+self.nameWidth-self.mainX-35,self.rowHeight,"","TOGGLE")
        hit.rowIndex=i
        hit.backgroundColor={r=0,g=0,b=0,a=0}
        hit.backgroundColorMouseOver=hit.backgroundColor
        hit.borderColor=hit.backgroundColor
        local star=self:button(self.favoriteX,y+7,28,self.controlHeight,"*","FAVORITE")
        star.rowIndex=i
        local qty=self:entry(self.quantityX,y+7,72,self.controlHeight,"0",Window.quantityChanged)
        qty.rowIndex=i;qty:setOnlyNumbers(true);qty:setMaxTextLength(9)
        local max=self:button(self.quantityX+80,y+7,80,self.controlHeight,"Max","MAX")
        max.rowIndex=i
        max:setTooltip(Texts.get("MaxTooltip"))
        for _,widget in ipairs({tick,hit,star,qty,max}) do
            widget.onMouseWheel=function(_,del) return self:onMouseWheel(del) end
        end
        self.rowControls[i]={tick=tick,hit=hit,star=star,quantity=qty,max=max,y=y}
    end
end

function Window:createChildren()
    ISCollapsableWindow.createChildren(self)
    self:measureLayout()
    for i,theme in ipairs(themes) do
        local b=self:button(10,self.searchY+(i-1)*self.navStep,self.sideWidth-6,self.navStep-2,Catalog.themeLabel(theme),"THEME")
        b.theme=theme.id
        b.render=function(btn)
            text(btn,btn.title,12,(btn.height-self.smallHeight)/2,btn.textColor)
        end
        self.navButtons[#self.navButtons+1]=b
    end
    self.depositOptions=self:button(self.width-48,self.headerY-2,30,30,"","DEPOSIT_OPTIONS")
    self.depositOptions:setImage(getTexture("media/ui/inventoryPanes/Button_Settings.png"))
    self.depositOptions:setTooltip(Texts.get("DepositOptions"))
    self.disconnect=self:button(10,self.footerY-self.controlHeight-14,self.sideWidth-6,self.controlHeight,Texts.get("Disconnect"),"DISCONNECT")
    self.search=self:entry(self.mainX,self.searchY,self.mainWidth-324,self.controlHeight,"",Window.searchChanged)
    self.search:setMaxTextLength(80)
    self.search:setPlaceholderText(Texts.get("SearchHint"))
    self.search.onCommandEntered=function() self:queuePage(0) end
    self.clearSearch=self:button(self.width-332,self.searchY,42,self.controlHeight,"X","CLEAR_SEARCH")
    self.clearSearch:setTooltip(Texts.get("ClearSearch"))
    self.sortButton=self:button(self.width-274,self.searchY,170,self.controlHeight,Texts.get("SortName"),"SORT")
    self.refreshButton=self:button(self.width-54,self.searchY,36,self.controlHeight,"R","REFRESH")
    self.refreshButton:setTooltip(Texts.get("RefreshTooltip"))
    self.viewButton=self:button(self.width-96,self.searchY,36,self.controlHeight,"","VIEW")
    GridView.styleToggle(self,Texts,skin)
    self.clearFilter=self:button(self.width-160,self.crumbY-4,142,self.controlHeight-4,Texts.get("ClearFilter"),"CLEAR_FILTER")
    -- Include the "Tous" button and every subcategory of the widest theme.
    -- A fixed set of nine controls would hide the later vehicle filters.
    local maxSubcategoryButtons=0
    for _,theme in ipairs(themes) do
        maxSubcategoryButtons=math.max(maxSubcategoryButtons,#(theme.children or {})+1)
    end
    for i=1,maxSubcategoryButtons do
        local b=self:button(self.mainX,self.subY,70,self.controlHeight-2,"","SUBCATEGORY")
        b:setVisible(false);self.subButtons[i]=b
    end
    self:ensureRowControls()
    local actionsY=self.height-self.controlHeight-12
    self.reviewButton=self:button(18,actionsY,210,self.controlHeight,Texts.get("Review"),"REVIEW")
    self.clearButton=self:button(238,actionsY,82,self.controlHeight,Texts.get("Clear"),"CLEAR")
    self.withdrawButton=self:button(self.width-266,actionsY,248,self.controlHeight,Texts.get("Withdraw"),"WITHDRAW")
    self.withdrawButton.backgroundColor={r=0.20,g=0.44,b=0.28,a=1}
    self.withdrawButton.backgroundColorMouseOver={r=0.25,g=0.53,b=0.34,a=1}
    self.withdrawButton.borderColor=skin.green
    self.cancelButton=self:button(self.width-266,actionsY,248,self.controlHeight,Texts.get("CancelTransfer"),"CANCEL")
    self.cancelButton:setVisible(false)
    GridView.position(self)
    self:refreshFilters()
    self:refreshRows()
    self:queuePage(0)
end

-- Trim complete UTF-8 codepoints, not individual bytes; custom names remain
-- Resize is local to this window: no new event listeners or server polling.
-- Row widgets grow with the largest viewport; only visible page rows are
-- shown. A geometry change updates positions, then requests a bounded page.
local function put(widget,x,y,w,h)
    widget:setX(x);widget:setY(y)
    if w then widget:setWidth(w) end
    if h then widget:setHeight(h) end
end

function Window:reflow(immediate)
    self:commitQuantityEdits()
    local oldPageSize,oldCols=self.pageSize,self.gridMode and self.gridCols or 1
    self:measureLayout()
    self:ensureRowControls()
    for i,button in ipairs(self.navButtons) do
        put(button,10,self.searchY+(i-1)*self.navStep,
            self.sideWidth-6,self.navStep-2)
    end
    put(self.depositOptions,self.width-48,self.headerY-2,30,30)
    put(self.disconnect,10,self.footerY-self.controlHeight-14,
        self.sideWidth-6,self.controlHeight)
    put(self.search,self.mainX,self.searchY,self.mainWidth-324,self.controlHeight)
    put(self.clearSearch,self.width-332,self.searchY,42,self.controlHeight)
    put(self.sortButton,self.width-274,self.searchY,170,self.controlHeight)
    put(self.viewButton,self.width-96,self.searchY,36,self.controlHeight)
    GridView.styleToggle(self,Texts,skin)
    put(self.refreshButton,self.width-54,self.searchY,36,self.controlHeight)
    put(self.clearFilter,self.width-160,self.crumbY-4,142,self.controlHeight-4)
    for _,btn in ipairs(self.subButtons) do
        put(btn,self.mainX,self.subY,70,self.controlHeight-2)
    end
    for i,ctrl in ipairs(self.rowControls) do
        local y=self.rowY+(i-1)*self.rowHeight
        ctrl.y=y
        put(ctrl.tick,self.mainX+4,y+5,27,self.controlHeight)
        put(ctrl.hit,self.mainX+35,y,self.labelX+self.nameWidth-self.mainX-35,self.rowHeight)
        put(ctrl.star,self.favoriteX,y+5,28,self.controlHeight)
        put(ctrl.quantity,self.quantityX,y+5,72,self.controlHeight)
        put(ctrl.max,self.quantityX+80,y+5,80,self.controlHeight)
    end
    GridView.position(self)
    local actionsY=self.height-self.controlHeight-12
    put(self.reviewButton,18,actionsY,210,self.controlHeight)
    put(self.clearButton,238,actionsY,82,self.controlHeight)
    put(self.withdrawButton,self.width-266,actionsY,248,self.controlHeight)
    put(self.cancelButton,self.width-266,actionsY,248,self.controlHeight)
    self:refreshFilters()
    self:refreshRows()
    if oldPageSize~=self.pageSize or oldCols~=(self.gridMode and self.gridCols or 1) then
        self.offset=self:clampOffset(self.offset,self.totalRows)
        if not self.reviewMode and not self:showBufferedRows() then
            if immediate and self.gridMode then self.rows={} end
            self:queuePage(immediate and 0 or C.SEARCH_DELAY_MS)
            if immediate and self.gridMode then self:refreshRows() end
        end
    end
end

function Window:rememberGeometry()
    if not self.favorites or not self.favorites.setWindowLayout then return end
    local ok=self.favorites:setWindowLayout(self.x,self.y,self.width,self.height)
    if not ok then self.statusMessage=Texts.get("FavoritesSaveError") end
end

-- available in the native button tooltip when the row needs an ellipsis.
function Window:fit(value,width,font)
    local result=tostring(value or "")
    local tm=getTextManager()
    if tm:MeasureStringX(font or UIFont.Small,result)<=width then return result end
    while #result>0 and tm:MeasureStringX(font or UIFont.Small,result.."...")>width do
        local i=#result
        while i>1 and result:byte(i)>=128 and result:byte(i)<192 do i=i-1 end
        result=result:sub(1,i-1)
    end
    return result.."..."
end

function Window:statusLines(message,width)
    if self.statusWrapMessage==message and self.statusWrapWidth==width then
        return self.statusWrapFirst,self.statusWrapSecond
    end
    local first,second=message,nil
    local tm=getTextManager()
    if tm:MeasureStringX(UIFont.Small,message)>width then
        local last=0
        for pos in message:gmatch("() ") do
            if tm:MeasureStringX(UIFont.Small,message:sub(1,pos-1))>width then break end
            last=pos
        end
        if last>0 then
            first=message:sub(1,last-1)
            second=self:fit(message:sub(last+1),width)
        else
            first=self:fit(message,width)
        end
    end
    self.statusWrapMessage=message
    self.statusWrapWidth=width
    self.statusWrapFirst=first
    self.statusWrapSecond=second
    return first,second
end

function Window:refreshFilters()
    for _,b in ipairs(self.navButtons) do
        local active=b.theme==self.theme and not self.reviewMode
        b.backgroundColor=active and skin.selected or skin.background
        b.textColor=active and skin.green or skin.text
    end
    -- Both JSON and SQLite filter before pagination.
    local children=Catalog.theme(self.theme).children or {}
    local entries={}
    if #children>0 and not self.reviewMode then
        entries[1]={"","SubAll"}
        for _,child in ipairs(children) do entries[#entries+1]=child end
    end
    local x,y=self.mainX,self.subY
    for i,b in ipairs(self.subButtons) do
        local entry=entries[i]
        b:setVisible(entry~=nil)
        if entry then
            local w=getTextManager():MeasureStringX(UIFont.Small,Catalog.label(entry[2]))+22
            if x+w>self.width-18 then x=self.mainX;y=y+self.controlHeight+4 end
            b:setX(x);b:setY(y);b:setWidth(w);b:setTitle(Catalog.label(entry[2]));b.subcategory=entry[1]
            b.backgroundColor=entry[1]==self.subcategory and skin.selected or skin.panel
            b.textColor=entry[1]==self.subcategory and skin.green or skin.text
            x=x+w+6
        end
    end
    self.clearFilter:setVisible(self.theme~="all" and not self.reviewMode)
end

-- Offsets are zero-based; icons always start on a complete grid row.
function Window:clampOffset(offset,count)
    local stride=self.gridMode and self.gridCols or 1
    local last=math.min(math.floor(2499999/stride)*stride,
        math.max(0,math.ceil((count-self.pageSize)/stride)*stride))
    return math.max(0,math.min(last,math.floor(offset/stride)*stride))
end

function Window:onMouseWheel(del)
    local x,y=self:getMouseX(),self:getMouseY()
    if x<self.mainX or x>=self.mainX+self.mainWidth or y<self.rowY or y>=self.pageY then
        return ISCollapsableWindow.onMouseWheel and ISCollapsableWindow.onMouseWheel(self,del) or false
    end
    if self.client.waiting or del==0 then return true end
    -- Commit edits before recycling any row control.
    self:commitQuantityEdits()
    local step=self.gridMode and self.gridCols or 1
    local change=(del>0 and 1 or -1)*step
    if self.reviewMode then
        local offset=self:clampOffset(self.reviewOffset+change,#self.selection.order)
        if offset~=self.reviewOffset then
            self.reviewOffset=offset
            self:refreshRows()
        end
    elseif self.totalRows>0 then
        local offset=self:clampOffset(self.offset+change,self.totalRows)
        if offset~=self.offset then
            self.offset=offset
            if not self:showBufferedRows() then self:queuePage(100) end
        end
    end
    return true
end

-- The viewport is independent of the bounded server fetch. Reuse overlapping
-- rows locally, rather than replacing an entire page at each wheel notch.
function Window:showBufferedRows()
    if self.pageStale or self.requests:pending() then return false end
    local start=self.offset-self.bufferOffset+1
    local needed=math.max(0,math.min(self.pageSize,self.totalRows-self.offset))
    if start<1 or start+needed-1>#self.scrollBuffer then return false end
    local rows={}
    for i=start,start+needed-1 do rows[#rows+1]=self.scrollBuffer[i] end
    self.rows=rows
    self.displayOffset=self.offset
    self:refreshRows()
    return true
end

function Window:visibleRows()
    if not self.reviewMode then return self.rows end
    local result={}
    self.reviewOffset=self:clampOffset(self.reviewOffset,#self.selection.order)
    for i=self.reviewOffset+1,math.min(self.reviewOffset+self.pageSize,#self.selection.order) do
        result[#result+1]=self.selection:get(self.selection.order[i]).row
    end
    return result
end
function Window:refreshRows()
    self.applyingRows=true
    local rows=self:visibleRows()
    for i,ctrl in ipairs(self.rowControls) do
        local row=i<=self.pageSize and rows[i] or nil;ctrl.row=row
        for _,widget in ipairs({ctrl.tick,ctrl.hit,ctrl.star,ctrl.quantity,ctrl.max}) do widget:setVisible(row~=nil) end
        if row then
            local e=self.selection:get(row.key)
            ctrl.quantity:setText(e and e.text or "0")
            ctrl.tick:setTitle(e and "X" or "")
            ctrl.star:setTitle("*")
            local isFavorite=self.favorites:has(row.fullType)
            ctrl.star.backgroundColor=isFavorite and skin.selected or skin.panel
            ctrl.star.borderColor=isFavorite and skin.green or skin.line
            ctrl.star.textColor=isFavorite and skin.green or skin.muted
            ctrl.star:setTooltip(isFavorite and Texts.get("FavoriteRemove") or Texts.get("FavoriteAdd"))
            local script=getScriptManager():FindItem(row.fullType)
            local fullType=tostring(row.fullType or "")
            local rawType=fullType:match("%.([^%.]+)$") or fullType
            local name=tostring(row.label or "")
            -- SQLite labels were stored in the server's original language.
            -- Always prefer the client's native translated ItemName when one
            -- exists; keep saved labels as fallback for custom/unknown items.
            local translated=getItemNameFromFullType and getItemNameFromFullType(fullType)
            if translated and translated~="" and translated~=fullType
                and translated~=rawType then
                name=tostring(translated)
            elseif name=="" or name==fullType or name==rawType then
                local display=script and script.getDisplayName and script:getDisplayName()
                if display and display~="" and display~=fullType
                    and display~=rawType then name=tostring(display) end
            end
            ctrl.displayName=name~="" and name or fullType
            ctrl.nameText=self:fit(ctrl.displayName,self.nameWidth)
            local themeName=Catalog.themeLabel(Catalog.theme(row.theme))
            local subName=Catalog.subLabel(row.subcategory)
            local categoryName=themeName..(subName~="" and (Texts.get("DetailSeparator")..subName) or "")
            local info=self.detailCache[row.key]
            local line=categoryName
            if info and info.condition and info.conditionMax and info.conditionMax>1 then
                line=line.." | "..Texts.get("ConditionShort").." "
                    ..math.floor(info.condition*100/info.conditionMax+0.5).."%"
            end
            if row.mode=="CHARGES" then
                line=line.." | "..tostring(row.maxUses or "?").." "..Texts.get("ChargeMaximum")
            end
            ctrl.detailText=self:fit(line,self.nameWidth)
            ctrl.fullDetailText=line
            ctrl.stockText=stockQuantityText(row)
            local icon=nil
            if row.theme=="furniture" then
                -- Match PZ's real inventory icon for this furniture sprite.
                icon=self:resolveFurnitureTexture(row.fullType)
            else
                icon=script and script.getNormalTexture
                    and script:getNormalTexture() or nil
                if not icon and script and script.getIcon then
                    local name=script:getIcon()
                    if name and name~="" then
                        icon=getTexture("Item_"..tostring(name))
                    end
                end
            end
            -- Keep the shared pictogram only for unrecognized/unsupported
            -- furniture (including modded items without a world sprite).
            ctrl.furnitureIcon=row.theme=="furniture" and not icon
            ctrl.texture=icon
            local tooltip=ctrl.displayName.."\n"..Texts.get("Category").." : "..categoryName
                .."\n"..Texts.get("Stock").." : "..Catalog.number(row.count)
                ..(row.mode=="CHARGES" and Texts.get("PhysicalCharges") or Texts.get("PhysicalObjects"))
                .."\n"..Texts.get("UnitWeight")
                ..(row.weightKnown==false and Texts.get("Unavailable") or Catalog.kg(row.weight).." kg")
            if row.mode=="CHARGES" then
                tooltip=tooltip.."\n"..tostring(row.maxUses or "?").." "..Texts.get("ChargeMaximum")
            end
            if info then
                local function metric(label,value,suffix)
                    if value~=nil then
                        tooltip=tooltip.."\n"..Texts.get(label).." : "
                            ..tostring(value)..(suffix or "")
                    end
                end
                if info.condition and info.conditionMax and info.conditionMax>1 then
                    metric("ConditionShort",info.condition.." / "..info.conditionMax,
                        " ("..math.floor(info.condition*100/info.conditionMax+0.5).."%)")
                end
                if info.sharpness and info.maxSharpness and info.maxSharpness>0 then
                    metric("Sharpening",math.floor(info.sharpness*100/info.maxSharpness+0.5),"%")
                end
                metric("Insulation",info.insulation)
                metric("WindResistance",info.windResistance)
                metric("WaterResistance",info.waterResistance)
                metric("BiteDefense",info.biteDefense)
                metric("ScratchDefense",info.scratchDefense)
                metric("BulletDefense",info.bulletDefense)
                metric("ClothingHoles",info.holes)
                metric("ClothingPatches",info.patches)
                if info.gunAmmo~=nil then
                    metric("GunAmmo",info.gunAmmo)
                    if info.gunMagazine~=nil then
                        metric("GunMagazine",Texts.get(info.gunMagazine and "Yes" or "No"))
                    end
                    if info.gunChamber~=nil then
                        metric("GunChamber",Texts.get(info.gunChamber and "Yes" or "No"))
                    end
                end
            end
            if self.gridMode then GridView.prepareRow(self,ctrl,Texts,Catalog) end
            ctrl.hit:setTooltip(tooltip)
            ctrl.tick:setTooltip(Texts.get("SelectItem"))
        end
    end
    GridView.resolveFocus(self)
    self.applyingRows=false
    self:updateSelection()
end
function Window:clearSelection()
    self.selection:clear();self.reviewOffset=0;self:refreshRows()
end
function Window:updateSelection()
    self.totals=self.selection:totals()
    local requests,reason=self.selection:requests(self.capacityAvailable)
    -- COMPLETE and SIMPLE/CHARGES have independent physical ceilings.
    -- SQL reference counts are limited separately on the server.
    self.withdrawRequests=requests;self.selectionError=reason
    local visible={}
    for _,ctrl in ipairs(self.rowControls) do if ctrl.row then visible[ctrl.row.key]=true end end
    self.hiddenSelections=0
    for _,key in ipairs(self.selection.order) do if not visible[key] then self.hiddenSelections=self.hiddenSelections+1 end end
    self:refreshEnabled()
end
function Window:refreshEnabled()
    local busy=self.client.waiting~=nil
    local loading=self.pageStale or self.requests:pending()
    for _,b in ipairs(self.navButtons) do b:setEnable(not busy) end
    for _,b in ipairs(self.subButtons) do b:setEnable(not busy) end
    for _,b in ipairs({self.sortButton,self.clearSearch,self.clearFilter,self.refreshButton,self.viewButton,self.depositOptions}) do b:setEnable(not busy) end
    self.viewButton:setEnable(not busy and self.gridAvailable)
    self.search:setEditable(not busy)
    self.clearButton:setEnable(not busy and #self.selection.order>0)
    self.reviewButton:setEnable(not busy and (#self.selection.order>0 or self.reviewMode))
    self.reviewButton:setTitle((self.reviewMode and Texts.get("Back") or Texts.get("Review")).." ("..#self.selection.order..")")
    self.withdrawButton:setVisible(not busy)
    self.withdrawButton:setEnable(not busy and not loading
        and self.canWithdraw and self.withdrawRequests~=nil)
    self.cancelButton:setVisible(busy)
    self.cancelButton:setEnable(busy and not self.client.waiting.finishSent)
    for _,ctrl in ipairs(self.rowControls) do
        local enabled=not busy
            and (self.reviewMode or not loading) and self.canWithdraw
        ctrl.tick:setEnable(enabled)
        -- The native disabled ISButton paints an opaque black rectangle over
        -- the row's item name/details, even with a transparent background.
        -- Remove this hit area entirely for view-only users; text is drawn
        -- behind it and must stay readable without Withdraw permission.
        ctrl.hit:setVisible(ctrl.row~=nil and enabled)
        ctrl.hit:setEnable(enabled)
        ctrl.star:setEnable(not busy and (self.reviewMode or not loading) and ctrl.row~=nil and (tonumber(ctrl.row.count) or 0)>0)
        ctrl.max:setEnable(enabled)
        ctrl.quantity:setEditable(enabled)
    end
    GridView.refreshControls(self,not busy and (self.reviewMode or not loading) and self.canWithdraw,busy)
end

function Window:queuePage(delay)
    self.requests:queue(now(),delay or 0)
    if self.theme=="wanted" or self.theme=="unwanted" then
        if not self.personalTypes then self.personalTypes=personalTypes(self) end
    else self.personalTypes=nil end
    self.scrollBuffer={}
    self.pageStale=true
    self:refreshEnabled()
end
function Window:page() self:queuePage(0) end
function Window:resetBrowse(delay)
    self:commitQuantityEdits()
    self.personalTypes=nil
    self.reviewMode=false;self.offset=0;self.displayOffset=0;self.totalRows=0;self.rows={}
    self:queuePage(delay)
    self:reflow()
end
function Window:searchChanged()
    if self.applyingRows then return end
    self:resetBrowse(C.SEARCH_DELAY_MS)
end
function Window:quantityChanged(entry)
    if self.applyingRows or self.client.waiting then return end
    local ctrl=self.rowControls[entry.rowIndex]
    if not ctrl or not ctrl.row then return end
    -- B42 may fire onTextChange before getText() exposes the new value.
    self.pendingQuantityEdits[entry.rowIndex]=true
    self.hasPendingQuantityEdits=true
end
function Window:commitQuantityEdits()
    if not self.hasPendingQuantityEdits then return end
    local pending=self.pendingQuantityEdits
    self.pendingQuantityEdits={}
    self.hasPendingQuantityEdits=false
    local changed,failed=false,false
    for i=1,#self.rowControls do
        if pending[i] then
            local ctrl=self.rowControls[i]
            if ctrl.row then
                if self.selection:set(ctrl.row,ctrl.quantity:getText()) then
                    ctrl.tick:setTitle(self.selection:get(ctrl.row.key) and "X" or "")
                    changed=true
                else failed=true end
            end
        end
    end
    if failed then
        self.statusMessage=Texts.get("ReferenceLimit")
        self:refreshRows()
    elseif changed then self:updateSelection() end
end
function Window:setPage(data)
    if not self.requests:receive(data.requestId) then return end
    self:commitQuantityEdits()
    self.totalRows=tonumber(data.totalRows) or 0
    local receivedOffset=tonumber(data.offset) or ((tonumber(data.page) or 1)-1)*C.PAGE_SIZE
    self.offset=self:clampOffset(self.offset,self.totalRows)
    self.scrollBuffer=data.rows or {}
    self.bufferOffset=receivedOffset
    self.detailRequestId=data.requestId
    self.storageCount=tonumber(data.count) or 0;self.storageCapacity=tonumber(data.capacity) or 0
    self.canWithdraw=data.canWithdraw==true
    self.capacityAvailable=math.max(0,(tonumber(data.containerCapacity) or 0)-(tonumber(data.containerWeight) or 0))
    self.selection:refresh(self.scrollBuffer)
    self.pageStale=false
    if not self:showBufferedRows() then
        self:queuePage(0)
        return
    end
    if self.statusMessage==Texts.get("Loading") or self.pageErrorMessage then self.statusMessage="" end
    self.pageErrorMessage=false
    self:refreshRows()
    -- Resolve COMPLETE state in bounded detail batches.
    local ids={}
    for _,row in ipairs(self.scrollBuffer) do
        if row.mode=="COMPLETE" and not self.detailCache[row.key] then
            ids[#ids+1]=row.key
        end
    end
    if self.client.requestDetails then
        for i=1,#ids,C.PAGE_SIZE do
            local batch={}
            for j=i,math.min(i+C.PAGE_SIZE-1,#ids) do batch[#batch+1]=ids[j] end
            self.client.requestDetails(batch,data.requestId)
        end
    end
end
function Window:setDetails(data)
    if self.closed or self.pageStale or data.requestId~=self.detailRequestId then return end
    for _,info in ipairs(data.items or {}) do
        if type(info)=="table" and type(info.key)=="string" then
            if not self.detailCache[info.key] then
                self.detailOrder[#self.detailOrder+1]=info.key
                if #self.detailOrder>128 then
                    local oldest=table.remove(self.detailOrder,1)
                    self.detailCache[oldest]=nil
                end
            end
            self.detailCache[info.key]=info
        end
    end
    self:refreshRows()
end
function Window:pageError(data)
    if not self.requests:receive(data.requestId) then return end
    self.statusMessage=TransferMessages.page(data.code)
    self.pageErrorMessage=true
    if data.code=="ACCESS_DENIED" or data.code=="STORAGE_NOT_ACTIVE" then
        self.canWithdraw=false
    end
    self:refreshEnabled()
end
function Window:transferResult(operation,count,skipped,skipCode)
    if operation=="withdraw" then self:clearSelection() end
    self.uiFeedbackAt=now();self.uiFeedbackColor=skin.green
    self.statusMessage=(operation=="deposit" and Texts.get("DepositDone") or Texts.get("WithdrawalDone"))..Catalog.number(count).." objets."
    if operation=="deposit" and (tonumber(skipped) or 0)>0 then
        self.statusMessage=Texts.get("DepositDone")..Catalog.number(count)
            .." | "..Texts.get("DepositSkipped")..Catalog.number(skipped)
            .." - "..TransferMessages.reason(skipCode)
    end
    self:queuePage(0)
end
function Window:transferError(code,itemType,operation)
    -- Preserve all server audit codes while never showing raw error identifiers
    -- or Java exception text to players.
    self.uiFeedbackAt=now();self.uiFeedbackColor=skin.red
    self.statusMessage=TransferMessages.transfer(code,itemType,operation)
    if operation=="deposit" and TransferMessages.isStorageFull(code) then
        local width,height=500,160
        local modal=ISModalDialog:new((getCore():getScreenWidth()-width)/2,
            (getCore():getScreenHeight()-height)/2,width,height,
            Texts.get("DepositFullNotice"),false,nil,nil)
        modal:initialise()
        modal:addToUIManager()
    end
    self:queuePage(0)
end
function Window:transferCancelled()
    self.statusMessage=Texts.get("TransferCancelled")
    self:refreshEnabled()
end

function Window:update()
    ISCollapsableWindow.update(self)
    if self.closed then return end
    -- Resize reflow is visual only. The favorites JSON is not written
    -- until close(), even when the window is dragged or resized.
    if self.layoutWidth~=self.width or self.layoutHeight~=self.height then
        self:reflow()
        self.layoutWidth=self.width
        self.layoutHeight=self.height
    end
    self:commitQuantityEdits()
    local stamp=now()
    if self.requests:expired(stamp,C.PAGE_TIMEOUT_MS) then
        self.statusMessage=Texts.get("PageTimeout")
        self.pageErrorMessage=true
        self:refreshEnabled()
    end
    if not self.client.waiting and self.requests:ready(stamp) then
        local id=self.client.nextPageRequestId()
        local stride=self.gridMode and self.gridCols or 1
        local fetchSize=self.gridMode and math.min(C.GRID_MAX_PAGE_SIZE,math.max(C.PAGE_SIZE,self.pageSize+2*stride)) or C.PAGE_SIZE
        local spare=math.max(0,fetchSize-self.pageSize)
        local behind=math.floor(spare/(2*stride))*stride
        local fetchOffset=math.max(0,self.offset-behind)
        self.requests:sent(id,stamp)
        self.client.requestPage({requestId=id,search=self.search:getText(),theme=(self.theme=="wanted" or self.theme=="unwanted") and "favorites" or self.theme,
            subcategory=self.subcategory,offset=fetchOffset,pageSize=fetchSize,
            sort=self.sortMode,descending=self.sortDescending,
            v2Catalog=true,
            favoriteTypes=self.personalTypes or (self.theme=="favorites" and self.favorites:types() or nil)})
    end
    if stamp-self.lastWeightSample>=250 then
        self.lastWeightSample=stamp
        local container=self.client.linked and self.client.linked.container
        if container then
            local player=getSpecificPlayer(self.client.linked.playerNum)
            local available=player and math.max(0,container:getEffectiveCapacity(player)-container:getContentsWeight())
                or self.capacityAvailable
            if math.abs(available-self.capacityAvailable)>0.000001 then
                self.capacityAvailable=available;self:updateSelection()
            end
        end
    end
    local waiting=self.client.waiting
    local state=waiting and (waiting.finishSent and "finish" or "wait") or "idle"
    if state~=self.lastTransferState then self.lastTransferState=state;self:refreshEnabled() end
end

function Window:action(btn)
    self:commitQuantityEdits()
    local kind=btn.internal
    if kind=="DISCONNECT" then self:close();return end
    if kind=="CANCEL" then self.client.cancelTransfer();return end
    if self.client.waiting then return end
    if kind=="DEPOSIT_OPTIONS" then
        local playerNum=self.client.linked and self.client.linked.playerNum or 0
        local menu=ISContextMenu.get(playerNum,self:getAbsoluteX()+btn:getX(),self:getAbsoluteY()+btn:getY()+btn:getHeight())
        for _,entry in ipairs({{"autoPack","AutoPack"},{"allowSellable","DepositAllowSellable"},{"allowUnwanted","DepositAllowUnwanted"}}) do
            local key,label=entry[1],Texts.get(entry[2])
            local option=menu:addOption(label,nil,function()
                if self.closed or self.client.waiting then return end
                if not self.favorites:setDepositOption(key,not self.favorites:getDepositOption(key)) then
                    self.statusMessage=Texts.get("DepositOptionsSaveError")
                end
            end)
            menu:setOptionChecked(option,self.favorites:getDepositOption(key))
        end
    elseif kind=="VIEW" then
        if not self.gridAvailable then return end
        self.gridRequested=not self.gridRequested
        self.client.storageIconView=self.gridRequested
        self.uiViewAt=now()
        self:reflow(true)
    elseif kind=="GRID_QUANTITY" then
        if not self.gridMode or not self.canWithdraw or (not self.reviewMode and (self.pageStale or self.requests:pending())) then return end
        for _,ctrl in ipairs(self.rowControls) do
            local row=ctrl.row
            if row and row.key==self.gridFocusKey then
                local entry=self.selection:get(row.key)
                local current=entry and tonumber(entry.quantity) or 0
                if current~=current or current==math.huge or current==-math.huge then current=0 end
                local maximum=self.selection:maximum(row,self.capacityAvailable)
                local action=btn.quantityAction
                local n
                if action=="-" then n=math.max(0,math.floor(current)-1)
                elseif action=="+" then n=math.min(maximum,math.max(0,math.floor(current))+1)
                else n=math.min(maximum,tonumber(action) or 0) end
                if not self.selection:set(row,tostring(n)) then self.statusMessage=Texts.get("ReferenceLimit") end
                self:refreshRows()
                break
            end
        end
    elseif kind=="GRID_FOCUS" then
        local ctrl=self.rowControls[btn.rowIndex]
        if ctrl and ctrl.row then
            self.gridFocusKey=ctrl.row.key
            self.gridFocusAt=now()
            self:refreshEnabled()
        end
    elseif kind=="THEME" or kind=="CLEAR_FILTER" or kind=="SUBCATEGORY" then
        if kind~="SUBCATEGORY" then self.theme=kind=="THEME" and btn.theme or "all";self.subcategory=""
        else self.subcategory=btn.subcategory end
        self:resetBrowse(0)
    elseif kind=="CLEAR_SEARCH" then
        self.applyingRows=true;self.search:setText("");self.applyingRows=false
        self:searchChanged();self:queuePage(0);self.search:focus()
    elseif kind=="REFRESH" then self.personalTypes=nil;self:queuePage(0)
    elseif kind=="SORT" then
        local playerNum=self.client.linked and self.client.linked.playerNum or 0
        local menu=ISContextMenu.get(playerNum,self:getAbsoluteX()+btn:getX(),self:getAbsoluteY()+btn:getY()+btn:getHeight())
        for _,entry in ipairs({{"name",Texts.get("SortNameItem")},{"quantity",Texts.get("SortQuantity")},{"weight",Texts.get("SortWeight")},{"category",Texts.get("SortCategory")}}) do
            local mode,label=entry[1],entry[2]
            menu:addOption(label,nil,function()
                if self.closed then return end
                self.sortDescending=self.sortMode==mode and not self.sortDescending or false
                self.sortMode=mode;self.sortButton:setTitle(Texts.get("SortPrefix")..label..(self.sortDescending and " v" or " ^"))
                self:resetBrowse(0)
            end)
        end
    elseif kind=="REVIEW" then
        self.reviewMode=not self.reviewMode;self.reviewOffset=0;self:reflow()
    elseif kind=="CLEAR" then self:clearSelection()
    elseif kind=="FAVORITE" then
        local ctrl=self.rowControls[btn.rowIndex]
        local row=ctrl and ctrl.row
        if not row or (tonumber(row.count) or 0)<1 then return end
        local changed,saveError=self.favorites:toggle(row.fullType)
        if not changed then self.statusMessage=Texts.get("FavoritesLimit");return end
        if saveError then self.statusMessage=Texts.get("FavoritesSaveError") end
        self:refreshRows()
        if self.theme=="favorites" and not self.reviewMode then
            self:resetBrowse(0)
        end
    elseif kind=="TOGGLE" or kind=="MAX" then
        if not self.canWithdraw then return end
        local ctrl=self.rowControls[btn.rowIndex]
        if not ctrl or not ctrl.row then return end
        local row=ctrl.row
        local selected=self.selection:get(row.key)
        local n
        if kind=="MAX" then
            local maximum=self.selection:maximum(row,self.capacityAvailable)
            n=selected and selected.quantity==maximum and 0 or maximum
        else
            n=selected and 0 or 1
        end
        if not self.selection:set(row,tostring(n)) then self.statusMessage=Texts.get("ReferenceLimit") end
        self:refreshRows()
    elseif kind=="WITHDRAW" then
        self:updateSelection()
        if not self.withdrawRequests or not self.canWithdraw or self.pageStale then return end
        local rows,completeIds,groups={},{},{}
        for _,request in ipairs(self.withdrawRequests) do
            local ref=self.selection:get(request.key)
            local row=ref and ref.row
            if not row or not row.mode or not row.fullType then return end
            if row.mode=="COMPLETE" then
                local id=request.key:match("^complete:([1-9]%d*)$")
                if id then
                    -- Old/uncertain snapshots remain exact one-item references.
                    if request.quantity~=1 then return end
                    completeIds[#completeIds+1]=id
                elseif #request.key==70 and request.key:match("^group:%x+$") then
                    -- Group quantity is resolved to exact IDs server-side.
                    groups[#groups+1]={key=request.key,quantity=request.quantity}
                else return end
            elseif row.mode=="SIMPLE" or row.mode=="CHARGES" then
                rows[#rows+1]={mode=row.mode,fullType=row.fullType,
                    units=request.quantity}
            else
                return
            end
        end
        self.client.beginTransfer("withdraw",{
            v2Rows=rows,v2CompleteIds=completeIds,v2Groups=groups})
        self:refreshEnabled()
    end
end

function Window:prerender()
    ISCollapsableWindow.prerender(self)
    if self.isCollapsed or not self.search then return end
    local w=self.width
    rect(self,1,self:titleBarHeight(),w-2,self.searchY-10-self:titleBarHeight(),skin.panel)
    text(self,"KAVALASH",18,self.headerY,skin.text,UIFont.Medium)
    text(self,"STOCKAGE",18+getTextManager():MeasureStringX(UIFont.Medium,"KAVALASH "),self.headerY,skin.red,UIFont.Medium)
    right(self,Texts.get("Reserve")..Catalog.number(self.storageCount).." / "..Catalog.number(self.storageCapacity)..Texts.get("Objects"),w-58,self.headerY+2,skin.text,UIFont.Medium)
    rect(self,self.sideWidth+10,self.searchY-8,1,self.footerY-self.searchY+8,skin.line)
    text(self,Texts.get("SearchLabel"),self.mainX,self.searchY-self.smallHeight-5,skin.muted)
    local crumb=self.reviewMode and (Texts.get("SelectionPrepared").." | "..#self.selection.order..Texts.get("ReferencePlural"))
        or (Catalog.themeLabel(browseTheme(self.theme)).." | "..Catalog.number(self.totalRows)..Texts.get("ReferencePlural"))
    if self.requests:pending() then crumb=Texts.get("SearchPending") end
    text(self,self:fit(crumb,self.mainWidth-(self.theme~="all" and 155 or 0)),self.mainX,self.crumbY,skin.muted)
    if self.gridMode then
        GridView.draw(self,skin,Texts,Catalog,rect,text,right,furnitureIcon)
    else
    text(self,Texts.get("Object"),self.labelX,self.tableY,skin.muted)
    right(self,Texts.get("Stock"),self.stockRight,self.tableY,skin.muted)
    text(self,Texts.get("ToWithdraw"),self.quantityX,self.tableY,skin.muted)
    for _,ctrl in ipairs(self.rowControls) do
        local row=ctrl.row
        if row then
            local selected=self.selection:get(row.key)
            if selected then rect(self,self.mainX,ctrl.y,self.mainWidth,self.rowHeight,skin.selected) end
            rect(self,self.mainX,ctrl.y,self.mainWidth,1,skin.line)
            if ctrl.furnitureIcon then
                furnitureIcon(self,self.mainX+39,ctrl.y+9)
            elseif ctrl.texture then
                self:drawTextureScaledAspect(ctrl.texture,self.mainX+39,ctrl.y+9,26,26,1,1,1,1)
            end
            text(self,ctrl.nameText,self.labelX,ctrl.y+5,skin.text)
            text(self,ctrl.detailText,self.labelX,ctrl.y+6+self.smallHeight,skin.muted)
            right(self,ctrl.stockText,self.stockRight,ctrl.y+(self.rowHeight-self.mediumHeight)/2,
                (selected and selected.quantity and selected.quantity>(tonumber(row.count) or 0)) and skin.red or skin.text,UIFont.Medium)
        end
    end
    if not self.rowControls[1].row then
        text(self,self.reviewMode and Texts.get("NoSelection") or Texts.get("EmptyView"),self.mainX+12,self.rowY+18,skin.muted)
    end
    end -- list view
    rect(self,1,self.footerY,w-2,self.footerHeight-1,skin.panel)
    rect(self,1,self.footerY,w-2,1,skin.line)
    local t=self.totals or self.selection:totals()
    local summary=t.references>0 and (t.references..(t.references>1 and Texts.get("SummaryPlural") or Texts.get("SummarySingular"))
        .." | "..Catalog.number(t.completeCount).."/"..C.MAX_BATCH.." COMPLETE"
        .." | "..Catalog.number(t.stackCount).."/"..C.MAX_STACK_ITEMS.." SIMPLE/CHARGES") or Texts.get("NoSelection")
    if self.hiddenSelections>0 then summary=summary.." | "..self.hiddenSelections..Texts.get("OutsidePage") end
    text(self,self:fit(summary,w-36),18,self.footerY+8,skin.text)
    local ratio=self.capacityAvailable>0 and t.weight/self.capacityAvailable or (t.weight>0 and 2 or 0)
    -- Only the weight LABEL changes to a continuous green -> orange -> red
    -- gradient. Preserve the existing capacity-bar colors.
    local barColor=ratio>1.000001 and skin.red or ratio>=0.85 and skin.orange or skin.green
    local weightColor=withdrawalWeightTint(ratio,self.withdrawalWeightTint)
    local weightY=self.footerY+self.smallHeight+16
    local weightText=Texts.get("WeightOfWithdrawal")..Catalog.kg(t.weight).." / "..Catalog.kg(self.capacityAvailable).." kg"
    local weightFont=getTextManager():MeasureStringX(UIFont.Large,weightText)<=w-36 and UIFont.Large or UIFont.Medium
    text(self,weightText,18,weightY,weightColor,weightFont)
    local barY=weightY+self.largeHeight+5
    rect(self,18,barY,w-36,6,skin.selected)
    rect(self,18,barY,(w-36)*math.min(1,ratio),6,barColor)
    local message=self.statusMessage or ""
    if t.references>0 and self.selectionError then message=self.selectionError
    elseif message=="" then message=Texts.get("Destination").." | "..Catalog.kg(math.max(0,self.capacityAvailable-t.weight))..Texts.get("RemainingSpace") end
    local q=self.client.waiting
    if q then
        local progress=0
        message=Texts.get("Preparing")
        if q.ready then
            local seconds=math.max(1,tonumber(q.seconds) or C.TRANSFER_SECONDS)
            local elapsed=q.startedMs and (now()-q.startedMs)/1000 or 0
            progress=math.max(0,math.min(1,elapsed/seconds))
            message=q.finishSent and Texts.get("ServerValidation") or ((q.operation=="deposit" and Texts.get("Deposit") or Texts.get("Withdrawal"))..Texts.get("InProgress")..math.max(0,math.ceil(seconds-elapsed)).." s")
        end
        if q.operation=="deposit" and q.ready and (q.skipped or 0)>0 then
            message=message.." | "..Texts.get("DepositAccepted")..Catalog.number(q.accepted or 0)
                .." / "..Texts.get("DepositSkipped")..Catalog.number(q.skipped)
                .." - "..TransferMessages.reason(q.skipCode)
        end
        -- Previously this was a barely visible strip at the bottom edge.
        -- A 12px bright fill with a contrasting track sits above the buttons.
        local actionsY=self.height-self.controlHeight-12
        local progressY=actionsY-22
        rect(self,18,progressY,w-36,14,skin.muted)
        rect(self,19,progressY+1,w-38,12,skin.background)
        rect(self,19,progressY+1,(w-38)*progress,12,skin.transferProgress)
    end
    local first,second=self:statusLines(message,w-36)
    local statusColor=(not q and t.references>0 and self.selectionError) and skin.red
        or (q and (q.skipped or 0)>0 and skin.orange) or skin.muted
    text(self,first,18,barY+12,statusColor)
    if second then text(self,second,18,barY+12+self.smallHeight,statusColor) end
    -- Visual feedback follows authoritative results, never a click prediction.
    if self.uiFeedbackAt or self.uiViewAt then
        local stamp=now()
        if self.uiFeedbackAt then
            if not UIEffects.flashLine(self,1,self.footerY,w-2,self.uiFeedbackColor,self.uiFeedbackAt,stamp) then
                self.uiFeedbackAt=nil
            end
        end
        if self.uiViewAt then
            if not UIEffects.flashLine(self,self.mainX,self.tableY,self.mainWidth,skin.green,self.uiViewAt,stamp) then
                self.uiViewAt=nil
            end
        end
    end
end

function Window:close()
    if self.closed then return end
    if self.openX~=self.x or self.openY~=self.y
        or self.openWidth~=self.width or self.openHeight~=self.height then
        self:rememberGeometry()
    end
    self.closed=true
    self.client.onWindowClosed(self)
    ISCollapsableWindow.close(self)
    self:removeFromUIManager()
end
return Window



