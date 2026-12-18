if not isServer or not isServer() then return {} end
local C = require("Kavalash_Storage/Config")
local VehicleTrunks = require("Kavalash_Storage/VehicleTrunks")
local Store = require("Kavalash_Storage/Store")
local SafeCore = require("Kavalash_SafehouseClaim/Core")
local SafeStore = require("Kavalash_SafehouseClaim/Store")
local Upgrades = require("Kavalash_SafehouseClaim/Upgrades")
local Transfer = require("Kavalash_Storage/Transfer")
local Audit = require("Kavalash_Storage/TransferAudit")
local SafehouseServer = require("Kavalash_SafehouseClaim/Server")
local Server = {}

-- One cheap, indexed SQLite existence check only when a player/admin releases
-- a claim. Storage owns this callback; SafehouseClaim needs no SQL dependency.
SafehouseServer.registerReleaseGuard("Kavalash_Storage", function(house)
    local settings = SafeStore.setting(SafeCore.keyForSafehouse(house))
    local id = tostring(settings.propertyId or "")
    if not id:match("^ksh%-%d+$") then return false, "STORAGE_UNAVAILABLE" end
    if type(KavalashStorageR15StockStatus) ~= "function" then
        return false, "STORAGE_UNAVAILABLE"
    end
    local ok, status = pcall(KavalashStorageR15StockStatus, id)
    if not ok then return false, "STORAGE_UNAVAILABLE" end
    if status == "EMPTY" then return true end
    if status == "NON_EMPTY" then return false, "STORAGE_NOT_EMPTY" end
    return false, "STORAGE_UNAVAILABLE"
end)
local function respond(player, command, args)
    sendServerCommand(player,C.MODULE,command,args or {})
end
local function fail(p,err,token,requestId,itemType)
    respond(p,"error",{code=tostring(err or "FAILED"),token=token,
        requestId=requestId,itemType=itemType})
end
local function identify(player,args)
    if type(args)~="table" then return nil,nil,"INVALID_REQUEST" end
    local x,y,z=tonumber(args.x),tonumber(args.y),tonumber(args.z)
    if not x or not y or not z then return nil,nil,"INVALID_TARGET" end
    local isVehicle=args.targetKind=="vehicle"
    if args.targetKind~=nil and not isVehicle then return nil,nil,"INVALID_TARGET" end
    local container,vehicle,sq
    if isVehicle then
        local vehicleId=tonumber(args.vehicleId)
        local partId=args.partId
        if not vehicleId or vehicleId~=math.floor(vehicleId)
            or type(partId)~="string" or #partId==0 or #partId>64 then
            return nil,nil,"INVALID_TARGET"
        end
        -- Resolve from the live server vehicle, never from client coordinates.
        vehicle=getVehicleById(vehicleId)
        if not vehicle then return nil,nil,"VEHICLE_UNAVAILABLE" end
        local part=vehicle:getPartById(partId)
        if not VehicleTrunks.isSupported(part) then
            return nil,nil,"VEHICLE_UNAVAILABLE"
        end
        container=part:getItemContainer()
        if not container then return nil,nil,"VEHICLE_UNAVAILABLE" end
        if math.abs(vehicle:getCurrentSpeedKmHour())>0.5 then
            return nil,nil,"VEHICLE_MOVING"
        end
        -- Native vehicle access validates the selected cargo compartment,
        -- including custom trunks/roof racks and their proximity rules.
        if not vehicle:canAccessContainer(part:getIndex(),player) then
            return nil,nil,"VEHICLE_INACCESSIBLE"
        end
        local vx,vy,vz=vehicle:getX(),vehicle:getY(),vehicle:getZ()
        if math.floor(x)~=math.floor(vx) or math.floor(y)~=math.floor(vy)
            or math.floor(z)~=math.floor(vz) then
            return nil,nil,"VEHICLE_MOVED"
        end
        x,y,z=vx,vy,vz
        -- A larger radius accommodates long vehicles; vanilla still requires
        -- proximity to the actual trunk above.
        if math.abs(player:getX()-x)>12 or math.abs(player:getY()-y)>12
            or math.floor(player:getZ())~=math.floor(z) then
            return nil,nil,"TOO_FAR"
        end
    else
        if math.abs(player:getX()-x)>3 or math.abs(player:getY()-y)>3
            or math.floor(player:getZ())~=math.floor(z) then
            return nil,nil,"TOO_FAR"
        end
        sq=getCell():getGridSquare(math.floor(x),math.floor(y),math.floor(z))
        if not sq then return nil,nil,"NO_SQUARE" end
    end
    local house=SafeCore.safehouseList()
    local selected=nil
    for _,h in ipairs(house) do
        local r=SafeCore.safehouseRect(h)
        if r and x>=r.x and y>=r.y and x<r.x+r.w and y<r.y+r.h then
            selected=h;break
        end
    end
    if not selected then return nil,nil,"NOT_IN_CLAIM" end
    if not SafeCore.isSafehouseMember(selected,player:getUsername()) and not SafeCore.isAdmin(player) then
        return nil,nil,"NO_ACCESS"
    end
    if not isVehicle then
        local index=math.floor(tonumber(args.objectIndex) or -1)
        if index<0 or index>=sq:getObjects():size() then return nil,nil,"INVALID_OBJECT" end
        local obj=sq:getObjects():get(index)
        container=obj and obj:getContainer() or nil
        if not container then return nil,nil,"NOT_CONTAINER" end
    end
    return selected,container,nil,vehicle
