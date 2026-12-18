-- Presentation/search metadata only. Never decides whether an item may be stored.
local Texts = require("Kavalash_Storage/Texts")
local VehicleParts = require("Kavalash_Storage/VehicleParts")
local Catalog = {}
Catalog.themes = {
    {id="all", labelKey="ThemeAll"},
    {id="favorites", labelKey="ThemeFavorites"},
    {id="sellable", labelKey="ThemeSellable"},
    {id="materials", labelKey="ThemeMaterials", children={{"wood","SubWood"},{"metal","SubMetal"},{"textile","SubTextile"},{"fasteners","SubFasteners"},{"animal","SubAnimal"},{"jewelry","SubJewelry"},{"materials_other","SubOther"}}},
    {id="armory", labelKey="ThemeArmory", children={{"weapons","SubWeapons"},{"melee","SubMelee"},{"weaponparts","SubWeaponParts"},{"magazines","SubMagazines"},{"ammunition","SubAmmunition"}}},
    {id="workshop", labelKey="ThemeWorkshop", children={{"toolweapons","SubToolWeapons"},{"tools","SubTools"},{"vehicle","SubMechanics"},{"electronics","SubElectronics"}}},
    {id="vehicles", labelKey="ThemeVehicles", children={{"vehicle_mechanics","SubVehicleMechanics"},{"vehicle_tires","SubVehicleTires"},{"vehicle_brakes","SubVehicleBrakes"},{"vehicle_suspension","SubVehicleSuspension"},{"vehicle_doors","SubVehicleDoors"},{"vehicle_windows","SubVehicleWindows"},{"vehicle_bodywork","SubVehicleBodywork"},{"vehicle_batteries","SubVehicleBatteries"},{"vehicle_tanks","SubVehicleTanks"},{"vehicle_exhaust","SubVehicleExhaust"},{"vehicle_interior","SubVehicleInterior"}}},
    {id="gear", labelKey="ThemeGear", children={{"clothing_head","SubHead"},{"clothing_body","SubBody"},{"clothing_legs","SubLegs"},{"clothing_feet","SubFeet"},{"clothing_hands","SubHands"},{"clothing_accessories","SubAccessories"},{"containers","SubContainers"},{"clothing","SubClothing"}}},
    {id="supplies", labelKey="ThemeSupplies", children={{"food","SubFood"},{"medical","SubMedical"}}},
    {id="furniture", labelKey="ThemeFurniture"},
    {id="books", labelKey="ThemeBooks", children={{"book_skills","SubBookSkills"},{"book_recipes","SubBookRecipes"},{"book_reading","SubBookReading"}}},
    {id="other", labelKey="ThemeOther"},
}
function Catalog.themeLabel(theme) return Texts.get(theme.labelKey) end
function Catalog.label(name) return Texts.get(name) end
local themeById, subLabels = {}, {}
for _, theme in ipairs(Catalog.themes) do
    themeById[theme.id] = theme
    for _, child in ipairs(theme.children or {}) do subLabels[child[1]] = child[2] end
