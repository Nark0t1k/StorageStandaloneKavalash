-- Alternative client-only presentation. The existing row controls, exact
-- Storage keys, selection basket, page requests and transfer handlers stay
-- authoritative. No independent stock cache, item creation or network calls.
local UITheme = require("Kavalash_Base/UITheme")
local UIEffects = require("Kavalash_Base/UIEffects")
local UIComponents = require("Kavalash_Base/UIComponents")
local M = {}
local GAP = 5
local MIN_TILE = 52
local MAX_TILE = 76

function M.measure(win, maxPage)
    local height = win.footerY-win.rowY-10
    local detailW = math.max(190, math.min(258, math.floor(win.mainWidth*0.36)))
    local gridW = win.mainWidth-detailW-12
    local minTile=math.max(MIN_TILE,win.smallHeight+25)
    local minDetailH = (win.smallHeight+3)*5+win.controlHeight*3+win.smallHeight*2+55
    win.gridAvailable = minTile<=MAX_TILE and gridW>=minTile*2+GAP
        and height>=math.max(minDetailH,minTile)
    win.gridMode = win.gridRequested==true and win.gridAvailable
    if not win.gridMode then return end
    local tile = math.max(minTile, math.min(MAX_TILE, math.floor((gridW-GAP*3)/4)))
    local cols = math.min(maxPage,math.max(1,math.floor((gridW+GAP)/(tile+GAP))))
    local rows = math.max(1,math.floor((height+GAP)/(tile+GAP)))
    win.gridTile,win.gridCols=tile,cols
    win.gridW,win.gridDetailW=gridW,detailW
    win.gridDetailX=win.mainX+gridW+12
    win.gridHeight=height
    win.pageSize=cols*math.min(rows,math.floor(maxPage/cols))
    win.pageY=win.rowY+height+7
end

local function put(w,x,y,width,height)
    w:setX(x);w:setY(y);w:setWidth(width);w:setHeight(height)
end

function M.styleToggle(win,Texts,skin)
    local b=win.viewButton
    b:setTitle("")
    b.backgroundColor=win.gridMode and skin.selected or skin.panel
    b.borderColor=win.gridMode and skin.green or skin.line
    b:setTooltip(Texts.get(win.gridMode and "ViewList" or "ViewIcons"))
    if not win.gridAvailable then b:setTooltip(Texts.get("ViewIconsUnavailable")) end
    b.render=function(btn)
        local c=win.gridAvailable and skin.green or skin.muted
        local x,y=math.floor((btn.width-16)/2),math.floor((btn.height-14)/2)
        if win.gridMode then
            for i=0,2 do btn:drawRect(x,y+i*5,16,2,1,c.r,c.g,c.b) end
        else
            for i=0,1 do for j=0,1 do
                btn:drawRect(x+i*9,y+j*8,7,6,1,c.r,c.g,c.b)
            end end
        end
    end
end

