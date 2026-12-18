if isServer and isServer() then return {} end
require "TimedActions/ISTimedActionQueue"
-- Charger le registre vanilla avant d'installer le controle Storage.
require "ISUI/LootWindow/ISLootWindowContainerControls"

local C = require("Kavalash_Storage/Config")
local VehicleTrunks = require("Kavalash_Storage/VehicleTrunks")
local SafehouseClient = require("Kavalash_SafehouseClaim/Client")
local TransferAction = require("Kavalash_Storage/TransferAction")
local Window = require("Kavalash_Storage/Window")
local ProximityCompat = require("Kavalash_Storage/ProximityCompat")
local Favorites = require("Kavalash_Storage/Favorites")
local Texts = require("Kavalash_Storage/Texts")
local Client = {
    window = nil, waiting = nil, linked = nil,
    nextTransferId = 0, nextPageId = 0,
    lastBrowse = nil, -- Category and subcategory, client-session RAM only.
}

local pendingMovementTick = nil
local function stopPendingMovementCheck()
    if not pendingMovementTick then return end
    Events.OnTick.Remove(pendingMovementTick)
    pendingMovementTick = nil
end


local function getTarget(container)
    if not container or container:getType() == "proxInv"
        or container:getType() == "floor" or container:getType() == "local" then return nil end
    -- Vehicle containers are not entries in square:getObjects(). Connect
    -- supported trunk/roof-rack cargo parts, never seats or glove boxes.
    local part=container:getVehiclePart()
    if part then
        if not VehicleTrunks.isSupported(part) or part:getItemContainer()~=container then return nil end
        local vehicle=part:getVehicle()
        if not vehicle then return nil end
        return {targetKind="vehicle",vehicleId=vehicle:getId(),partId=part:getId(),
            x=math.floor(vehicle:getX()),y=math.floor(vehicle:getY()),
            z=math.floor(vehicle:getZ())}
    end
    local object = container:getParent()
    local square = object and object:getSquare()
    if not square then return nil end
    local objects = square:getObjects()
    for index = 0, objects:size()-1 do
        if objects:get(index) == object then
            return {x=square:getX(), y=square:getY(), z=square:getZ(),
                objectIndex=index}
        end
    end
    return nil
end

-- Check the selected distant container and the player against the
-- SafehouseClaim rectangles already synchronized for this player.
-- No world scan or extra network request in the inventory UI.
local function claimAtTarget(target, playerNum, stateOverride)
    if not target then return nil end
    local player = getSpecificPlayer(playerNum or 0)
    local state = stateOverride or SafehouseClient.state
    if not player or not state or
        tostring(state.username or "") ~= tostring(player:getUsername() or "") then
        return nil
    end
    local px, py = player:getX(), player:getY()
    for _, house in ipairs(state.safehouses or {}) do
        local x, y = tonumber(house.x), tonumber(house.y)
        local w, h = tonumber(house.w), tonumber(house.h)
        if x and y and w and h
            and px >= x and py >= y and px < x + w and py < y + h
            and target.x >= x and target.y >= y
            and target.x < x + w and target.y < y + h then
            return house
        end
    end
    return nil
end

-- Keep the existing access/upgrade policy separate from mere visibility:
-- the button remains visible but disabled inside a claim without Storage.
local function storagePermission(target, playerNum, permission, stateOverride)
    -- Best-effort client UI guard. The server always checks its own SandboxVars.
    if not C.allowAccess() then return false end
    if permission == "deposit" and not C.allowDeposit() then return false end
    if permission == "withdraw" and not C.allowWithdraw() then return false end
    local house = claimAtTarget(target, playerNum, stateOverride)
    if not house or not house.upgrades or house.upgrades.storageEnabled ~= true then
        return false
    end
    -- Vehicle cargo (trunk and roof rack) requires the claim's paid upgrade.
    if target.targetKind == "vehicle" and house.upgrades.vehicleAccessEnabled ~= true then
        return false
    end
    local rights = house.storagePermissions
    return rights ~= nil and rights[permission] == true
end