end
local function can(player,h,kind)
    -- These global switches override owner, admin and individual claim rights.
    -- Evaluate every request, including each transfer phase: no restart needed
    -- after an admin changes server SandboxVars.
    if not C.allowAccess() then return false end
    if kind=="Deposit" and not C.allowDeposit() then return false end
    if kind=="Withdraw" and not C.allowWithdraw() then return false end
    if SafeCore.isAdmin(player) or h:getOwner()==player:getUsername() then return true end
    if not SafeCore.isSafehouseMember(h,player:getUsername()) then return false end
    local rights=SafeStore.memberStorageAccess(SafeCore.keyForSafehouse(h),player:getUsername())
    local field=kind=="View" and "view" or kind=="Deposit" and "deposit"
        or kind=="Withdraw" and "withdraw" or nil
    return field ~= nil and rights[field] == true
end
-- Server-only entrypoint; no new client command. Resolve the real player
-- position rather than a client-selected container or property id.
function Server.craftSimpleCounts(player, fullTypes)
    if not Upgrades.VIRTUAL_CRAFT_ENABLED then return nil, "VIRTUAL_CRAFT_DISABLED" end
    if not player then return nil, "NO_PLAYER" end
    local square = player:getCurrentSquare()
    if not square then return nil, "NO_SQUARE" end
    local x, y = square:getX(), square:getY()
    for _, house in ipairs(SafeCore.safehouseList()) do
        local r = SafeCore.safehouseRect(house)
        if r and x >= r.x and y >= r.y and x < r.x+r.w and y < r.y+r.h then
            if not can(player, house, "Withdraw") then return nil, "ACCESS_DENIED" end
            local levels = SafeStore.setting(SafeCore.keyForSafehouse(house)).upgrades
            if not levels.storageEnabled then return nil, "STORAGE_NOT_ACTIVE" end
            if not levels.virtualCraftEnabled then return nil, "VIRTUAL_CRAFT_UPGRADE_REQUIRED" end
            local id, err = Store.resolve(house)
            if not id then return nil, err end
            local counts, why, unsupported = Transfer.craftSimpleCounts(id, fullTypes)
            return counts, why, unsupported, id
        end
    end
    return nil, "NOT_IN_CLAIM"
end

local function record(p,args,permission)
    local house,container,err=identify(p,args)
    if not house then return nil,nil,nil,err end
    if not can(p,house,permission) then return nil,nil,nil,"ACCESS_DENIED" end
    local levels=SafeStore.setting(SafeCore.keyForSafehouse(house)).upgrades
    if not levels.storageEnabled then return nil,nil,nil,"STORAGE_NOT_ACTIVE" end
    if args.targetKind=="vehicle" and not levels.vehicleAccessEnabled then
        return nil,nil,nil,"VEHICLE_UPGRADE_REQUIRED"
    end
    local id,why=Store.resolve(house)
    if not id then return nil,nil,nil,why end
    return {capacity=Upgrades.capacity(levels.capacityLevel),
        upgrades=levels.capacityLevel},container,id
