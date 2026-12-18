-- Production V1: world-container <-> persistent SQLite transfers.
if not isServer or not isServer() then return {} end

local C = require("Kavalash_Storage/Config")
local Policy = require("Kavalash_Storage/V2Policy")
local Weight = require("Kavalash_Storage/V2Weight")
local Audit = require("Kavalash_Storage/TransferAudit")
local Catalog = require("Kavalash_Storage/Catalog")
local Overrides = require("Kavalash_Storage/Overrides")
local Blacklist = require("Kavalash_Storage/Blacklist")
local Transfer = {}

local function respond(player, code, token, count, err, itemType, skipped, skipCode)
    sendServerCommand(player,C.MODULE,err and "error" or "result", {
        code=code, token=token, count=count or 0, itemType=itemType,
        skipped=skipped, skipCode=skipCode
    })
end
local function log(player, id, token, op, outcome, entries, reason)
    Audit.write(player,id,token,op,outcome,entries,reason)
end
local function refused(player,id,args,op,code,items,itemType)
    log(player,id,args.token,op,"REFUSED",items,code)
    -- Exact validation type wins; for an unambiguous one-item server
    -- summary (e.g. destination is full), use its authoritative FullType.
    if not itemType and type(items)=="table" and #items==1 then
        itemType=items[1].fullType
    end
    respond(player,code,args.token,0,true,itemType)
    return false
