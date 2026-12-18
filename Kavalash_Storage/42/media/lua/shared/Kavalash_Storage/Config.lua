local C = {}
C.MODULE = "Kavalash_Storage"
C.PAGE_SIZE = 20 -- Java catalog query and detail batch limit
C.GRID_MAX_PAGE_SIZE = 120 -- bounded client viewport plus scroll buffer
-- COMPLETE snapshots remain capped at 200; SQL stack references have a
-- separate 200-entry bound. SIMPLE and CHARGES share a physical item cap
-- to bound vanilla container mutations and synchronization per operation.
C.MAX_BATCH = 200
C.MAX_STACK_ITEMS = 1000
C.MAX_TRANSFER_ITEMS = C.MAX_BATCH + C.MAX_STACK_ITEMS
-- CHARGES are resource units: at most ten million uses per FullType request.
C.MAX_CHARGE_TRANSFER_UNITS = 10000000
C.MAX_FAVORITES = 512
C.MAX_DEPOSIT_ITEMS = C.MAX_TRANSFER_ITEMS
C.SEARCH_DELAY_MS = 300
C.PAGE_TIMEOUT_MS = 10000
C.TRANSFER_SECONDS = 10

-- Sandbox authorisations can be toggled by an admin at runtime. If a client
-- still has stale SandboxVars, the server-side guards remain authoritative.
local function allowed(option)
    local vars = SandboxVars and SandboxVars.KavalashStorage or nil
    return not vars or vars[option] == nil or vars[option] == true
end

function C.allowAccess() return allowed("AllowAccess") end
function C.allowDeposit() return allowed("AllowDeposit") end
function C.allowWithdraw() return allowed("AllowWithdraw") end

return C