-- View controls opening the catalog; Deposit and Withdraw remain independent.
local function storageUnlocked(target, playerNum, stateOverride)
    return storagePermission(target, playerNum, "view", stateOverride)
end

-- Permissions are resolved from the synchronized claim; the server rechecks every request.
-- A missing Java bridge is refused server-side and never falls back to JSON.
local function sqlReady(playerNum)
    return getSpecificPlayer(playerNum or 0)~=nil
end

local function sameTarget(a,b)
    if not a or not b or a.targetKind~=b.targetKind then return false end
    if a.x~=b.x or a.y~=b.y or a.z~=b.z then return false end
    if a.targetKind=="vehicle" then
        return a.vehicleId==b.vehicleId and a.partId==b.partId
    end
    return a.objectIndex==b.objectIndex
end

local function send(command,params)
    if not Client.linked then return end
    local player = getSpecificPlayer(Client.linked.playerNum)
    if not player then return end
    local args={}
    for k,v in pairs(Client.linked.target) do args[k]=v end
    for k,v in pairs(params or {}) do args[k]=v end
    sendClientCommand(player,C.MODULE,command,args)
end

-- Cancel is sent before dropping the virtual connection, including on UI close.
-- The server token makes a delayed cancellation harmless to a newer request.
function Client.cancelTransfer(token, fromAction)
    local q = Client.waiting
    if not q or (token and q.token ~= token) then return end
    if not q.finishSent then
        send("transfer", {phase="cancel",operation=q.operation,token=q.token})
    end
    Client.waiting = nil
    stopPendingMovementCheck()
    if Client.window and not Client.window.closed then Client.window:transferCancelled() end
    if not fromAction and q.action and q.action.action then
        q.action:forceStop()
    end
end

local function unlink()
    if Client.waiting then Client.cancelTransfer(Client.waiting.token) end
    Client.linked=nil
end

local function stillAtStart(q)
    local link=Client.linked
    local player=link and getSpecificPlayer(link.playerNum)
    if not player or player:isDead() then return false end
    local dx=player:getX() - q.startX
    local dy=player:getY() - q.startY
    if link.target.targetKind=="vehicle"
        and not sameTarget(link.target,getTarget(link.container)) then
        return false
    end
    return dx*dx+dy*dy <= 0.09
        and math.floor(player:getZ())==q.startZ
end

-- Aucune surveillance tant qu'aucun START n'attend la reponse serveur.
-- Apres ACK, la TimedAction valide elle-meme position et interruption.
local function startPendingMovementCheck()
    if pendingMovementTick then return end
    pendingMovementTick = function()
        local q = Client.waiting
        if not q or q.ready or q.finishSent then
            stopPendingMovementCheck()
        elseif not stillAtStart(q) then
            Client.cancelTransfer(q.token)
        end
    end
    Events.OnTick.Add(pendingMovementTick)
end

function Client.completeTransfer(token)
    local q=Client.waiting
    if not q or q.token~=token or not q.ready or q.finishSent then return end
    if not stillAtStart(q) then
        Client.cancelTransfer(token, true)
        return
    end
    q.finishSent=true
    stopPendingMovementCheck()
    local args={phase="finish",operation=q.operation,token=q.token}
    for k,v in pairs(q.params) do args[k]=v end
    send("transfer",args)
end

function Client.nextPageRequestId()
    -- Global to the client module, so a closed/reopened window cannot accept
    -- a delayed page from its predecessor.
    Client.nextPageId=Client.nextPageId+1
    return Client.nextPageId
end
function Client.requestPage(args)
    args.v2Catalog=true
    send("page",args)
end
function Client.requestDetails(keys,requestId)
    if type(keys)~="table" or #keys==0 or #keys>C.PAGE_SIZE then return end
    send("details",{keys=keys,requestId=requestId})
end
function Client.onWindowClosed(window)
    if Client.window==window then
        -- Only the category path is kept; page, search, basket and sorting
        -- intentionally reset when the menu is opened again.
        Client.lastBrowse={
            playerNum=Client.linked and Client.linked.playerNum,
            theme=window.theme,
            subcategory=window.subcategory,
        }
        Client.window=nil
        unlink()
        ProximityCompat.release()
        ISInventoryPage.dirtyUI()
    end