end
local function checkReady()
    -- These Java globals come from the R8 JAR, not the new R9 Lua menu.
    -- Preserve exact names and Lua types in the server log to distinguish
    -- a missing/old JAR from a missing JVM database path.
    local missing={}
    local methods={
        {"Ready",KavalashStorageR8Ready},
        {"Deposit",KavalashStorageR8Deposit},
        {"Withdraw",KavalashStorageR8Withdraw},
        {"Lookup",KavalashStorageR8Lookup},
    }
    for _,entry in ipairs(methods) do
        if type(entry[2])~="function" then
            missing[#missing+1]=entry[1].."="..type(entry[2])
        end
    end
    if #missing>0 then
        local reason="R8_BRIDGE_MISSING:"..table.concat(missing,",")
        print("[Kavalash_Storage] "..reason)
        return reason
    end
    local ok,status=pcall(KavalashStorageR8Ready)
    if not ok then
        return "R8_READY_CALL_FAILED:"..tostring(status)
    end
    if type(status)~="string" or status:sub(1,14)~="READY:PROD_V1:" then
        return "R8_NOT_CONFIGURED:"..tostring(status)
    end
    if Overrides.enabled() then
        if type(KavalashStorageR16OverridesReady)~="function" then
            return "R16_JAR_UPDATE_REQUIRED"
        end
        local okVersion,version=pcall(KavalashStorageR16OverridesReady)
        if not okVersion or version~="R16_FROZEN_CATALOG_OVERRIDES" then
            return "R16_JAR_UPDATE_REQUIRED"
        end
    end
    return nil
end
local function fullType(item)
    return tostring(item:getFullType() or "")
end

-- Search labels are persisted in SQLite. Resolve them on the French server
-- at deposit time, not from the client's language-dependent UI.
-- Cache per FullType: transfers can contain hundreds of identical stack items.
local translatedLabels = {}
local function translatedLabel(typ)
    if translatedLabels[typ] ~= nil then
        return translatedLabels[typ] or nil
    end
    local name = nil
    if type(getItemNameFromFullType) == "function" then
        local ok, value = pcall(getItemNameFromFullType, typ)
        local rawType = typ:match("%.([^%.]+)$") or typ
        if ok and type(value) == "string" and value ~= ""
            and value ~= typ and value ~= rawType and #value <= 512 then
            name = value
        end
    end
    translatedLabels[typ] = name or false
    return name
end
local function normalizedMode(item)
    local mode=Policy.classify(item)
    if not mode or mode.mode=="REFUSED" then
        return nil,mode and mode.reason or "REFUSED"
    end
    return mode
end
local function makeId(id)
    -- Storage IDs come from the server's safehouse property resolution.
    if not tostring(id):match("^[A-Za-z0-9_-]+$") then return nil end
    return tostring(id)
end
-- Read-only primitive for the experimental craft integration. Only current
-- SIMPLE classification is accepted; CHARGES and COMPLETE need separate
-- native input compatibility checks. No transfer or inventory mutation.
function Transfer.craftSimpleCounts(id, fullTypes)
    if not makeId(id) or type(fullTypes) ~= "table" or #fullTypes < 1
        or #fullTypes > C.MAX_BATCH then return nil, "INVALID_REQUEST" end
    local why = checkReady()
    if why then return nil, why end
    if type(instanceItem) ~= "function" then return nil, "R8_INSTANCE_UNAVAILABLE" end
    local counts, unsupported = {}, {}
    for _, typ in ipairs(fullTypes) do
        if type(typ) ~= "string" or #typ > 256 or not typ:match("^[A-Za-z0-9_.%-]+$") then
            return nil, "INVALID_ITEM_TYPE"
        end
        if counts[typ] == nil and not unsupported[typ] then
            local item = instanceItem(typ)
            local policy = item and normalizedMode(item)
            if not policy or policy.mode ~= "SIMPLE"
                or (policy.canonicalType and policy.canonicalType ~= typ) then
                unsupported[typ] = true
            else
                local ok, response = pcall(KavalashStorageR8Lookup, id, "SIMPLE", typ)
                local amount, maxUses
                if ok and type(response) == "string" then
                    amount, maxUses = response:match("^OK:(%d+):(%d+)$")
                end
                amount, maxUses = tonumber(amount), tonumber(maxUses)
                if amount == nil or (amount > 0 and maxUses ~= 1) then
                    return nil, "R8_CRAFT_LOOKUP_FAILED"
                end
                counts[typ] = amount
            end
        end
    end
    return counts, nil, unsupported
end

-- Deposit-only refusal rules. Do not apply these to withdrawal previews.
local function depositRefusal(item)
    if Blacklist[fullType(item)] then return "BLACKLISTED" end
    if item:getCurrentAmmoCount()>0 and Catalog.isFirearmMagazine(item) then
        return "MAGAZINE_NOT_EMPTY"
    end
    return nil
end

-- Per-transfer numeric bounds differ from the physical-item ceiling.
local function stackUnitLimit(mode)
    return mode=="CHARGES" and C.MAX_CHARGE_TRANSFER_UNITS or 100000
end

local function makeMetadata(item,mode)
    local storedType=mode.canonicalType or fullType(item)
    local label=translatedLabel(storedType) or tostring(item:getDisplayName() or storedType)
    local category=Overrides.category(fullType(item)) or Catalog.depositCategory(item)
    local weight=Weight.of(item)
    if mode.canonicalType then
        -- The original inventory item stays unchanged until SQL commits.
        -- All variants share a single vanilla type, category and base weight.
        category="ksh|materials|jewelry"
        local manager=getScriptManager and getScriptManager() or nil
        local script=manager and manager:FindItem(storedType) or nil
        if script then
            local standard=tonumber(script:getActualWeight())
            if standard and standard>0 and standard<math.huge then
                weight=standard
            end
        end
    end
    if label=="" then label=storedType end
    if category=="" then category="misc" end
    return {mode=mode.mode,fullType=storedType,label=label,
        category=category,weight=weight,
        maxUses=mode.mode=="CHARGES" and mode.maxUses or 1,
        units=mode.mode=="CHARGES" and mode.charges or 1}
end
-- Reuse the deployed catalog bridge for its authoritative physicalCount.
-- One bounded page per phase, no Lua catalog conversion or native snapshots.
local function storageCount(id,capacity)
    if type(KavalashStorageR11CatalogPage)~="function" then
        return nil,"R11_BRIDGE_NOT_LOADED"
    end
    local ok,page
    if type(KavalashStorageR11FiltersReady)=="function" then
        ok,page=pcall(KavalashStorageR11CatalogPage,id,capacity,"","all","","name",false,1,0,{},{})
    else
        ok,page=pcall(KavalashStorageR11CatalogPage,id,capacity,"","all","name",false,1,0,{})
    end
    local count=ok and page and tonumber(page.physicalCount)
    if not count or count<0 or count~=math.floor(count) then
        return nil,"R11_SQL_CATALOG_FAILED"
    end
    return count
end

-- Greedy admission in native container order. No reservation or mutation.
-- Match SQLite physicalCount: SIMPLE and COMPLETE cost one slot; CHARGES
-- cost only the increase in ceil(total units / maxUses).
local function prepareDeposit(container,requests,id,capacity,allowSellable)
    if type(requests)~="table" or #requests<1 or #requests>C.MAX_DEPOSIT_ITEMS then
        return nil,"R15_DEPOSIT_SELECTION_LIMIT"
    end
    local wanted,count={},0
    for _,request in ipairs(requests) do
        local key=type(request)=="table" and tonumber(request.id) or nil
        if not key or key<1 or key~=math.floor(key)
            or tonumber(request.quantity)~=1 or wanted[tostring(key)] then
            return nil,"R8_INVALID_ITEM_ID"
        end
        wanted[tostring(key)]=true
        count=count+1
    end
    local used,err=storageCount(id,capacity)
    if used==nil then return nil,err end
    local plan={selected={},requests={},sql={},completeItems={},summary={},
        overrides={},customized=false,localizedComplete=false,requested=count}
    local sqlByKey,chargeStock={},{}
    local stackItems=0
    -- Same live ATM catalogue as the Sellable browse theme. Only consult it
    -- when the player explicitly excludes sellable objects.
    local economy=allowSellable==false and require("Kavalash_Economy/Config") or nil
    local function skip(code,typ)
        -- Prioritize capacity feedback when several different causes occur.
        if not plan.skipCode or code=="STORAGE_FULL" then
            plan.skipCode=code
            plan.skipType=typ
        end
    end
    local items=container:getItems()
    for i=0,items:size()-1 do
        local item=items:get(i)
        local itemId=item:getID()
        local key=tostring(itemId)
        if wanted[key] then
            wanted[key]=nil
            local typ=fullType(item)
            local mode,reason
            if economy and (economy.getResaleBasePrice(typ) or 0)>0 then
                reason="DEPOSIT_FILTERED"
            else
                local refusal=depositRefusal(item)
                if refusal then
                    reason="R8_ITEM_REFUSED:"..refusal
                else
                    local modeError
                    mode,modeError=normalizedMode(item)
                    if not mode then reason="R8_ITEM_REFUSED:"..tostring(modeError) end
                end
            end
            local metadata,existing,sqlKey,stock,delta
            delta=1
            if not reason and mode.mode=="COMPLETE" then
                if #plan.completeItems>=C.MAX_BATCH then reason="R15_COMPLETE_BATCH_LIMIT" end
            elseif not reason then
                if stackItems>=C.MAX_STACK_ITEMS then
                    reason="R15_STACK_BATCH_LIMIT"
                else
                    metadata=makeMetadata(item,mode)
                    sqlKey=metadata.mode.."\0"..metadata.fullType
                    existing=sqlByKey[sqlKey]
                    if existing and existing.maxUses~=metadata.maxUses then
                        reason="R15_INCONSISTENT_MAX_USES"
                    elseif existing and existing.units+metadata.units>stackUnitLimit(metadata.mode) then
                        reason="R15_STACK_UNITS_LIMIT"
                    elseif not existing and #plan.sql>=C.MAX_BATCH then
                        reason="R15_SQL_BATCH_LIMIT"
                    end
                    if not reason and metadata.mode=="CHARGES" then
                        stock=chargeStock[sqlKey]
                        if not stock then
                            local ok,lookup=pcall(KavalashStorageR8Lookup,id,"CHARGES",metadata.fullType)
                            local units,max
                            if ok and type(lookup)=="string" then
                                units,max=lookup:match("^OK:(%d+):(%d+)$")
                            end
                            units,max=tonumber(units),tonumber(max)
                            if not units or not max then
                                return nil,"R8_SQL_LOOKUP:"..tostring(lookup)
                            end
                            stock={units=units,max=max}
                            chargeStock[sqlKey]=stock
                        end
                        if stock.units>0 and stock.max~=metadata.maxUses then
                            reason="R15_INCONSISTENT_MAX_USES"
                        else
                            delta=math.ceil((stock.units+metadata.units)/metadata.maxUses)
                                -math.ceil(stock.units/metadata.maxUses)
                        end
                    end
                end
            end
            if not reason and used+delta>capacity then reason="STORAGE_FULL" end
            if reason then
                skip(reason,typ)
            else
                used=used+delta
                if mode.mode=="COMPLETE" then
                    plan.completeItems[#plan.completeItems+1]=item
                    local translated=translatedLabel(typ)
                    if translated then
                        plan.overrides["ksh-label:"..typ]=translated
                        plan.customized=true
                        plan.localizedComplete=true
                    end
                    local forced=Overrides.category(typ) or Catalog.vehicleCategory(item)
                    if forced then
                        plan.overrides[typ]=forced
                        plan.customized=true
                    end
                    plan.summary[#plan.summary+1]={fullType=typ,quantity=1,mode="COMPLETE"}
                else
                    stackItems=stackItems+1
                    if stock then stock.units=stock.units+metadata.units;stock.max=metadata.maxUses end
                    if existing then
                        existing.units=existing.units+metadata.units
                    else
                        sqlByKey[sqlKey]=metadata
                        plan.sql[#plan.sql+1]=metadata
                    end
                    plan.summary[#plan.summary+1]={fullType=metadata.fullType,
                        quantity=metadata.units,objects=1,mode=metadata.mode}
                end
                plan.selected[#plan.selected+1]=item
                plan.requests[#plan.requests+1]={id=itemId,quantity=1}
            end
        end
    end
    for _ in pairs(wanted) do skip("R8_ITEM_NOT_FOUND");break end
    plan.skipped=count-#plan.selected
    if #plan.selected==0 then
        return nil,plan.skipCode or "R8_ITEM_NOT_FOUND",plan.skipType
    end
    return plan
end

-- Start preflight is read-only with respect to stock and world items.
-- Return only accepted IDs, never trust a replacement list at finish.
function Transfer.prepareDeposit(container,requests,rawId,capacity,allowSellable)
    local id=makeId(rawId)
    if not id then return nil,"R8_BAD_STORAGE_ID" end
    local ready=checkReady()
    if ready then return nil,ready end
    return prepareDeposit(container,requests,id,capacity,allowSellable)
end

-- Initial allowlist from the audited Google Sheet. Only lossless, ingredient-free
-- SIMPLE conversions. Never debit existing SQLite rows through a separate call.
local autoPackRules = {
    {"Base.AlcoholBandage", "OCP.AlcoholBandageBox", 12},
    {"Base.AlcoholedCottonBalls", "OCP.AlcoholedCottonBallsBox", 12},
    {"Base.AlcoholWipes", "OCP.AlcoholWipesBox", 12},
    {"Base.Aluminum", "OCP.AluminumBox", 12},
    {"Base.AluminumFragments", "OCP.AluminumFragmentsBox", 12},
    {"Base.AluminumScrap", "OCP.AluminumScrapBox", 6},
    {"Base.Amplifier", "OCP.AmplifierBox", 12},
    {"Base.BakingSoda", "OCP.BakingSodaBox", 6},
    {"Base.BrassScrap", "OCP.BrassScrapBox", 6},
    {"Base.BrokenGlass", "OCP.BrokenGlassBox", 6},
    {"Base.Buckle", "OCP.BuckleBox", 12},
    {"Base.ButterKnife", "OCP.ButterKnifeBox", 12},
    {"Base.Button", "OCP.ButtonBox", 12},
    {"Base.CharcoalCrafted", "OCP.CharcoalCraftedBox", 6},
    {"Base.CircularSawblade", "OCP.CircularSawbladeBox", 6},
    {"Base.CopperScrap", "OCP.CopperScrapBox", 6},
    {"Base.DentalFloss", "OCP.DentalFlossBox", 12},
    {"Base.Doorknob", "OCP.DoorknobBox", 6},
    {"Base.ElectricWire", "OCP.ElectricWireBox", 12},
    {"Base.ElectronicsScrap", "OCP.ElectronicsScrapBox", 12},
    {"Base.Epoxy", "OCP.EpoxyBox", 12},
    {"Base.FiberglassTape", "OCP.FiberglassTapeBox", 6},
    {"Base.FishingLine", "OCP.FishingLineBox", 6},
    {"Base.Fork", "OCP.ForkBox", 12},
    {"Base.Glue", "OCP.GlueBox", 12},
    {"Base.GoldScrap", "OCP.GoldScrapBox", 12},
    {"Base.Hairgel", "OCP.HairgelBox", 6},
    {"Base.Hairspray2", "OCP.Hairspray2Box", 6},
    {"Base.Hinge", "OCP.HingeBox", 12},
    {"Base.IronBand", "OCP.IronBandBox", 6},
    {"Base.IronBandSmall", "OCP.IronBandSmallBox", 6},
    {"Base.IronBarHalf", "OCP.IronBarHalfBox", 6},
    {"Base.IronBarQuarter", "OCP.IronBarQuarterBox", 6},
    {"Base.IronBlock", "OCP.IronBlockBox", 6},
    {"Base.IronChunk", "OCP.IronChunkBox", 6},
    {"Base.IronPiece", "OCP.IronPieceBox", 12},
    {"Base.IronScrap", "OCP.IronScrapBox", 6},
    {"Base.JarLid", "OCP.JarLidBox", 12},
    {"Base.JigLure", "OCP.JigLureBox", 12},
    {"Base.LighterBBQ", "OCP.LighterBBQBox", 6},
    {"Base.LighterDisposable", "OCP.LighterDisposableBox", 12},
    {"Base.MakeupEyeshadow", "OCP.MakeupEyeshadowBox", 6},
    {"Base.MakeupFoundation", "OCP.MakeupFoundationBox", 6},
    {"Base.Matches", "OCP.MatchesBox", 12},
    {"Base.MinnowLure", "OCP.MinnowLureBox", 12},
    {"Base.MotionSensor", "OCP.MotionSensorBox", 12},
    {"Base.NutsBolts", "OCP.NutsBoltsBox", 12},
    {"Base.Pager", "OCP.PagerBox", 12},
    {"Base.Pillow", "OCP.PillowBox", 6},
    {"Base.Pills", "OCP.PillsBox", 12},
    {"Base.PillsAntiDep", "OCP.PillsAntiDepBox", 12},
    {"Base.PillsBeta", "OCP.PillsBetaBox", 12},
    {"Base.PillsSleepingTablets", "OCP.PillsSleepingTabletsBox", 12},
    {"Base.PillsVitamins", "OCP.PillsVitaminsBox", 12},
    {"Base.PremiumFishingLine", "OCP.PremiumFishingLineBox", 12},
    {"Base.RadioReceiver", "OCP.RadioReceiverBox", 12},
    {"Base.RadioTransmitter", "OCP.RadioTransmitterBox", 12},
    {"Base.RakeHead", "OCP.RakeHeadBox", 6},
    {"Base.Receiver", "OCP.ReceiverBox", 12},
    {"Base.Remote", "OCP.RemoteBox", 12},
    {"Base.ScrapMetal", "OCP.ScrapMetalBox", 6},
    {"Base.SilverScrap", "OCP.SilverScrapBox", 12},
    {"Base.SmallAnimalBone", "OCP.SmallAnimalBoneBox", 12},
    {"Base.SmallHandle", "OCP.SmallHandleBox", 12},
    {"Base.Soap2", "OCP.Soap2Box", 12},
    {"Base.Sparklers", "OCP.SparklersBox", 12},
    {"Base.Splinters", "OCP.SplintersBox", 12},
    {"Base.Sponge", "OCP.SpongeBox", 12},
    {"Base.Spoon", "OCP.SpoonBox", 12},
    {"Base.SteelBarHalf", "OCP.SteelBarHalfBox", 6},
    {"Base.SteelBarQuarter", "OCP.SteelBarQuarterBox", 6},
    {"Base.SteelBlock", "OCP.SteelBlockBox", 6},
    {"Base.SteelChunk", "OCP.SteelChunkBox", 6},
    {"Base.SteelPiece", "OCP.SteelPieceBox", 12},
    {"Base.SteelScrap", "OCP.SteelScrapBox", 6},
    {"Base.Tarp", "OCP.TarpBox", 6},
    {"Base.Thread_Aramid", "OCP.Thread_AramidBox", 12},
    {"Base.Thread_Sinew", "OCP.Thread_SinewBox", 12},
    {"Base.Timer", "OCP.TimerBox", 12},
    {"Base.TimerCrafted", "OCP.TimerCraftedBox", 12},
    {"Base.TissueBox", "OCP.TissueCarton", 6},
    {"Base.ToiletPaper", "OCP.ToiletPaperBox", 6},
    {"Base.Toothbrush", "OCP.ToothbrushBox", 12},
    {"Base.TriggerCrafted", "OCP.TriggerCraftedBox", 12},
    {"Base.Twine", "OCP.TwineBox", 12},
    {"Base.UnusableWood", "OCP.UnusableWoodBox", 6},
    {"Base.Vinegar_Jug", "OCP.VinegarJugBox", 6},
    {"Base.WeldingRods", "OCP.WeldingRodsBox", 6},
    {"Base.Whetstone", "OCP.WhetstoneBox", 12},
    {"Base.Woodglue", "OCP.WoodglueBox", 6},
    {"Base.Yeast", "OCP.YeastBox", 12},
    {"Base.Zipties", "OCP.ZiptiesBox", 12},
    {"OCP.LighterBox", "OCP.LighterCarton", 6},
    {"Base.Antibiotics", "Base.AntibioticsBox", 12},
    {"Base.Bandage", "Base.BandageBox", 12},
    {"Base.Battery", "Base.BatteryBox", 12},
    {"Base.Candle", "Base.CandleBox", 6},
    {"Base.CapGunCap", "Base.CapGunCapBox", 100},
    {"Base.Coldpack", "Base.ColdpackBox", 6},
    {"Base.CottonBalls", "Base.CottonBallsBox", 12},
    {"Base.DuctTape", "Base.DuctTapeBox", 12},
    {"Base.FishingHook", "Base.FishingHookBox", 10},
    {"Base.LightBulb", "Base.LightBulbBox", 6},
    {"Base.Nails", "Base.NailsBox", 100},
    {"Base.Paperclip", "Base.PaperclipBox", 40},
    {"Base.Scotchtape", "Base.AdhesiveTapeBox", 12},
    {"Base.Screws", "Base.ScrewsBox", 100},
    {"Base.SutureNeedle", "Base.SutureNeedleBox", 12},
    {"Base.Bullets9mm", "Base.Bullets9mmBox", 50},
    {"Base.Bullets45", "Base.Bullets45Box", 50},
    {"Base.Bullets38", "Base.Bullets38Box", 50},
    {"Base.Bullets357", "Base.Bullets357Box", 50},
    {"Base.Bullets44", "Base.Bullets44Box", 20},
    {"Base.308", "Base.308Box", 20},
    {"Base.556", "Base.556Box", 20},
    {"Base.3030", "Base.3030Box", 20},
    {"Base.ShotgunShells", "Base.ShotgunShellsBox", 25},
    {"Base.CigarettePack", "Base.CigaretteCarton", 10},
    {"Base.Rope", "Base.RopeStack", 12},
    {"Base.AdhesiveTapeBox", "OCP.AdhesiveTapeCarton", 6},
    {"OCP.AluminumBox", "OCP.AluminumCarton", 12},
    {"OCP.AluminumFragmentsBox", "OCP.AluminumFragmentsCarton", 6},
    {"OCP.AluminumScrapBox", "OCP.AluminumScrapCarton", 6},
    {"OCP.AmplifierBox", "OCP.AmplifierCarton", 6},
    {"OCP.BakingSodaBox", "OCP.BakingSodaCarton", 6},
    {"Base.BatteryBox", "OCP.BatteryCarton", 12},
    {"OCP.BrassScrapBox", "OCP.BrassScrapCarton", 6},
    {"OCP.BrokenGlassBox", "OCP.BrokenGlassCarton", 6},
    {"OCP.BuckleBox", "OCP.BuckleCarton", 12},
    {"OCP.ButterKnifeBox", "OCP.ButterKnifeCarton", 6},
    {"OCP.ButtonBox", "OCP.ButtonCarton", 12},
    {"Base.CandleBox", "OCP.CandleCarton", 12},
    {"OCP.CopperScrapBox", "OCP.CopperScrapCarton", 6},
    {"OCP.DentalFlossBox", "OCP.DentalFlossCarton", 6},
    {"Base.DuctTapeBox", "OCP.DuctTapeCarton", 6},
    {"OCP.ElectricWireBox", "OCP.ElectricWireCarton", 12},
    {"OCP.ElectronicsScrapBox", "OCP.ElectronicsScrapCarton", 12},
    {"OCP.EpoxyBox", "OCP.EpoxyCarton", 6},
    {"OCP.FiberglassTapeBox", "OCP.FiberglassTapeCarton", 6},
    {"Base.FishingHookBox", "OCP.FishingHookCarton", 12},
    {"OCP.FishingLineBox", "OCP.FishingLineCarton", 6},
    {"OCP.ForkBox", "OCP.ForkCarton", 6},
    {"OCP.GlueBox", "OCP.GlueCarton", 6},
    {"OCP.GoldScrapBox", "OCP.GoldScrapCarton", 12},
    {"OCP.HairgelBox", "OCP.HairgelCarton", 6},
    {"OCP.Hairspray2Box", "OCP.Hairspray2Carton", 6},
    {"OCP.HingeBox", "OCP.HingeCarton", 6},
    {"OCP.IronBandSmallBox", "OCP.IronBandSmallCarton", 6},
    {"OCP.IronBarQuarterBox", "OCP.IronBarQuarterCarton", 6},
    {"OCP.IronChunkBox", "OCP.IronChunkCarton", 6},
    {"OCP.IronPieceBox", "OCP.IronPieceCarton", 12},
    {"OCP.IronScrapBox", "OCP.IronScrapCarton", 6},
    {"Base.LightBulbBox", "OCP.LightBulbCarton", 12},
    {"OCP.LighterBBQBox", "OCP.LighterBBQCarton", 6},
    {"OCP.LighterDisposableBox", "OCP.LighterDisposableCarton", 6},
    {"OCP.MakeupEyeshadowBox", "OCP.MakeupEyeshadowCarton", 6},
    {"OCP.MakeupFoundationBox", "OCP.MakeupFoundationCarton", 6},
    {"OCP.MatchesBox", "OCP.MatchesCarton", 6},
    {"OCP.MotionSensorBox", "OCP.MotionSensorCarton", 6},
    {"OCP.NutsBoltsBox", "OCP.NutsBoltsCarton", 12},
    {"Base.PaperclipBox", "OCP.PaperclipCarton", 12},
    {"OCP.PremiumFishingLineBox", "OCP.PremiumFishingLineCarton", 6},
    {"OCP.RadioReceiverBox", "OCP.RadioReceiverCarton", 12},
    {"OCP.RadioTransmitterBox", "OCP.RadioTransmitterCarton", 12},
    {"OCP.RakeHeadBox", "OCP.RakeHeadCarton", 6},
    {"OCP.ReceiverBox", "OCP.ReceiverCarton", 12},
    {"OCP.RemoteBox", "OCP.RemoteCarton", 6},
    {"OCP.ScrapMetalBox", "OCP.ScrapMetalCarton", 6},
    {"OCP.SilverScrapBox", "OCP.SilverScrapCarton", 12},
    {"OCP.SmallAnimalBoneBox", "OCP.SmallAnimalBoneCarton", 6},
    {"OCP.SmallHandleBox", "OCP.SmallHandleCarton", 6},
    {"OCP.Soap2Box", "OCP.Soap2Carton", 12},
    {"OCP.SplintersBox", "OCP.SplintersCarton", 12},
    {"OCP.SpoonBox", "OCP.SpoonCarton", 6},
    {"OCP.SteelBarQuarterBox", "OCP.SteelBarQuarterCarton", 6},
    {"OCP.SteelChunkBox", "OCP.SteelChunkCarton", 6},
    {"OCP.SteelPieceBox", "OCP.SteelPieceCarton", 12},
    {"OCP.SteelScrapBox", "OCP.SteelScrapCarton", 6},
    {"OCP.Thread_AramidBox", "OCP.Thread_AramidCarton", 12},
    {"OCP.Thread_SinewBox", "OCP.Thread_SinewCarton", 12},
    {"OCP.TimerBox", "OCP.TimerCarton", 6},
    {"OCP.TimerCraftedBox", "OCP.TimerCraftedCarton", 6},
    {"OCP.ToiletPaperBox", "OCP.ToiletPaperCarton", 6},
    {"OCP.ToothbrushBox", "OCP.ToothbrushCarton", 12},
    {"OCP.TwineBox", "OCP.TwineCarton", 6},
    {"OCP.UnusableWoodBox", "OCP.UnusableWoodCarton", 6},
    {"OCP.WhetstoneBox", "OCP.WhetstoneCarton", 6},
    {"OCP.WoodglueBox", "OCP.WoodglueCarton", 6},
    {"OCP.ZiptiesBox", "OCP.ZiptiesCarton", 12},
    {"Base.NailsBox", "Base.NailsCarton", 12},
    {"Base.ScrewsBox", "Base.ScrewsCarton", 12},
    {"Base.Bullets9mmBox", "Base.Bullets9mmCarton", 12},
    {"Base.Bullets45Box", "Base.Bullets45Carton", 12},
    {"Base.Bullets38Box", "Base.Bullets38Carton", 12},
    {"Base.Bullets357Box", "Base.Bullets357Carton", 12},
    {"Base.Bullets44Box", "Base.Bullets44Carton", 12},
    {"Base.308Box", "Base.308Carton", 12},
    {"Base.556Box", "Base.556Carton", 12},
    {"Base.3030Box", "Base.3030Carton", 12},
    {"Base.ShotgunShellsBox", "Base.ShotgunShellsCarton", 12},
}

local function packDepositRows(rows, selected)
    -- Do not pack a family containing customized or damaged incoming items.
    local blocked = {}
    for _, item in ipairs(selected) do
        local typ = fullType(item)
        if item:getCondition() < item:getConditionMax()
            or item:isCustomName() or item:isCustomColor()
            or item:isCustomWeight() or item:hasModData() then
            blocked[typ] = true
        end
    end
    local byType = {}
    for _, row in ipairs(rows) do
        if row.mode == "SIMPLE" and row.maxUses == 1 then
            byType[row.fullType] = row
        end
    end
    for _, rule in ipairs(autoPackRules) do
        local source, target, ratio = rule[1], rule[2], rule[3]
        local input, output = byType[source], byType[target]
        if input and input.units >= ratio and not blocked[source]
            and not blocked[target] and not Blacklist[target] then
            local amount = math.floor(input.units / ratio)
            if not output and type(instanceItem) == "function" then
                local ok, item = pcall(instanceItem, target)
                if ok and item and fullType(item) == target and not depositRefusal(item) then
                    local mode = normalizedMode(item)
                    if mode and mode.mode == "SIMPLE" and not mode.canonicalType then
                        output = makeMetadata(item, mode)
                        output.units = 0
                        byType[target] = output
                        rows[#rows+1] = output
                    end
                end
            end
            if output and output.units + amount <= stackUnitLimit("SIMPLE") then
                input.units = input.units - amount * ratio
                output.units = output.units + amount
            end
        end
    end
    local packed = {}
    for _, row in ipairs(rows) do
        if row.units > 0 then packed[#packed+1] = row end
    end
    return packed
end

local function deposit(player,args,container,id,capacity)
    local plan,err,typ=prepareDeposit(container,args.items,id,capacity,args.allowSellable)
    if not plan then return refused(player,id,args,"DEPOSIT",err,nil,typ) end
    local selected,sql,completeItems,summary=plan.selected,plan.sql,plan.completeItems,plan.summary
    -- Keep the original plan for admission and audit. Only the SQL payload is packed.
    -- If the transformed payload exceeds the bridge batch limit, use the original.
    if args.autoPack ~= false then
        local candidate = {}
        for i, row in ipairs(sql) do
            local copy = {}
            for k, v in pairs(row) do copy[k] = v end
            candidate[i] = copy
        end
        local packed = packDepositRows(candidate, selected)
        if #packed <= C.MAX_BATCH then sql = packed end
    end
    local completeOverrides,customized,localizedComplete=plan.overrides,plan.customized,plan.localizedComplete
    local skipped=(tonumber(args.depositRequested) or plan.requested)-#selected
    local skipCode=plan.skipCode or args.depositSkipCode
    if args.depositSkipCode=="STORAGE_FULL" then skipCode="STORAGE_FULL" end
    -- R12: a mixed SIMPLE/CHARGES + COMPLETE deposit is now ONE SQL
    -- transaction. Never fall back to two individual commits: an error
    -- in the second half must not consume items from the first half.
    local mixed=#completeItems>0 and #sql>0
    -- An old production JAR would silently ignore the new display labels.
    -- Refuse translated COMPLETE deposits rather than persist English names.
    if localizedComplete then
        local ok,version=false,nil
        if type(KavalashStorageR22LabelsReady)=="function" then
            ok,version=pcall(KavalashStorageR22LabelsReady)
        end
        if not ok or version~="R22_FR_LABELS" then
            return refused(player,id,args,"DEPOSIT","R22_LABELS_JAR_UPDATE_REQUIRED",summary)
        end
    end
    -- Kahlua on PZ B42 does not expose Lua's next() as a callable global.
    -- Track this directly during validation, before touching Java/SQLite.
    if mixed and ((customized and type(KavalashStorageR16DepositMixed)~="function")
        or (not customized and type(KavalashStorageR12DepositMixed)~="function")) then
        return refused(player,id,args,"DEPOSIT","R16_MIXED_BRIDGE_UNAVAILABLE",summary)
    end
    if #completeItems>0 and not mixed
       and ((customized and type(KavalashStorageR16DepositComplete)~="function")
       or (not customized and type(KavalashStorageR10DepositComplete)~="function")) then
        return refused(player,id,args,"DEPOSIT","R16_COMPLETE_BRIDGE_UNAVAILABLE",summary)
    end
    -- A pre-commit audit entry makes an interrupted transfer traceable.
    -- An entry without OK/REFUSED/FAILED_AFTER_SQL is inconclusive after a crash.
    log(player,id,args.token,"DEPOSIT","PENDING_SQL",summary)
    local ok,result
    if mixed then
        if customized then
            ok,result=pcall(KavalashStorageR16DepositMixed,id,capacity,
                sql,completeItems,completeOverrides)
        else
            ok,result=pcall(KavalashStorageR12DepositMixed,id,capacity,
                sql,completeItems)
        end
    elseif #completeItems>0 then
        if customized then
            ok,result=pcall(KavalashStorageR16DepositComplete,id,capacity,
                completeItems,completeOverrides)
        else
            ok,result=pcall(KavalashStorageR10DepositComplete,id,capacity,
                completeItems)
        end
    else
        ok,result=pcall(KavalashStorageR8Deposit,id,capacity,sql)
    end
    if not ok or result~="OK" then
        return refused(player,id,args,"DEPOSIT","R12_SQL:"..tostring(result),summary)
    end
    -- The SQL transaction has committed. All selected items were previously
    -- revalidated against the live container. The following vanilla mutations
    -- are synchronous on the same Lua server callback.
    local done,problem=pcall(function()
        for _,item in ipairs(selected) do
            container:Remove(item)
            sendRemoveItemFromContainer(container,item)
        end
    end)
    if not done then
        log(player,id,args.token,"DEPOSIT","FAILED_AFTER_SQL",summary,problem)
        respond(player,"R8_SQL_COMMITTED_VANILLA_FAILED",args.token,0,true)
        return false
    end
    log(player,id,args.token,"DEPOSIT","OK",summary)
    respond(player,"DEPOSIT_OK",args.token,#selected,false,nil,skipped,skipCode)
    return true
end
-- Consult the destination's native policy BEFORE a committed SQL debit.
-- Same optional B42 method already used for individual COMPLETE items.
local function destinationAllows(container,item)
    return not container.isItemAllowed or container:isItemAllowed(item)
end

local function validatePreparedDestination(container,prepared)
    for _,item in ipairs(prepared) do
        if not destinationAllows(container,item) then
            return false,fullType(item)
        end
    end
    return true
end

local function firstOverCapacity(container,player,prepared,complete)
    local current=container:getContentsWeight()
    local limit=container:getEffectiveCapacity(player)+0.00001
    for _,list in ipairs({prepared or {},complete or {}}) do
        for _,item in ipairs(list) do
            current=current+Weight.of(item)
            if current>limit then return fullType(item) end
        end
    end
    return nil
end

local function withdrawComplete(player,args,container,id)
    local rowId=tostring(args.v2CompleteId or "")
    if not rowId:match("^[1-9]%d*$") or #rowId>16 then
        return refused(player,id,args,"WITHDRAW","R10_INVALID_COMPLETE_ROW")
    end
    if type(KavalashStorageR10PreviewComplete)~="function"
        or type(KavalashStorageR10WithdrawComplete)~="function" then
        return refused(player,id,args,"WITHDRAW","R10_COMPLETE_BRIDGE_UNAVAILABLE")
    end
    -- Preview deserializes with the row's stored worldVersion but does not
    -- change SQLite. Refuse before debit if the item cannot be recovered.
    local ok,preview=pcall(KavalashStorageR10PreviewComplete,id,rowId)
    if not ok or not preview then
        return refused(player,id,args,"WITHDRAW","R10_PREVIEW_FAILED:"..tostring(preview))
    end
    local classification=Policy.classify(preview)
    if not classification or classification.mode=="REFUSED" then
        return refused(player,id,args,"WITHDRAW","R10_ITEM_NO_LONGER_ALLOWED",nil,fullType(preview))
    end
    if container.isItemAllowed and not container:isItemAllowed(preview) then
        return refused(player,id,args,"WITHDRAW","R10_DESTINATION_REFUSED_ITEM",nil,fullType(preview))
    end
    local weight=Weight.of(preview)
    if container:getContentsWeight()+weight>container:getEffectiveCapacity(player)+0.00001 then
        return refused(player,id,args,"WITHDRAW","R10_CONTAINER_FULL",
            {{fullType=fullType(preview),quantity=1,mode="COMPLETE"}})
    end
    local summary={{fullType=fullType(preview),quantity=1,mode="COMPLETE"}}
    log(player,id,args.token,"WITHDRAW","PENDING_SQL",summary,"completeRow="..rowId)
    local success,item=pcall(KavalashStorageR10WithdrawComplete,id,rowId)
    if not success or not item then
        return refused(player,id,args,"WITHDRAW","R10_SQL:"..tostring(item))
    end
    local done,problem=pcall(function()
        local added=container:AddItem(item)
        if not added then error("R10_CONTAINER_INSERT_RETURNED_NIL") end
        sendAddItemToContainer(container,item)
    end)
    if not done then
        log(player,id,args.token,"WITHDRAW","FAILED_AFTER_SQL",summary,
            "completeRow="..rowId..":"..tostring(problem))
        respond(player,"R10_SQL_COMMITTED_VANILLA_FAILED",args.token,0,true)
        return false
    end
    log(player,id,args.token,"WITHDRAW","OK",summary,"completeRow="..rowId)
    respond(player,"WITHDRAW_OK",args.token,1,false)
    return true
end

-- Shared server-side validation/reconstruction: no SQL mutation.
-- Used by existing R8 stack withdrawals and new R13 mixed withdrawals.
local function prepareStacksForWithdraw(id,requests)
    if requests==nil then requests={} end
    if type(requests)~="table" or #requests>C.MAX_BATCH then
        return nil,nil,nil,nil,"R8_INVALID_SELECTION"
    end
    if #requests>0 and type(instanceItem)~="function" then
        return nil,nil,nil,nil,"R8_INSTANCE_UNAVAILABLE"
    end
    local prepared,debits,summary={}, {}, {}
    local seen,weight={},0
    for _,request in ipairs(requests) do
        local typ=tostring(request.fullType or "")
        local requestedMode=tostring(request.mode or "")
        -- The client may request an entire reconstructed item, or all
        -- stored resource charges, without pretending it knows the stock.
        -- The server resolves this intent *after* querying authoritative SQLite.
        local requestedUnits=request.units
        local intent=requestedUnits=="item" or requestedUnits=="all"
        local units=intent and nil or tonumber(requestedUnits)
        if (requestedMode~="" and requestedMode~="SIMPLE"
            and requestedMode~="CHARGES") or
            not typ:match("^[A-Za-z0-9_.%-]+$") or
            (not intent and (not units or units<1
                or units~=math.floor(units)
                or units>stackUnitLimit(requestedMode))) then
            return nil,nil,nil,nil,"R8_INVALID_ROW"
        end
        local item=instanceItem(typ)
        if not item then
            return nil,nil,nil,nil,"R8_UNKNOWN_ITEM",typ
        end
        -- A newly instantiated drainable may expose zero current uses.
        -- Classify its type using one valid charge; actual returned portions
        -- are assigned only after SQLite stock/maxUses validation.
        if tonumber(item:getMaxUses()) and item:getMaxUses()>1
            and tonumber(item:getCurrentUses())==0 then
            item:setCurrentUses(1)
        end
        local classification,why=normalizedMode(item)
        if not classification then
            return nil,nil,nil,nil,"R8_CLASSIFICATION_CHANGED:"..tostring(why),typ
        end
        local mode=classification.mode
        if requestedMode~="" and mode~=requestedMode then
            -- Old SIMPLE vehicle-part stacks predate the condition-preserving
            -- COMPLETE policy. SQLite still owns their mode; allow only these
            -- existing stacks to be reconstructed with the historical state.
            -- All NEW deposits keep using COMPLETE.
            if requestedMode=="SIMPLE" and mode=="COMPLETE"
                and Policy.isNormalVehiclePart(item) then
                mode="SIMPLE"
            else
                return nil,nil,nil,nil,"R8_CLASSIFICATION_CHANGED:"..tostring(why),typ
            end
        end
        local key=mode..":"..typ
        if seen[key] then
            return nil,nil,nil,nil,"R8_DUPLICATE_ROW",typ
        end
        seen[key]=true
        local ok,lookup=pcall(KavalashStorageR8Lookup,id,mode,typ)
        if not ok or type(lookup)~="string" then
            return nil,nil,nil,nil,"R8_SQL_LOOKUP:"..tostring(lookup),typ
        end
        local available,dbMax=lookup:match("^OK:(%d+):(%d+)$")
        available,dbMax=tonumber(available),tonumber(dbMax)
        if not available or available<1
            or (mode=="CHARGES" and dbMax~=classification.maxUses) then
            return nil,nil,nil,nil,"R8_INSUFFICIENT_OR_CHANGED",typ
        end
        local max=mode=="CHARGES" and classification.maxUses or 1
        if requestedUnits=="item" then
            units=math.min(available,max)
        elseif requestedUnits=="all" then
            units=available
        end
        if not units or units<1 or units>stackUnitLimit(mode)
            or available<units then
            return nil,nil,nil,nil,"R8_INSUFFICIENT_OR_CHANGED",typ
        end
        local physical=math.ceil(units/max)
        if #prepared+physical>C.MAX_STACK_ITEMS then
            return nil,nil,nil,nil,"R8_STACK_BATCH_LIMIT",typ
        end
        for i=1,physical do
            local result=i==1 and item or instanceItem(typ)
            if not result then
                return nil,nil,nil,nil,"R8_CREATE_FAILED",typ
            end
            if mode=="CHARGES" then
                local amount=math.min(max,units-(i-1)*max)
                result:setCurrentUses(amount)
            end
            -- Weight is checked against each constructed item's actual state.
            weight=weight+Weight.of(result)
            prepared[#prepared+1]=result
        end
        debits[#debits+1]={mode=mode,fullType=typ,units=units}
        summary[#summary+1]={fullType=typ,quantity=units,
            objects=physical,mode=mode}
    end
    return prepared,debits,summary,weight
end

-- R13: multiple COMPLETE objects and optional SIMPLE/CHARGES are
-- verified before one atomic SQL debit across both tables.
local function withdrawMixed(player,args,container,id)
    local ids=args.v2CompleteIds
    local rows=args.v2Rows or {}
    if type(ids)~="table" or #ids<1 or #ids>C.MAX_BATCH
        or type(rows)~="table" or #rows>C.MAX_BATCH then
        return refused(player,id,args,"WITHDRAW","R13_INVALID_SELECTION")
    end
    if type(KavalashStorageR13PreviewCompleteBatch)~="function"
        or type(KavalashStorageR13WithdrawBatch)~="function" then
        return refused(player,id,args,"WITHDRAW","R13_MIXED_BRIDGE_NOT_LOADED")
    end
    local seen={}
    for _,rowId in ipairs(ids) do
        if type(rowId)~="string" or #rowId>16
            or not rowId:match("^[1-9]%d*$") or seen[rowId] then
            return refused(player,id,args,"WITHDRAW","R13_INVALID_COMPLETE_ID")
        end
        seen[rowId]=true
    end
    local prepared,debits,summary,weight,why,blockedType=prepareStacksForWithdraw(id,rows)
    if not prepared then
        return refused(player,id,args,"WITHDRAW",tostring(why),nil,blockedType)
    end
    if #prepared>C.MAX_STACK_ITEMS or #ids>C.MAX_BATCH then
        return refused(player,id,args,"WITHDRAW","R13_BATCH_TOO_LARGE",summary)
    end
    local allowed,blockedType=validatePreparedDestination(container,prepared)
    if not allowed then
        return refused(player,id,args,"WITHDRAW",
            "R13_DESTINATION_REFUSED_STACK",summary,blockedType)
    end
    local ok,preview=pcall(KavalashStorageR13PreviewCompleteBatch,id,ids)
    if not ok or not preview then
        return refused(player,id,args,"WITHDRAW","R13_PREVIEW_FAILED:"..tostring(preview))
    end
    for i=1,#ids do
        local item=preview[i]
        if not item then
            return refused(player,id,args,"WITHDRAW","R13_MISSING_PREVIEW")
        end
        local classification=Policy.classify(item)
        if not classification or classification.mode=="REFUSED" then
            return refused(player,id,args,"WITHDRAW","R13_ITEM_NO_LONGER_ALLOWED",summary,fullType(item))
        end
        if container.isItemAllowed and not container:isItemAllowed(item) then
            return refused(player,id,args,"WITHDRAW","R13_DESTINATION_REFUSED_ITEM",summary,fullType(item))
        end
        weight=weight+Weight.of(item)
        summary[#summary+1]={fullType=fullType(item),quantity=1,mode="COMPLETE"}
    end
    if container:getContentsWeight()+weight>container:getEffectiveCapacity(player)+0.00001 then
        return refused(player,id,args,"WITHDRAW","R13_CONTAINER_FULL",summary,
            firstOverCapacity(container,player,prepared,preview))
    end
    -- Reconstruct COMPLETE snapshots inside Java *before* the DB transaction.
    -- SQL debits are committed together, or all rolled back.
    log(player,id,args.token,"WITHDRAW","PENDING_SQL",summary,"completeRows="..tostring(#ids))
    local success,complete=pcall(KavalashStorageR13WithdrawBatch,id,debits,ids)
    if not success or not complete then
        return refused(player,id,args,"WITHDRAW","R13_SQL:"..tostring(complete),summary)
    end
    local count=#prepared+#ids
    local done,problem=pcall(function()
        for _,item in ipairs(prepared) do
            local added=container:AddItem(item)
            if not added then error("R13_STACK_INSERT_FAILED") end
            sendAddItemToContainer(container,item)
        end
        for i=1,#ids do
            local item=complete[i]
            if not item then error("R13_COMPLETE_MISSING_AFTER_COMMIT") end
            local added=container:AddItem(item)
            if not added then error("R13_COMPLETE_INSERT_FAILED") end
            sendAddItemToContainer(container,item)
        end
    end)
    if not done then
        log(player,id,args.token,"WITHDRAW","FAILED_AFTER_SQL",summary,problem)
        respond(player,"R13_SQL_COMMITTED_VANILLA_FAILED",args.token,0,true)
        return false
    end
    log(player,id,args.token,"WITHDRAW","OK",summary,
        "completeRows="..tostring(#ids))
    respond(player,"WITHDRAW_OK",args.token,count,false)
    return true
end

local function withdraw(player,args,container,id)
    -- Resolve an entire grouped quantity at finish, without putting 10,000
    -- snapshot IDs on the client. R13 then atomically verifies/debits each ID.
    if args.v2Groups~=nil then
        if type(args.v2Groups)~="table" then
            return refused(player,id,args,"WITHDRAW","R18_INVALID_GROUP_SELECTION")
        end
        if #args.v2Groups>0 then
            if type(KavalashStorageR18ResolveGroups)~="function" then
                return refused(player,id,args,"WITHDRAW","R18_JAR_UPDATE_REQUIRED")
            end
            local ok,ids=pcall(KavalashStorageR18ResolveGroups,id,args.v2Groups)
            if not ok or not ids then
                return refused(player,id,args,"WITHDRAW","R18_GROUP_STOCK_CHANGED")
            end
            local selected=type(args.v2CompleteIds)=="table"
                and args.v2CompleteIds or {}
            if #selected+#ids>C.MAX_BATCH then
                return refused(player,id,args,"WITHDRAW","R13_BATCH_TOO_LARGE")
            end
            for i=1,#ids do
                selected[#selected+1]=tostring(ids[i])
            end
            args.v2CompleteIds=selected
        end
    end
    if args.v2CompleteId~=nil then
        return withdrawComplete(player,args,container,id)
    end
    if type(args.v2CompleteIds)=="table" and #args.v2CompleteIds>0 then
        if #args.v2CompleteIds==1
            and (type(args.v2Rows)~="table" or #args.v2Rows==0) then
            args.v2CompleteId=args.v2CompleteIds[1]
            return withdrawComplete(player,args,container,id)
        end
        return withdrawMixed(player,args,container,id)
    end
    local requests=args.v2Rows
    if type(requests)~="table" or #requests<1 then
        return refused(player,id,args,"WITHDRAW","R8_INVALID_SELECTION")
    end
    local prepared,debits,summary,weight,why,blockedType=prepareStacksForWithdraw(id,requests)
    if not prepared then
        return refused(player,id,args,"WITHDRAW",tostring(why),nil,blockedType)
    end
    local allowed,blockedType=validatePreparedDestination(container,prepared)
    if not allowed then
        return refused(player,id,args,"WITHDRAW",
            "R8_DESTINATION_REFUSED_ITEM",summary,blockedType)
    end
    if container:getContentsWeight()+weight>container:getEffectiveCapacity(player)+0.00001 then
        return refused(player,id,args,"WITHDRAW","R8_CONTAINER_FULL",summary,
            firstOverCapacity(container,player,prepared))
    end
    log(player,id,args.token,"WITHDRAW","PENDING_SQL",summary)
    local ok,result=pcall(KavalashStorageR8Withdraw,id,debits)
    if not ok or result~="OK" then
        return refused(player,id,args,"WITHDRAW","R8_SQL:"..tostring(result),summary)
    end
    local done,problem=pcall(function()
        for _,item in ipairs(prepared) do
            local added=container:AddItem(item)
            if not added then error("R8_CONTAINER_INSERT_RETURNED_NIL") end
            sendAddItemToContainer(container,item)
        end
    end)
    if not done then
        log(player,id,args.token,"WITHDRAW","FAILED_AFTER_SQL",summary,problem)
        respond(player,"R8_SQL_COMMITTED_VANILLA_FAILED",args.token,0,true)
        return false
    end
    log(player,id,args.token,"WITHDRAW","OK",summary)
    respond(player,"WITHDRAW_OK",args.token,#prepared,false)
    return true
end
-- record is supplied by V1 Server.lua, which performs authoritative safehouse,
-- distance, permissions, upgrades and container resolution.
function Transfer.perform(player,args,operation,record)
    local data,container,id,err=record(player,args,
        operation=="deposit" and "Deposit" or "Withdraw")
    if not data then
        return refused(player,"?",args,string.upper(operation),tostring(err))
    end
    id=makeId(id)
    if not id then return refused(player,"?",args,string.upper(operation),"R8_BAD_STORAGE_ID") end
    local ready=checkReady()
    if ready then return refused(player,id,args,string.upper(operation),ready) end
    if operation=="deposit" then
        return deposit(player,args,container,id,data.capacity)
    end
    return withdraw(player,args,container,id)
end

-- Storage window: read-only preview of actual SQLite
-- COMPLETE rows. No inventory objects instantiated for browsing.
-- R11 catalogue: paged union of stacks + native snapshots.
-- Auth/ownership and container resolution are supplied by Server.record.
function Transfer.catalogPage(player,args,record)
    local data,container,rawId,err=record(player,args,"View")
    local requestId=args.requestId
    local function failPage(code)
        sendServerCommand(player,C.MODULE,"error",
            {code=tostring(code),requestId=requestId})
    end
    if not data then return failPage(err or "ACCESS_DENIED") end
    local id=makeId(rawId)
    if not id then return failPage("R11_BAD_STORAGE_ID") end
    local ready=checkReady()
    if ready then return failPage(ready) end
    if type(KavalashStorageR11CatalogPage)~="function" then
        return failPage("R11_BRIDGE_NOT_LOADED")
    end
    local size=math.max(1,math.min(C.GRID_MAX_PAGE_SIZE,
        math.floor(tonumber(args.pageSize) or C.PAGE_SIZE)))
    local page=math.max(1,math.min(125000,math.floor(tonumber(args.page) or 1)))
    -- Retain the legacy page protocol; scrolling clients can request an
    -- exact offset using the same bounded SQL query.
    local offset=(page-1)*size
    local requestedOffset=tonumber(args.offset)
    if requestedOffset and requestedOffset==requestedOffset then
        offset=math.max(0,math.min(2499999,math.floor(requestedOffset)))
    end
    local Catalog=require("Kavalash_Storage/Catalog")
    local theme=tostring(args.theme or "all")
    local validTheme=false
    for _,entry in ipairs(Catalog.themes) do
        if entry.id==theme then validTheme=true;break end
    end
    if not validTheme then return failPage("R11_INVALID_THEME") end
    local sub=tostring(args.subcategory or "")
    local validSub=sub==""
    for _,entry in ipairs(Catalog.theme(theme).children or {}) do
        if entry[1]==sub then validSub=true;break end
    end
    if not validSub then return failPage("R11_INVALID_SUBCATEGORY") end
    local search=tostring(args.search or ""):sub(1,80)
    local sort=tostring(args.sort or "name")
    local favorites={}
    if theme=="favorites" then
        local list=type(args.favoriteTypes)=="table" and args.favoriteTypes or {}
        if #list>C.MAX_FAVORITES then return failPage("R11_TOO_MANY_FAVORITES") end
        for _,value in ipairs(list) do
            if type(value)=="string" and #value<=128 then
                favorites[#favorites+1]=value
            end
        end
    end
    if theme=="sellable" then
        if type(KavalashStorageR23SellableReady)~="function" then
            return failPage("R11_JAR_UPDATE_REQUIRED")
        end
        -- Use the live server ATM catalogue, never a client-supplied list.
        local economy=require("Kavalash_Economy/Config")
        for fullType in pairs(economy.RESALE_PRICES) do
            if (economy.getResaleBasePrice(fullType) or 0)>0 then
                favorites[#favorites+1]=fullType
            end
        end
    end
    local filtersReady=type(KavalashStorageR11FiltersReady)=="function"
    if not filtersReady and (theme=="favorites" or theme=="sellable" or sub~="") then
        return failPage("R11_FILTER_JAR_UPDATE_REQUIRED")
    end
    -- Older production JARs already export R11FiltersReady, but their
    -- StorageDatabase still rejects newer Lua themes (INVALID_CATALOG_THEME).
    -- Check the bridge's filter version before calling Java: otherwise PZ's
    -- Kahlua wrapper logs an exception and Lua receives a nil error message.
    if theme=="furniture" or (theme=="books" and sub~="")
        or theme=="vehicles" then
        local ok,version=false,nil
        if filtersReady then
            ok,version=pcall(KavalashStorageR11FiltersReady)
        end
        if not ok or (version~="R11_FILTERS_V3_VEHICLES"
            and (theme=="vehicles" or version~="R11_FILTERS_V2_FURNITURE_BOOKS")) then
            return failPage("R11_JAR_UPDATE_REQUIRED")
        end
    end
    -- The old R11 JAR still serves normal pages until the filter-enabled
    -- companion has been rebuilt. No fake client-side post-pagination filter.
    local function fetch(batchSize,batchOffset)
        local ok,sql
        if filtersReady then
            ok,sql=pcall(KavalashStorageR11CatalogPage,id,data.capacity,
                search,theme,sub,sort,args.descending==true,batchSize,batchOffset,
                {},favorites)
        else
            ok,sql=pcall(KavalashStorageR11CatalogPage,id,data.capacity,
                search,theme,sort,args.descending==true,batchSize,batchOffset,{})
        end
        if not ok or not sql then
            print("[Kavalash_Storage/R11] CATALOG_FAILED "..tostring(sql))
            -- Version mismatches are reported before invoking Java above.
            -- An opaque Java exception may leave 'sql' nil, so do not infer its
            -- cause from the missing Lua error string.
            return nil
        end
        return sql
    end
    local sql=fetch(math.min(size,C.PAGE_SIZE),offset)
    if not sql then return failPage("R11_SQL_CATALOG_FAILED") end
    local Catalog=require("Kavalash_Storage/Catalog")
    local function convert(entry)
        local typ=tostring(entry.fullType or "")
        local category=tostring(entry.category or "")
        local mode=tostring(entry.mode or "")
        local themeId,sub=Catalog.classify(category,typ,"",entry.label)
        local count=tonumber(entry.count) or 0
        local max=tonumber(entry.maxUses) or 1
        if max<1 then max=1 end
        return {key=tostring(entry.key),fullType=typ,
            label=tostring(entry.label or typ),category=category,
            theme=themeId,subcategory=sub,
            mode=mode,count=count,maxUses=max,
            -- CHARGES quantities are resource units, not item counts.
            weight=tonumber(entry.weight) or 0,weightKnown=true}
    end
    local rows={}
    local chunk=sql
    while chunk do
        local batchSize=math.min(C.PAGE_SIZE,size-#rows)
        local before=#rows
        for i=1,batchSize do
            local row=chunk.rows and chunk.rows[i]
            if not row then break end
            rows[#rows+1]=convert(row)
        end
        if #rows-before<batchSize or #rows>=size or offset+#rows>=(tonumber(sql.total) or 0) then break end
        chunk=fetch(math.min(C.PAGE_SIZE,size-#rows),offset+#rows)
        if not chunk then return failPage("R11_SQL_CATALOG_FAILED") end
    end
    -- View authorization has already been checked by record().
    sendServerCommand(player,C.MODULE,"page",{
        rows=rows,
        requestId=requestId,page=page,pageSize=size,offset=offset,
        totalRows=tonumber(sql.total) or 0,
        count=tonumber(sql.physicalCount) or 0,capacity=data.capacity,
        upgrades=data.upgrades,canWithdraw=args._v2CanWithdraw==true,
        canDeposit=args._v2CanDeposit==true,
        containerCapacity=container:getEffectiveCapacity(player),
        containerWeight=container:getContentsWeight(),v2Catalog=true
    })
end

-- Details are decoded only for the currently visible COMPLETE snapshots, max 20.
-- No BLOBs cross the network, and no full-catalog inventory restoration.
function Transfer.detailsPage(player,args,record)
    local _,_,rawId,err=record(player,args,"View")
    local requestId=args.requestId
    local function reply(items)
        sendServerCommand(player,C.MODULE,"details",
            {requestId=requestId,items=items})
    end
    if err then return reply({}) end
    local id=makeId(rawId)
    if not id or type(KavalashStorageR10PreviewComplete)~="function" then
        return reply({})
    end
    local keys=type(args.keys)=="table" and args.keys or {}
    if #keys>C.PAGE_SIZE then return reply({}) end
    local output,seen={},{}
    local function number(item,method)
        if not item[method] then return nil end
        local ok,value=pcall(item[method],item)
        return ok and tonumber(value) or nil
    end
    for _,key in ipairs(keys) do
        local rowId=type(key)=="string" and key:match("^complete:([1-9]%d*)$")
        if not rowId and type(key)=="string" and #key==70
            and key:match("^group:%x+$")
            and type(KavalashStorageR18ResolveGroups)=="function" then
            local resolved,ids=pcall(KavalashStorageR18ResolveGroups,id,
                {{key=key,quantity=1}})
            if resolved and ids then rowId=tostring(ids[1] or "") end
        end
        if rowId and not seen[key] then
            seen[key]=true
            local ok,item=pcall(KavalashStorageR10PreviewComplete,id,rowId)
            if ok and item then
                local d={key=key,
                    condition=number(item,"getCondition"),
                    conditionMax=number(item,"getConditionMax")}
                local hasSharp=false
                if item.hasSharpness then
                    local works,result=pcall(item.hasSharpness,item)
                    hasSharp=works and result==true
                end
                if hasSharp then
                    d.sharpness=number(item,"getSharpness")
                    d.maxSharpness=number(item,"getMaxSharpness")
                end
                -- Lightweight details only for the selected visible gun rows.
                -- No complete inventory scan or extra request is introduced.
                if instanceof(item,"HandWeapon") and item.isRanged then
                    local okRanged,ranged=pcall(item.isRanged,item)
                    if okRanged and ranged==true then
                        d.gunAmmo=number(item,"getCurrentAmmoCount")
                        if item.isContainsClip then
                            local okMagazine,hasMagazine=pcall(item.isContainsClip,item)
                            if okMagazine then d.gunMagazine=hasMagazine==true end
                        end
                        if item.isRoundChambered then
                            local okRound,chambered=pcall(item.isRoundChambered,item)
                            if okRound then d.gunChamber=chambered==true end
                        end
                    end
                end
                if instanceof(item,"Clothing") then
                    d.insulation=number(item,"getInsulation")
                    d.windResistance=number(item,"getWindresistance")
                    d.waterResistance=number(item,"getWaterResistance")
                    d.biteDefense=number(item,"getBiteDefense")
                    d.scratchDefense=number(item,"getScratchDefense")
                    d.bulletDefense=number(item,"getBulletDefense")
                    d.holes=number(item,"getHolesNumber")
                    d.patches=number(item,"getPatchesNumber")
                end
                output[#output+1]=d
            end
        end
    end
    reply(output)
end

return Transfer