end
local function snapshotPage(p,args)
    local house=select(1,identify(p,args))
    local query={}
    for k,v in pairs(args) do query[k]=v end
    query._v2CanWithdraw=house and can(p,house,"Withdraw") or false
    query._v2CanDeposit=house and can(p,house,"Deposit") or false
    local ok,err=pcall(Transfer.catalogPage,p,query,record)
    if not ok then
        Audit.write(p,"?","0","CATALOG","FAILED",{},tostring(err))
        return fail(p,"SQL_CATALOG_INTERNAL_ERROR",nil,args.requestId)
    end
end
-- Phase preparatoire : delai serveur personnalise selon le niveau du claim.
-- La session est liee au joueur/coordonnees et expire rapidement.
local pending={}
local function perform(p,args)
    local op=tostring(args.operation or "")
    local token=tonumber(args.token)
    if not token or token<1 or token~=math.floor(token) then
        return fail(p,"INVALID_TRANSFER_TOKEN")
    end
    local key=tostring(p:getUsername())
    if args.phase=="cancel" then
        -- No target/claim validation here: cancellation must work AFTER moving.
        local s=pending[key]
        if s and s.player==p and s.token==token then pending[key]=nil end
        return
    end
    if op~="deposit" and op~="withdraw" then return fail(p,"INVALID_OPERATION",token) end
    if args.phase~="start" and args.phase~="finish" then
        return fail(p,"INVALID_TRANSFER_PHASE",token)
    end
    local s=pending[key]
    if args.phase=="finish" then
        if not s or s.player~=p or s.token~=token or s.op~=op
            or s.x~=args.x or s.y~=args.y or s.z~=args.z
            or s.objectIndex~=args.objectIndex
            or s.targetKind~=args.targetKind or s.vehicleId~=args.vehicleId
            or s.partId~=args.partId then return fail(p,"SESSION_INVALID",token) end
        -- Server-side movement protection: a spoofed or delayed finish cannot
        -- bypass the client's vanilla stopOnWalk cancellation.
        local dx,dy=p:getX()-s.startX,p:getY()-s.startY
        if dx*dx+dy*dy>0.09 or math.floor(p:getZ())~=s.startZ then
            pending[key]=nil
            return fail(p,"TRANSFER_MOVED",token)
        end
        -- Consume the matching request before further validation.
        -- Failed transfers must not block a retry for another 30 seconds.
        pending[key]=nil
    end
    local house,container,err,vehicle=identify(p,args)
    if err then return fail(p,err,token) end
    -- The vehicle cannot change position during a timed operation.
    if args.phase=="finish" and vehicle and s.vehicleX
        and (math.abs(vehicle:getX()-s.vehicleX)>0.1
            or math.abs(vehicle:getY()-s.vehicleY)>0.1
            or math.floor(vehicle:getZ())~=s.vehicleZ) then
        return fail(p,"VEHICLE_MOVED",token)
    end
    if not can(p,house,op=="deposit" and "Deposit" or "Withdraw") then
        return fail(p,"ACCESS_DENIED",token)
    end
    local settings=SafeStore.setting(SafeCore.keyForSafehouse(house))
    local levels=settings.upgrades
    if not levels.storageEnabled then return fail(p,"STORAGE_NOT_ACTIVE",token) end
    if args.targetKind=="vehicle" and not levels.vehicleAccessEnabled then
        return fail(p,"VEHICLE_UPGRADE_REQUIRED",token)
    end
    local seconds=Upgrades.transferSeconds(levels.speedLevel)
    if args.phase=="start" then
        local stamp=os.time()
        local existing=pending[key]
        if existing and existing.player==p and stamp-existing.at<(existing.timeout or 30) then
            return fail(p,"TRANSFER_ALREADY_PENDING",token)
        end
        local plan
        if op=="deposit" then
            local id,why=Store.resolve(house)
            if not id then return fail(p,why,token) end
            local ok,prepared,reason,itemType=pcall(Transfer.prepareDeposit,
                container,args.items,id,Upgrades.capacity(levels.capacityLevel),args.allowSellable)
            if not ok then
                Audit.write(p,id,token,"DEPOSIT","FAILED",{},tostring(prepared))
                return fail(p,"SQL_TRANSFER_INTERNAL_ERROR",token)
            end
            if not prepared then
                Audit.write(p,id,token,"DEPOSIT","REFUSED",
                    itemType and {{fullType=itemType,quantity=1}} or {},reason)
                return fail(p,reason,token,nil,itemType)
            end
            plan=prepared
        end
        pending[key]={at=stamp,player=p,op=op,token=token,x=args.x,y=args.y,z=args.z,
            objectIndex=args.objectIndex,targetKind=args.targetKind,
            vehicleId=args.vehicleId,partId=args.partId,
            vehicleX=vehicle and vehicle:getX(),vehicleY=vehicle and vehicle:getY(),
            vehicleZ=vehicle and math.floor(vehicle:getZ()),
            startX=p:getX(),startY=p:getY(),
            startZ=math.floor(p:getZ()),seconds=seconds,timeout=math.max(30,seconds+20),
            depositItems=plan and plan.requests,depositRequested=plan and plan.requested,
            depositSkipCode=plan and plan.skipCode,autoPack=args.autoPack~=false,allowSellable=args.allowSellable~=false}
        respond(p,"started",{seconds=seconds,operation=op,token=token,
            accepted=plan and #plan.requests,skipped=plan and plan.skipped,
            skipCode=plan and plan.skipCode})
        return
    end
    local elapsed=os.time()-s.at
    if elapsed<(s.seconds or C.TRANSFER_SECONDS) then
        return fail(p,"TOO_EARLY",token)
    end
    if elapsed>(s.timeout or 30) then
        pending[key]=nil
        return fail(p,"TRANSFER_EXPIRED",token)
    end
    -- Session is bound to the exact player object, not only the username.
    pending[key]=nil
    if op=="deposit" then
        args.items=s.depositItems
        args.depositRequested=s.depositRequested
        args.depositSkipCode=s.depositSkipCode
        args.autoPack=s.autoPack
        args.allowSellable=s.allowSellable
    end
    local ok,why=pcall(Transfer.perform,p,args,op,record)
    if not ok then
        Audit.write(p,"?",token,string.upper(op),"FAILED",{},tostring(why))
        return fail(p,"SQL_TRANSFER_INTERNAL_ERROR",token)
    end