function M.position(win)
    if not win.gridQuickButtons then
        win.gridQuickButtons={}
        for _,value in ipairs({"-","+","0","1","10","100"}) do
            local b=win:button(0,0,30,win.controlHeight,value,"GRID_QUANTITY")
            b.quantityAction=value
            b:setVisible(false)
            win.gridQuickButtons[#win.gridQuickButtons+1]=b
        end
    end
    for _,b in ipairs(win.gridQuickButtons) do b:setVisible(false) end
    if win.gridMode then
        local x=win.gridDetailX+8
        local y=win.rowY+win.gridHeight-win.controlHeight*2-win.smallHeight-17
        local w=win.gridDetailW-16
        local step=math.floor((w-20)/5)
        put(win.gridQuickButtons[1],x,y,30,win.controlHeight)
        put(win.gridQuickButtons[2],x+w-30,y,30,win.controlHeight)
        for i=3,6 do put(win.gridQuickButtons[i],x+(i-3)*(step+5),y+win.controlHeight+5,step,win.controlHeight) end
    end
    for i,ctrl in ipairs(win.rowControls) do
        if win.gridMode then
            local tile=win.gridTile
            ctrl.gridX=win.mainX+((i-1)%win.gridCols)*(tile+GAP)
            ctrl.gridY=win.rowY+math.floor((i-1)/win.gridCols)*(tile+GAP)
            put(ctrl.hit,ctrl.gridX,ctrl.gridY,tile,tile)
            ctrl.hit.internal="GRID_FOCUS"
            local x=win.gridDetailX+8
            local y=win.rowY+win.gridHeight-win.controlHeight*2-win.smallHeight-17
            local width=win.gridDetailW-16
            put(ctrl.star,x,win.rowY+8,28,win.controlHeight)
            local step=math.floor((width-20)/5)
            put(ctrl.max,x+4*(step+5),y+win.controlHeight+5,width-4*(step+5),win.controlHeight)
            put(ctrl.quantity,x+35,y,width-70,win.controlHeight)
        else
            ctrl.hit.internal="TOGGLE"
        end
    end
end

function M.prepareRow(win,ctrl,Texts,Catalog)
    local row=ctrl.row
    local width=win.gridDetailW-16
    ctrl.gridCountText=win:fit(Catalog.number(row.count)..(row.mode=="CHARGES" and " "..Texts.get("ChargeUnitShort") or ""),win.gridTile-6)
    ctrl.gridName=win:fit(ctrl.displayName,width)
    ctrl.gridStock=win:fit(Texts.get("Stock").." : "..ctrl.stockText,width)
    ctrl.gridWeight=win:fit(Texts.get("UnitWeight")..(row.weightKnown==false and Texts.get("Unavailable") or Catalog.kg(row.weight).." kg"),width)
    ctrl.gridDetail=win:fit(ctrl.fullDetailText,width)
    ctrl.gridQty=nil
end

function M.resolveFocus(win)
    if not win.gridMode then return end
    local first
    for _,ctrl in ipairs(win.rowControls) do
        if ctrl.row then
            first=first or ctrl.row.key
            if ctrl.row.key==win.gridFocusKey then return end
        end
    end
    win.gridFocusKey=first
end

function M.refreshControls(win, canSelect, busy)
    if not win.gridMode then return end
    local hasFocus=false
    for _,ctrl in ipairs(win.rowControls) do
        local row=ctrl.row
        local focused=row and row.key==win.gridFocusKey
        -- A view-only user can still inspect an item. Keep the transparent
        -- hit target enabled to avoid the native disabled black overlay.
        ctrl.hit:setVisible(row~=nil)
        ctrl.hit:setEnable(true)
        ctrl.tick:setVisible(false)
        ctrl.star:setVisible(focused and not busy and (win.reviewMode or not win.pageStale) or false)
        ctrl.quantity:setVisible(focused and canSelect or false)
        ctrl.max:setVisible(focused and canSelect or false)
        if focused then hasFocus=true end
    end
    win.gridCanSelect=hasFocus and canSelect
    for _,b in ipairs(win.gridQuickButtons or {}) do
        b:setVisible(hasFocus and canSelect)
        b:setEnable(hasFocus and canSelect)
    end
end

function M.draw(win,skin,Texts,Catalog,rect,text,right,furnitureIcon)
    local x,y=win.gridDetailX,win.rowY
    local w,h=win.gridDetailW,win.gridHeight
    local tile=win.gridTile
    rect(win,x,y,w,h,skin.panel)
    win:drawRectBorder(x,y,w,h,1,skin.line.r,skin.line.g,skin.line.b)
    local focus,hoverKey
    local mx,my=win:getMouseX(),win:getMouseY()
    local stamp=getTimestampMs()
    local animations=UIEffects.enabled()
    for _,ctrl in ipairs(win.rowControls) do
        local row=ctrl.row
        if row then
            local tx,ty=ctrl.gridX,ctrl.gridY
            local selected=win.selection:get(row.key)
            local focused=row.key==win.gridFocusKey
            local hovered=mx>=tx and mx<tx+tile and my>=ty and my<ty+tile
            if focused then focus=ctrl end
            local palette=UITheme.v2
            local border=focused and skin.green or skin.line
            UIComponents.tileFrame(win,tx,ty,tile,tile,
                (focused or hovered or selected) and palette.tileActive or palette.tile,border)
            if hovered then
                hoverKey=row.key
                if win.uiHoverKey~=hoverKey then win.uiHoverAt=stamp end
                if animations then UIEffects.corners(win,tx,ty,tile,tile,skin.green,win.uiHoverAt,stamp) end
            end
            if focused and animations and win.gridFocusAt then
                UIEffects.flashBorder(win,tx,ty,tile,tile,skin.green,win.gridFocusAt,stamp)
            end
            local iconSize=math.min(tile-14, tile-win.smallHeight-9)
            local ix,iy=tx+(tile-iconSize)/2,ty+4
            if ctrl.texture then
                win:drawTextureScaledAspect(ctrl.texture,ix,iy,iconSize,iconSize,1,1,1,1)
            elseif ctrl.furnitureIcon then
                furnitureIcon(win,tx+(tile-26)/2,ty+5)
            else
                win:drawTextCentre("?",tx+tile/2,ty+6,skin.muted.r,skin.muted.g,skin.muted.b,1,UIFont.Medium)
            end
            if selected then text(win,"X",tx+4,ty+2,skin.green) end
            if win.favorites:has(row.fullType) then right(win,"*",tx+tile-4,ty+2,skin.green) end
            -- CHARGES are units, not number of objects. Detail keeps the full
            -- dual count and tooltip; the tile uses a short count with unit.
            right(win,ctrl.gridCountText,tx+tile-3,ty+tile-win.smallHeight-3,skin.text)
        end
    end
    win.uiHoverKey=hoverKey
    if not hoverKey then win.uiHoverAt=nil end
    if win.gridFocusAt and stamp-win.gridFocusAt>=UIEffects.FLASH_MS then win.gridFocusAt=nil end
    if not focus then
        text(win,win:fit(Texts.get(win.reviewMode and "NoSelection" or (win.pageStale and "Loading" or "EmptyView")),win.gridW-8),win.mainX+4,y+12,skin.muted)
        return
    end
    local row=focus.row
    local dx,dy=x+8,y+8
    local line=win.smallHeight+3
    local quantityY=y+h-win.controlHeight*2-win.smallHeight-17
    local controlY=quantityY-win.smallHeight-10
    dy=dy+win.controlHeight+5
    local showIcon=controlY-dy>=line*4+46
    if showIcon then
        if focus.texture then
            local detailIconSize=math.min(80,w-16,controlY-dy-line*4-6)
            win:drawTextureScaledAspect(focus.texture,x+math.floor((w-detailIconSize)/2),dy,detailIconSize,detailIconSize,1,1,1,1)
            dy=dy+detailIconSize+4
        elseif focus.furnitureIcon then
            furnitureIcon(win,x+math.floor((w-26)/2),dy)
            dy=dy+44
        else
            dy=dy+44
        end
    end
    local function drawLine(value,color)
        if dy+win.smallHeight<=controlY-3 then
            text(win,value,dx,dy,color)
            dy=dy+line
        end
    end
    drawLine(focus.gridName,skin.text)
    drawLine(focus.gridStock,skin.green)
    drawLine(focus.gridWeight,skin.muted)
    drawLine(focus.gridDetail,skin.muted)
    if win.gridCanSelect then
        win:drawRect(dx,controlY,w-16,1,1,skin.line.r,skin.line.g,skin.line.b)
        text(win,Texts.get("WithdrawalQuantity"),dx,controlY+4,skin.green)
        local selected=win.selection:get(row.key)
        local n=selected and selected.quantity or 0
        local weight=tonumber(row.weight)
        local value=Texts.get("Unavailable")
        if n and n>=0 and n<math.huge and n==math.floor(n) and weight and row.weightKnown~=false then
            local physical=row.mode=="CHARGES" and math.ceil(n/math.max(1,tonumber(row.maxUses) or 1)) or n
            value=Catalog.kg(physical*weight).." kg"
        end
        local label=Texts.get("WeightOfWithdrawal")..value
        text(win,win:fit(label,w-16),dx,quantityY+win.controlHeight*2+8,skin.muted)
    end
end

return M