end
-- Explicit UTF-8 replacements: Lua character classes operate on bytes.
local replacements = {
    ["\195\160"]="a",["\195\161"]="a",["\195\162"]="a",["\195\164"]="a",["\195\163"]="a",["\195\165"]="a",
    ["\195\128"]="a",["\195\129"]="a",["\195\130"]="a",["\195\132"]="a",["\195\131"]="a",["\195\133"]="a",
    ["\195\169"]="e",["\195\168"]="e",["\195\170"]="e",["\195\171"]="e",["\195\137"]="e",["\195\136"]="e",["\195\138"]="e",["\195\139"]="e",
    ["\195\174"]="i",["\195\175"]="i",["\195\173"]="i",["\195\142"]="i",["\195\143"]="i",["\195\141"]="i",
    ["\195\180"]="o",["\195\182"]="o",["\195\179"]="o",["\195\148"]="o",["\195\150"]="o",["\195\147"]="o",
    ["\195\185"]="u",["\195\187"]="u",["\195\188"]="u",["\195\186"]="u",["\195\153"]="u",["\195\155"]="u",["\195\156"]="u",["\195\154"]="u",
    ["\195\167"]="c",["\195\135"]="c",["\197\147"]="oe",["\197\146"]="oe",["\195\166"]="ae",["\195\134"]="ae",["\195\177"]="n",["\195\145"]="n",
}
function Catalog.fold(value)
    local s = tostring(value or "")
    for from, to in pairs(replacements) do s = s:gsub(from, to) end
    -- Combining accents (e + U+0301, etc.) are valid Unicode input too.
    s = s:gsub("\204[\128-\143]", "")
    return (string.lower(s):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", ""))
end
-- Validation for exact FullType overrides (views are not storage destinations).
function Catalog.validPath(themeId,sub)
    if type(themeId)~="string" or themeId=="all" or themeId=="favorites" or themeId=="sellable" then return false end
    local theme=themeById[themeId]
    if not theme or type(sub)~="string" then return false end
    if not theme.children then return sub=="" end
    for _,child in ipairs(theme.children) do if child[1]==sub then return true end end
    return false
end
function Catalog.theme(id) return themeById[id] or themeById.all end
function Catalog.subLabel(id) return subLabels[id] and Texts.get(subLabels[id]) or "" end
local function includes(value, choices)
    for _, word in ipairs(choices) do
        if string.find(value, word, 1, true) then return true end
    end
    return false
end
-- FullType-specific garage tools take priority over DisplayCategory.
-- In B42 the jack/pump may appear as Misc and TireIron is a weapon.
-- Browsing classification only: never change the persisted item mode/state.
local function vehicleSubcategory(fullType)
    local name=tostring(fullType or ""):match("%.([%w_]+)$") or ""
    if name:find("Tire",1,true) then return "vehicle_tires" end
    if name:find("Brake",1,true) then return "vehicle_brakes" end
    if name:find("Suspension",1,true) then return "vehicle_suspension" end
    if name:find("CarDoor",1,true) then return "vehicle_doors" end
    if name:find("Window",1,true) or name:find("Windshield",1,true) then
        return "vehicle_windows"
    end
    if name:find("EngineDoor",1,true) or name:find("TrunkDoor",1,true)
        or name:find("HoodOrnament",1,true) or name:find("Lightbar",1,true) then
        return "vehicle_bodywork"
    end
    if name:find("CarBattery",1,true) then return "vehicle_batteries" end
    if name:find("GasTank",1,true) then return "vehicle_tanks" end
    if name:find("CarMuffler",1,true) then return "vehicle_exhaust" end
    if name:find("CarSeat",1,true) or name:find("Trunk",1,true)
        or name:find("GloveBox",1,true) then return "vehicle_interior" end
    return "vehicle_mechanics"
end
function Catalog.vehicleCategory(item)
    local fullType=tostring(item:getFullType() or "")
    -- Fixed service tools are mechanical tools regardless of B42's label
    -- (Misc, VehicleMaintenance, VehicleMaintenanceWeapon, etc.).
    if VehicleParts.isServiceTool(fullType) then return "ksh|workshop|vehicle" end
    if not VehicleParts.isPart(item) then return nil end
    return "ksh|vehicles|"..vehicleSubcategory(fullType)
end
-- Native firearm magazine detection shared by catalog and deposit checks.
-- Do not infer this from DisplayCategory or translated names.
function Catalog.isFirearmMagazine(item)
    if not item or instanceof(item,"HandWeapon") then return false end
    if (tonumber(item:getMaxAmmo()) or 0)<=0 or item:getAmmoType()==nil then
        return false
    end
    local guns=item:getGunType()
    return guns~=nil and not guns:isEmpty()
end

-- Category recorded in SQLite at deposit time. R11 filters by this value
-- before pagination, so fixing only Catalog.classify would leave items hidden.
-- Never changes Policy.classify or the saved item payload.
function Catalog.depositCategory(item)
    local vehicle=Catalog.vehicleCategory(item)
    if vehicle then return vehicle end
    local category=tostring(item:getDisplayCategory() or "misc")
    if category=="" then category="misc" end
    local script=item:getScriptItem()
    local declared=script and script:getItemType() or item:getItemType()
    local kind=tostring(declared or ""):lower()
    kind=kind:match("base:([%w_]+)$") or kind

    if kind=="normal" and Catalog.isFirearmMagazine(item) then return "magazines" end

    -- B42 moveables are native furniture objects even when the display
    -- category is absent or supplied by another mod.
    if kind=="moveable" or Catalog.fold(category)=="furniture" then
        return "furniture"
    end

    if kind=="literature" then
        if category=="SkillBook" then return "book_skills" end
        if category=="RecipeResource" and script then
            -- Vanilla also assigns RecipeResource to empty seed packets:
            -- ReadType=photo + base:fastread. These are not recipe books.
            if tostring(script:getReadType() or ""):lower()=="photo" then
                local tags=script:getTags()
                if tags then
                    local iterator=tags:iterator()
                    while iterator:hasNext() do
                        if tostring(iterator:next()):lower()=="base:fastread" then
                            return category
                        end
                    end
                end
            end
            return "book_recipes"
        end
    end
    return category
end

function Catalog.classify(category, fullType, kind, display)
    -- Saved at deposit; later config edits never reclassify old rows.
    local forcedTheme,forcedSub=tostring(category or ""):match("^ksh|([a-z_]+)|([a-z_]*)$")
    if forcedTheme and Catalog.validPath(forcedTheme,forcedSub) then
        return forcedTheme,forcedSub
    end
    category = Catalog.fold(category or "other")
    -- R11 SQLite stores canonical deposit categories where appropriate;
    -- normalize other vanilla display categories for the same themes.
    local aliases={
        material="materials",materialweapon="materials",animalpart="animal",
        animalparts="animal",animalpartweapon="animal",craft="materials",crafting="materials",
        weapon="weapons",firearm="weapons",weaponpart="weaponparts",
        weaponcrafted="melee",sportsweapon="melee",brokenweapon="melee",
        meleeweapon="melee",weaponmelee="melee",
        magazine="magazines",ammo="ammunition",
        tool="tools",toolweapon="toolweapons",mechanic="vehicle",
        mechanics="vehicle",electronic="electronics",
        container="containers",bag="containers",bags="containers",
        clothing="clothing",medical="medical",medicine="medical",
        firstaid="medical",book="literature",books="literature",
        furniture="furniture",
    }
    category=aliases[category] or category
    local words = Catalog.fold(tostring(fullType or "") .. " " .. tostring(display or ""))
    if kind == "WeaponMag" or category == "magazines" then return "armory", "magazines" end
    if kind == "WeaponPart" or category == "weaponparts" then return "armory", "weaponparts" end
    if category == "ammunition" or category == "weapons" or category=="melee" then return "armory", category end
    if category == "animal" then return "materials", "animal" end
    if category == "toolweapons" or category == "tools" or category == "electronics" or category == "vehicle" then return "workshop", category end
    if category == "containers" or category:sub(1,8) == "clothing" then return "gear", category end
    if category == "medical" then return "supplies", "medical" end
    if category == "furniture" then return "furniture", "" end
    if kind == "Food" or category == "food" then return "supplies", "food" end
    if category == "book_skills" or category == "skillbook" then return "books", "book_skills" end
    if category == "book_recipes" then return "books", "book_recipes" end
    if kind == "Literature" or category == "literature" or category == "book_reading" then
        return "books", "book_reading"
    end
    if category == "materials" then
        if includes(words,{"nails","screw","bolt","wire","ducttape","glue"}) then return "materials", "fasteners" end
        if includes(words,{"plank","wood","log","branch","tree"}) then return "materials", "wood" end
        if includes(words,{"metal","steel","iron","copper","alumin","lead"}) then return "materials", "metal" end
        if includes(words,{"cloth","sheet","fabric","thread","leather","denim","yarn","wool"}) then return "materials", "textile" end
        return "materials", "materials_other"
    end
    return "other", ""
end
function Catalog.number(value)
    local n = math.floor(tonumber(value) or 0)
    local s = string.format("%.0f", math.abs(n))
    local groups = {}
    while #s > 3 do table.insert(groups,1,s:sub(-3)); s=s:sub(1,-4) end
    table.insert(groups,1,s)
    return (n<0 and "-" or "") .. table.concat(groups," ")
end
function Catalog.kg(value) return (string.format("%.2f",tonumber(value) or 0):gsub("%.",",")) end
return Catalog