end
function Client.open(playerNum,container)
    local target=getTarget(container)
    if not sqlReady(playerNum) or not storageUnlocked(target,playerNum) then return end
    if Client.window then Client.window:close() end
    Client.linked={playerNum=playerNum,container=container,target=target}
    local player=getSpecificPlayer(playerNum)
    Client.favorites=Favorites.load(player and player:getUsername() or "")
    local window=Window:new(Client)
    window:initialise()
    Client.window=window
    window:addToUIManager()
    ProximityCompat.acquire()
    ISInventoryPage.dirtyUI()
end
-- Native B42 ModOptions: no default binding, no custom persistence.
require "PZAPI/ModOptions"
local options = PZAPI.ModOptions:getOptions("Kavalash_Storage")
    or PZAPI.ModOptions:create("Kavalash_Storage", "UI_KavalashStorage_StockageName")
local toggleKey = options:getOption("ToggleStorage")
    or options:addKeyBind("ToggleStorage", getText("UI_KavalashStorage_ToggleKey"), 0,
        "UI_KavalashStorage_ToggleKeyHint")

local function onStorageKey(key)
    local assigned = tonumber(toggleKey:getValue()) or 0
    if assigned <= 0 or key ~= assigned then return end
    local playerNum = 0 -- Keyboard controls the primary local player.
    local player = getSpecificPlayer(playerNum)
    if not player or player:isDead() then return end
    -- Java static methods are not exposed consistently by every Lua bridge.
    -- A modal check must never abort the configured shortcut.
    local ok, modal = pcall(function() return UIManager.isModalVisible() end)
    if ok and modal then return end
    local link = Client.linked
    if link then
        if link.playerNum ~= playerNum then return end
        if Client.window then Client.window:close() else unlink() end
        return
    end
    local page = getPlayerLoot(playerNum)
    -- B42 keeps the actual selected container on the inventory pane.
    local container = page and page.inventoryPane and page.inventoryPane.inventory
        or (page and page.inventory)
    if not container or not getTarget(container) then return end
    -- Only a container still present in the vanilla loot page is eligible.
    -- Client.open applies the same claim, access and vehicle rules as the toolbar.
    for _, button in ipairs(page.backpacks or {}) do
        if button.inventory == container then
            Client.open(playerNum, container)
            return
        end
    end
end
Events.OnKeyStartPressed.Add(onStorageKey)

function Client.beginTransfer(operation,params)
    if not Client.linked or Client.waiting
        or not sqlReady(Client.linked.playerNum) then return end
    -- The trunk may have been driven away while the catalogue stayed open.
    if Client.linked.target.targetKind=="vehicle"
        and not sameTarget(Client.linked.target,getTarget(Client.linked.container)) then
        return
    end
    -- UI guard only: Server.perform authoritatively rechecks permissions.
    local permission=operation=="deposit" and "deposit"
        or operation=="withdraw" and "withdraw" or nil
    if not permission or not storagePermission(Client.linked.target,
        Client.linked.playerNum,permission) then return end
    local player=getSpecificPlayer(Client.linked.playerNum)
    if not player or player:isDead() then return end
    Client.nextTransferId=Client.nextTransferId+1
    local q={
        token=Client.nextTransferId,operation=operation,params=params,ready=false,
        startX=player:getX(),startY=player:getY(),startZ=math.floor(player:getZ())
    }
    Client.waiting=q
    startPendingMovementCheck()
    -- Server preflight validates admission and capacity before the action.
    -- The server binds accepted IDs to the session and revalidates at finish.
    local start={phase="start",operation=operation,token=q.token}
    if operation=="deposit" then
        start.items=q.params.items
        start.autoPack=Client.favorites:getDepositOption("autoPack")
        start.allowSellable=Client.favorites:getDepositOption("allowSellable")
    end
    send("transfer",start)
end

