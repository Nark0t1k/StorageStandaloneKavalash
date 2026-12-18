package fr.kavalash.storage.prod;

import fr.kavalash.storage.r6.R8LiveStore;
import fr.kavalash.storage.r6.R10CompleteStore;
import se.krka.kahlua.integration.annotations.LuaMethod;

/** Production Lua/Java API. No probes, no DEV handshake, no startup diagnostics. */
public final class Bridge {
    private Bridge() {}
    @LuaMethod(name = "KavalashStorageR8Ready", global = true)
    public static String r8Ready() { return R8LiveStore.ready(); }

    @LuaMethod(name = "KavalashStorageR8Lookup", global = true)
    public static String r8Lookup(String id,String mode,String fullType) {
        return R8LiveStore.lookup(id,mode,fullType);
    }

    @LuaMethod(name = "KavalashStorageR15StockStatus", global = true)
    public static String r15StockStatus(String id) {
        return R8LiveStore.stockStatus(id);
    }

    @LuaMethod(name = "KavalashStorageR8Deposit", global = true)
    public static String r8Deposit(String id,int capacity,se.krka.kahlua.vm.KahluaTable rows) {
        return R8LiveStore.deposit(id,capacity,rows);
    }

    @LuaMethod(name = "KavalashStorageR8Withdraw", global = true)
    public static String r8Withdraw(String id,se.krka.kahlua.vm.KahluaTable rows) {
        return R8LiveStore.withdraw(id,rows);
    }

    /** Java long -> decimal String: never round SteamID through Lua doubles. */
    @LuaMethod(name = "KavalashStorageR10SteamId", global = true)
    public static String r10SteamId(zombie.characters.IsoPlayer player) {
        if(player==null || player.getSteamID()<=0L) return "";
        return Long.toUnsignedString(player.getSteamID());
    }

    /** Version of supported catalog filters, not just the Lua method signature.
     * Older JARs expose the same method but reject furniture/book subthemes.
     */
    @LuaMethod(name = "KavalashStorageR11FiltersReady", global = true)
    public static String r11FiltersReady() {
        return "R11_FILTERS_V3_VEHICLES";
    }

    @LuaMethod(name = "KavalashStorageR18BackfillGroups", global = true)
    public static int r18BackfillGroups(int limit) throws Exception {
        return R8LiveStore.backfillGroups(limit);
    }

    @LuaMethod(name = "KavalashStorageR18ResolveGroups", global = true)
    public static se.krka.kahlua.vm.KahluaTable r18ResolveGroups(
            String storageId,se.krka.kahlua.vm.KahluaTable requests) throws Exception {
        return R10CompleteStore.resolveGroups(storageId,requests);
    }

    @LuaMethod(name = "KavalashStorageR16OverridesReady", global = true)
    public static String r16OverridesReady() { return "R16_FROZEN_CATALOG_OVERRIDES"; }

    /** R22: COMPLETE snapshots accept server-translated SQLite labels. */
    @LuaMethod(name = "KavalashStorageR22LabelsReady", global = true)
    public static String r22LabelsReady() { return "R22_FR_LABELS"; }

    @LuaMethod(name = "KavalashStorageR23SellableReady", global = true)
    public static String r23SellableReady() { return "R23_SELLABLE"; }

    @LuaMethod(name = "KavalashStorageR11CatalogPage", global = true)
    public static se.krka.kahlua.vm.KahluaTable r11CatalogPage(
            String id,int capacity,String search,String theme,String subcategory,
            String sort,boolean descending,int size,int offset,
            se.krka.kahlua.vm.KahluaTable selectedKeys,
            se.krka.kahlua.vm.KahluaTable favoriteTypes) throws Exception {
        return R10CompleteStore.catalog(id,capacity,search,theme,subcategory,
            sort,descending,size,offset,selectedKeys,favoriteTypes);
    }

    @LuaMethod(name = "KavalashStorageR12DepositMixed", global = true)
    public static String r12DepositMixed(String id,int capacity,
            se.krka.kahlua.vm.KahluaTable stackRows,
            se.krka.kahlua.vm.KahluaTable completeItems) {
        return R10CompleteStore.depositMixed(id,capacity,stackRows,completeItems);
    }

    @LuaMethod(name = "KavalashStorageR16DepositMixed", global = true)
    public static String r16DepositMixed(String id,int capacity,
            se.krka.kahlua.vm.KahluaTable stacks,
            se.krka.kahlua.vm.KahluaTable items,
            se.krka.kahlua.vm.KahluaTable overrides) {
        return R10CompleteStore.depositMixedWithOverrides(id,capacity,stacks,items,overrides);
    }

    @LuaMethod(name = "KavalashStorageR10DepositComplete", global = true)
    public static String r10DepositComplete(String id,int capacity,
            se.krka.kahlua.vm.KahluaTable selected) {
        return R10CompleteStore.deposit(id,capacity,selected);
    }

    @LuaMethod(name = "KavalashStorageR16DepositComplete", global = true)
    public static String r16DepositComplete(String id,int capacity,
            se.krka.kahlua.vm.KahluaTable items,
            se.krka.kahlua.vm.KahluaTable overrides) {
        return R10CompleteStore.depositWithOverrides(id,capacity,items,overrides);
    }

    @LuaMethod(name = "KavalashStorageR13PreviewCompleteBatch", global = true)
    public static se.krka.kahlua.vm.KahluaTable r13PreviewCompleteBatch(
            String id,se.krka.kahlua.vm.KahluaTable rowIds) throws Exception {
        return R10CompleteStore.previewBatch(id,rowIds);
    }

    @LuaMethod(name = "KavalashStorageR13WithdrawBatch", global = true)
    public static se.krka.kahlua.vm.KahluaTable r13WithdrawBatch(
            String id,se.krka.kahlua.vm.KahluaTable stackRows,
            se.krka.kahlua.vm.KahluaTable completeIds) throws Exception {
        return R10CompleteStore.withdrawBatch(id,stackRows,completeIds);
    }

    @LuaMethod(name = "KavalashStorageR10PreviewComplete", global = true)
    public static zombie.inventory.InventoryItem r10PreviewComplete(
            String id,String rowId) throws Exception {
        return R10CompleteStore.previewOne(id,rowId);
    }

    @LuaMethod(name = "KavalashStorageR10WithdrawComplete", global = true)
    public static zombie.inventory.InventoryItem r10WithdrawComplete(
            String id,String rowId) throws Exception {
        return R10CompleteStore.withdrawOne(id,rowId);
    }


}