end
Events.OnClientCommand.Add(function(module,command,player,args)
    if module~=C.MODULE or not player then return end
    args=type(args)=="table" and args or {}
    if command=="page" then snapshotPage(player,args)
    elseif command=="transfer" then perform(player,args)
    elseif command=="details" then
        local ok,err=pcall(Transfer.detailsPage,player,args,record)
        if not ok then
            Audit.write(player,"?","0","DETAILS","FAILED",{},tostring(err))
            respond(player,"details",{requestId=args.requestId,items={}})
        end
    end
end)
-- One-time, resumable migration of historical COMPLETE metadata. At most
-- four items per second, detached automatically when no rows remain.
-- Runs only while there are old entries: no permanent per-tick scan.
local groupBackfillLast=0
local function backfillGroupsOnTick()
    local stamp=os.time()
    if stamp<=groupBackfillLast then return end
    groupBackfillLast=stamp
    if type(KavalashStorageR18BackfillGroups)~="function" then
        Events.OnTick.Remove(backfillGroupsOnTick)
        print("[Kavalash_Storage] R18 group backfill unavailable (old JAR).")
        return
    end
    local ok,count=pcall(KavalashStorageR18BackfillGroups,4)
    if not ok then
        Events.OnTick.Remove(backfillGroupsOnTick)
        print("[Kavalash_Storage] R18 group backfill failed; existing items remain safe.")
    elseif count==-1 then
        Events.OnTick.Remove(backfillGroupsOnTick)
    end
end
Events.OnTick.Add(backfillGroupsOnTick)

return Server