-- KAVALASH_ProximityInventory hotkey states are disabled while Storage is open.
-- The normal container stays selected; only proximity visibility returns on close.
Events.OnRefreshInventoryWindowContainers.Add(function(page,state)
    -- Also guard against another mod changing the flag directly during a refresh.
    ProximityCompat.enforce()
    local link=Client.linked
    if not link or page.onCharacter or page.player~=link.playerNum
        or state~="end" then return end
    local desired=nil
    for _,buttonRef in ipairs(page.backpacks or {}) do
        if buttonRef.inventory==link.container then desired=buttonRef;break end
    end
    if not desired then
        if Client.window then Client.window:close() else unlink() end
        return
    end
    if page.inventory~=link.container then
        page.inventory=link.container
        if page.inventoryPane then
            page.inventoryPane.inventory=link.container
            page.inventoryPane.lastinventory=link.container
            page.inventoryPane:refreshContainer()
        end
    end
    page.selectedButton=desired
end)

-- B42 container icon context menu, keeping vanilla Rename and other mod options.
-- ProximityInventory wraps the same method; we delegate to it first.
local oldBackpackRightMouseDown = ISInventoryPage.onBackpackRightMouseDown
function ISInventoryPage:onBackpackRightMouseDown(x, y)
    local container = self.inventory
    local target = not self.onCharacter and getTarget(container) or nil
    -- Fetch once before vanilla builds its menu. A second get() would clear
    -- the options vanilla just added (including Rename).
    local playerNum = self.player or 0
    local context = target and ISContextMenu.get(playerNum, getMouseX(), getMouseY()) or nil
    local result = oldBackpackRightMouseDown(self, x, y)
    if not target or not context then return result end
    local linked = Client.linked
    local active = linked and linked.playerNum == playerNum and sameTarget(linked.target,target)
    if active then
        context:addOption(Texts.get("DisconnectStorage"), nil, function()
            if Client.window then Client.window:close() else unlink() end
        end)
    elseif sqlReady(playerNum) and storageUnlocked(target,playerNum) then
        context:addOption(Texts.get("ConnectStorage"), nil, function()
            Client.open(playerNum,container)
        end)
    end
    return result
end

-- B42.21 exposes a native handler registry. This avoids conflicting with
-- the vanilla arrange() lifecycle that removes/rebuilds its child controls.
local function installStorageToolbar()
    local controls=ISLootWindowContainerControls
    if not controls or not controls.AddHandler then return false end
    if controls._kavalashStorageHandlerInstalled then return true end
    local Handler={Type="KavalashStorageConnect"}
    Handler.__index=Handler
    function Handler:new()
        return setmetatable({},Handler)
    end
    function Handler:shouldBeVisible()
        return claimAtTarget(getTarget(self.container), self.playerNum) ~= nil
    end
    -- Shared action for the toolbar and controller; Client.open checks permission.
    function Handler:perform()
        local target=getTarget(self.container)
        if not target then return end
        local link=Client.linked
        if link and sameTarget(link.target,target) then
            if Client.window then Client.window:close() else unlink() end
        else
            Client.open(self.playerNum,self.container)
        end
    end
    function Handler:getControl()
        if not self.control then
            self.control=ISButton:new(1,1,184,26,Texts.get("ConnectStorage"),self,self.perform)
            self.control:initialise()
            self.control.borderColor={r=0.4,g=0.7,b=0.9,a=1}
        end
        local target = getTarget(self.container)
        local disconnecting = Client.linked and
            Client.linked.playerNum == self.playerNum and
            sameTarget(Client.linked.target, target)
        local unlocked = storageUnlocked(target,self.playerNum)
        self.control:setTitle(disconnecting and Texts.get("Disconnect")
            or Texts.get("ConnectStorage"))
        self.control:setEnable(sqlReady(self.playerNum) and (disconnecting or unlocked))
        local house = target and claimAtTarget(target, self.playerNum)
        local needsVehicleUpgrade = target and target.targetKind == "vehicle"
            and house and house.upgrades and house.upgrades.storageEnabled == true
            and house.upgrades.vehicleAccessEnabled ~= true
        self.control:setTooltip(not disconnecting and needsVehicleUpgrade
            and Texts.get("VehicleAccessUpgradeHint")
            or (not disconnecting and not unlocked
                and "Stockage non active ou acces non autorise : contactez le proprietaire du claim."
                or ""))
        return self.control
    end
    -- B42 calls this method on each visible handler for the joypad menu.
    -- This handler has no vanilla superclass to supply a default method.
    function Handler:handleJoypadContextMenu(context)
        local target=getTarget(self.container)
        if not target then return end
        local link=Client.linked
        local disconnecting=link and link.playerNum==self.playerNum
            and sameTarget(link.target,target)
        local unlocked=storageUnlocked(target,self.playerNum)
        local option=context:addOption(disconnecting and Texts.get("DisconnectStorage")
            or Texts.get("ConnectStorage"),self,self.perform)
        if option and not (sqlReady(self.playerNum) and (disconnecting or unlocked)) then
            option.notAvailable=true
        end
    end
    controls.AddHandler(Handler)
    controls._kavalashStorageHandlerInstalled=true
    return true
