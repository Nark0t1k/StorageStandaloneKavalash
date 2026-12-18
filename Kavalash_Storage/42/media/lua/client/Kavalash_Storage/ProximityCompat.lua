-- Compatibility with KAVALASH_ProximityInventory (not the old Workshop ProxInv).
-- Reuse the same handlers as its two configurable hotkeys.
local Compat = {}

local active
local originalToggle
local originalForceToggle
local blockedToggle
local blockedForceToggle
local warned = false

local function getProximity()
    local ok, mod = pcall(require, "ProximityInventory/ProximityInventory")
    if ok and type(mod) == "table" and mod.isEnabled
        and type(mod.isEnabled.getValue) == "function"
        and type(mod.OnToggle) == "function"
        and type(mod.OnToggleForceSelected) == "function"
        and type(mod.isForceSelected) == "table" then
        return mod
    end
    if not warned then
        print("[KavalashStorage] KAVALASH_ProximityInventory unavailable or incompatible")
        warned = true
    end
    return nil
end

local function forceSelectionOff(mod, toggle)
    if not mod.isForceSelected[0] then return end
    if getSpecificPlayer(0) then
        toggle()
    else
        -- During disconnect, the player may already have been destroyed.
        mod.isForceSelected[0] = false
        if mod.manualContainerOverride then
            mod.manualContainerOverride[0] = nil
        end
    end
end

function Compat.acquire()
    if active then return end
    local mod = getProximity()
    if not mod then return end

    local toggle = mod.OnToggle
    local forceToggle = mod.OnToggleForceSelected

    -- Exactly the same two actions as the mod's configured hotkeys.
    forceSelectionOff(mod, forceToggle)
    if mod.isEnabled:getValue() then toggle() end

    active = mod
    originalToggle = toggle
    originalForceToggle = forceToggle

    -- Keybind handlers call these functions dynamically; prevent re-enabling
    -- Proximity Inventory and force-selection during the Storage session.
    blockedToggle = function(...)
        if active == mod then return end
        return toggle(...)
    end
    blockedForceToggle = function(...)
        if active == mod then return end
        return forceToggle(...)
    end
    mod.OnToggle = blockedToggle
    mod.OnToggleForceSelected = blockedForceToggle
end

function Compat.enforce()
    if not active then return end
    -- Restore both disabled states if ModOptions or another addon bypassed
    -- the hotkey handlers. Called on the already-existing inventory refresh.
    forceSelectionOff(active, originalForceToggle)
    if active.isEnabled:getValue() then originalToggle() end
end

function Compat.release()
    local mod = active
    if not mod then return end

    -- Restore the mod's original handlers before re-enabling its display.
    if mod.OnToggle == blockedToggle then mod.OnToggle = originalToggle end
    if mod.OnToggleForceSelected == blockedForceToggle then
        mod.OnToggleForceSelected = originalForceToggle
    end
    active = nil

    forceSelectionOff(mod, originalForceToggle)
    -- Only visibility returns; force-selection deliberately remains off.
    if not mod.isEnabled:getValue() then originalToggle() end

    originalToggle = nil
    originalForceToggle = nil
    blockedToggle = nil
    blockedForceToggle = nil
end

return Compat
