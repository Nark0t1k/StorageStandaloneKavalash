-- Category overrides for NEW deposits: exact, case-sensitive FullType.
-- All destination IDs must exist in Catalog.lua; no new categories.
-- This file is read at server restart, not while players browse inventory.
-- Existing stored items retain their saved category; this is not a
-- retroactive migration. Empty/redeposit the items to apply a new rule.
-- Any exceptional FullType classification belongs here, not in Catalog.lua
-- or in Java/SQLite SQL category CASE expressions.
--
return {
    -- Uncomment and adapt entries INSIDE this table:
    -- ["Base.Nails"] = {theme="materials", subcategory="fasteners"},
    -- ["OtherMod.SpecialMagazine"] = {theme="armory", subcategory="magazines"},
    -- ["OtherMod.Furniture"] = {theme="furniture"},
    ["Base.SharpBone_Long"] = {theme="materials", subcategory="animal"},
}