end
local function registerStorageToolbar()
    installStorageToolbar()
end
-- Le registre vanilla a ete require plus haut : aucun polling necessaire.
registerStorageToolbar()
Events.OnGameStart.Add(registerStorageToolbar)
Events.OnCreatePlayer.Add(registerStorageToolbar)

local function onItemContext(playerNum,context,items)
    local link=Client.linked
    if not link or link.playerNum~=playerNum or not sqlReady(playerNum)
        or not storagePermission(link.target,playerNum,"deposit") then return end
    local selected={}
    local seen={}
    local excluded=0
    local player=getSpecificPlayer(playerNum)
    local allowUnwanted=Client.favorites:getDepositOption("allowUnwanted")
    local function add(item)
        if not item or not item.getID or item:getContainer()~=link.container then return end
        local id=item:getID()
        if seen[id] then return end
        seen[id]=true
        if not allowUnwanted and item:isUnwanted(player) then
            excluded=excluded+1
            return
        end
        selected[#selected+1]={id=id,quantity=1}
    end
    for _,v in ipairs(items or {}) do
        if type(v)=="table" and v.items then
            for _,sub in ipairs(v.items) do add(sub) end
        else
            add(v)
        end
    end
    if #selected==0 and excluded==0 then return end
    -- Show the *actual* number of inventory IDs in the PZ context-menu
    -- selection. The server validates up to 200 COMPLETE + 1000 stack items.
    -- This client-only total protects request size; it is not the authority.
    local title=Texts.get("DepositStorage").." ("
        ..tostring(#selected)..Texts.get("PhysicalObjects")..")"
    -- Show the maximum in the menu itself instead of a character speech bubble.
    if #selected>C.MAX_DEPOSIT_ITEMS then
        title=Texts.get("DepositLimitContext").." ("
            ..tostring(#selected).." / "..tostring(C.MAX_DEPOSIT_ITEMS)..")"
    end
    if excluded>0 then title=title.." | "..Texts.get("DepositSkipped")..tostring(excluded) end
    local opt=context:addOption(title,nil,function()
        if #selected==0 then
            if Client.window then Client.window:transferError("DEPOSIT_FILTERED",nil,"deposit") end
            return
        end
        if #selected>C.MAX_DEPOSIT_ITEMS then
            if Client.window then
                Client.window:transferError("R15_DEPOSIT_SELECTION_LIMIT",nil,"deposit")
            end
            return
        end
        Client.beginTransfer("deposit",{items=selected,filtered=excluded})
    end)
    if opt and context.options and #context.options>1 then
        table.remove(context.options)
        table.insert(context.options,1,opt)
    end
end
Events.OnFillInventoryObjectContextMenu.Add(onItemContext)

Events.OnServerCommand.Add(function(module,command,args)
    -- L'achat est notifie par SafehouseClaim ; reevaluer le bouton loot
    -- sans polling ni nouvelle requete reseau.
    if module=="Kavalash_SafehouseClaim" and command=="state" then
        -- Une permission revoquee ferme aussitot la connexion active.
        if Client.linked then
            if not storageUnlocked(Client.linked.target,Client.linked.playerNum,args) then
                if Client.window then Client.window:close() else unlink() end
            elseif Client.window then
                -- Deposit/withdraw rights can change while View stays granted.
                -- Refresh the server-authoritative canWithdraw flag immediately.
                Client.window:page()
            end
        end
        if ISInventoryPage and ISInventoryPage.dirtyUI then ISInventoryPage.dirtyUI() end
    end
    if not Client.window then return end
    args=args or {}
    if module=="Kavalash_SafehouseClaim" and command=="result"
        and args.success==true and args.code=="UPGRADE_PURCHASED" then
        Client.window:page()
        return
    end
    if module~=C.MODULE then return end
    if command=="page" then Client.window:setPage(args)
    elseif command=="details" then Client.window:setDetails(args)
    elseif command=="started" then
        local q=Client.waiting
        if not q or q.token~=tonumber(args.token) or q.ready then return end
        if not stillAtStart(q) then
            Client.cancelTransfer(q.token)
            return
        end
        local link=Client.linked
        local player=link and getSpecificPlayer(link.playerNum)
        if not player then Client.cancelTransfer(q.token);return end
        q.ready=true
        q.accepted=tonumber(args.accepted)
        q.skipped=(tonumber(args.skipped) or 0)+(tonumber(q.params.filtered) or 0)
        q.skipCode=args.skipCode
        stopPendingMovementCheck()
        q.seconds=tonumber(args.seconds) or C.TRANSFER_SECONDS
        local action=TransferAction:new(player,q.seconds,q.token,
            function(id)
                local current=Client.waiting
                return current and current.token==id and current.ready
                    and not current.finishSent and stillAtStart(current)
            end,
            function(id)
                local current=Client.waiting
                if current and current.token==id then current.startedMs=getTimestampMs() end
            end,
            function(id) Client.completeTransfer(id) end,
            function(id) Client.cancelTransfer(id,true) end)
        q.action=action
        ISTimedActionQueue.add(action)
    elseif command=="error" then
        if args.requestId then Client.window:pageError(args);return end
        if args.token and (not Client.waiting or Client.waiting.token~=tonumber(args.token)) then return end
        local q=Client.waiting
        Client.waiting=nil
        stopPendingMovementCheck()
        if q and q.action and q.action.action then q.action:forceStop() end
        -- Keep an unambiguous, already-visible group name when the server
        -- can no longer resolve that group's IDs. Never guess in mixed batches.
        local itemType=args.itemType
        if (not itemType or itemType=="") and q and q.operation=="withdraw"
            and args.code=="R18_GROUP_STOCK_CHANGED"
            and #Client.window.selection.order==1 then
            local selected=Client.window.selection:get(Client.window.selection.order[1])
            if selected and selected.row and selected.row.mode=="COMPLETE" then
                itemType=selected.row.fullType
            end
        end
        Client.window:transferError(args.code,itemType,q and q.operation)
    elseif command=="result" then
        if args.token and (not Client.waiting or Client.waiting.token~=tonumber(args.token)) then return end
        local q=Client.waiting
        Client.waiting=nil
        stopPendingMovementCheck()
        -- Preserve the UI confirmation and inventory refresh without speech.
        local filtered=q and q.operation=="deposit" and (tonumber(q.params.filtered) or 0) or 0
        local skipped=(tonumber(args.skipped) or 0)+filtered
        Client.window:transferResult(q and q.operation,args.count,skipped,
            args.skipCode or (filtered>0 and "DEPOSIT_FILTERED" or nil))
        ISInventoryPage.dirtyUI()
    end
end)
-- While waiting for the server's start ACK there is no timed action yet:
-- Reconnecting starts a fresh browse session. No settings/JSON write.
-- Both events are present in PZ B42 client multiplayer event definitions.
Events.OnConnected.Add(function()
    Client.lastBrowse=nil
    Client.storageIconView=nil
    Client.waiting=nil
    stopPendingMovementCheck()
end)
Events.OnDisconnect.Add(function()
    -- Restore the player's saved Proximity Inventory setting even when the
    -- server disconnects before the Storage window can be closed normally.
    ProximityCompat.release()
    Client.lastBrowse=nil
    Client.storageIconView=nil
    Client.waiting=nil
    stopPendingMovementCheck()
end)
return Client

