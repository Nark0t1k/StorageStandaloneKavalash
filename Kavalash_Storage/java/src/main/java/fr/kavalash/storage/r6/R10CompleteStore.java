package fr.kavalash.storage.r6;

import fr.kavalash.storage.v2.NativeItemCodec;
import fr.kavalash.storage.v2.StorageDatabase;
import se.krka.kahlua.vm.KahluaTable;
import zombie.Lua.LuaManager;
import zombie.inventory.InventoryItem;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/**
 * COMPLETE native snapshots in production. Native PZ snapshots in the same R8-DEV.db SQLite v3 schema.
 * All gameplay classification, inventory selection and rights are checked
 * by the Lua server before calling this bridge.
 */
public final class R10CompleteStore {
    private R10CompleteStore() {}

    /** Same complete-item capture for R10 and atomic mixed R12 deposits. */
    private static List<StorageDatabase.ItemState> captureSnapshots(KahluaTable source,KahluaTable overrides)
            throws Exception {
        if(source==null || source.len()<1 || source.len()>StorageDatabase.MAX_BATCH) {
            throw new IllegalArgumentException("INVALID_BATCH");
        }
        List<StorageDatabase.ItemState> snapshots=new ArrayList<>(source.len());
        for(int i=1;i<=source.len();i++) {
            Object next=source.rawget(i);
            if(!(next instanceof InventoryItem item)) {
                throw new IllegalArgumentException("INVALID_ITEM");
            }
            String category=item.getDisplayCategory();
            if(category==null || category.isBlank()) category="misc";
            Object forced=overrides==null ? null : overrides.rawget(item.getFullType());
            if(forced!=null) {
                if(!(forced instanceof String value)
                    || !value.matches("ksh\\|[a-z_]+\\|[a-z_]*")) {
                    throw new IllegalArgumentException("INVALID_CATEGORY_OVERRIDE");
                }
                category=(String)forced;
            }
            // Display-only override: translation comes from the Lua server.
            // Preserve player-defined names on COMPLETE items.
            String label=item.getDisplayName();
            Object translated=overrides==null ? null
                : overrides.rawget("ksh-label:"+item.getFullType());
            if(translated!=null && !item.isCustomName()) {
                if(!(translated instanceof String value)
                    || value.isBlank() || value.length()>512) {
                    throw new IllegalArgumentException("INVALID_LABEL_OVERRIDE");
                }
                label=(String)translated;
            }
            // Never mutate source items while preparing a SQLite snapshot.
            snapshots.add(NativeItemCodec.snapshot(item,category,label));
        }
        return snapshots;
    }

    /**
     * R12: serialize and validate both modes BEFORE any SQL write,
     * then commit all rows together. Vanilla objects remain intact on FAIL.
     */
    public static String depositMixed(String storageId,int capacity,
            KahluaTable stackRows,KahluaTable completeItems) {
        return depositMixedWithOverrides(storageId,capacity,stackRows,completeItems,null);
    }
    public static String depositMixedWithOverrides(String storageId,int capacity,
            KahluaTable stackRows,KahluaTable completeItems,KahluaTable overrides) {
        try {
            String id=R8LiveStore.storage(storageId);
            if(capacity<1 || capacity>1_000_000) {
                throw new IllegalArgumentException("INVALID_CAPACITY");
            }
            var stacks=R8LiveStore.parseStackChanges(stackRows);
            var snapshots=captureSnapshots(completeItems,overrides);
            if(stacks.size()>StorageDatabase.MAX_BATCH
                || snapshots.size()>StorageDatabase.MAX_BATCH) {
                throw new IllegalArgumentException("INVALID_MIXED_BATCH");
            }
            StorageDatabase db=R8LiveStore.database();
            db.createStorage(id,capacity);
            db.setCapacity(id,capacity);
            db.depositMixed(id,stacks,snapshots);
            return "OK";
        } catch(Exception e) {
            return "FAIL:"+e.getClass().getSimpleName()+":"
                +String.valueOf(e.getMessage()).replace('\n',' ').replace('\r',' ');
        }
    }

    public static String deposit(String storageId,int capacity,KahluaTable source) {
        return depositWithOverrides(storageId,capacity,source,null);
    }
    public static String depositWithOverrides(String storageId,int capacity,
            KahluaTable source,KahluaTable overrides) {
        try {
            String id=R8LiveStore.storage(storageId);
            if(capacity<1 || capacity>1_000_000) throw new IllegalArgumentException("INVALID_CAPACITY");
            if(source==null || source.len()<1 || source.len()>StorageDatabase.MAX_BATCH) {
                throw new IllegalArgumentException("INVALID_BATCH");
            }
            List<StorageDatabase.ItemState> snapshots=captureSnapshots(source,overrides);
            // Serialize/validate everything before opening a transaction.
            StorageDatabase db=R8LiveStore.database();
            db.createStorage(id,capacity);
            db.setCapacity(id,capacity);
            db.deposit(id,snapshots);
            return "OK";
        } catch(Exception e) {
            return "FAIL:"+e.getClass().getSimpleName()+":"+String.valueOf(e.getMessage());
        }
    }

    /** R13 one-shot reading of native snapshots without DB changes. */
    private static List<Long> completeIds(KahluaTable rowIds) {
        if(rowIds==null || rowIds.len()<1 || rowIds.len()>StorageDatabase.MAX_BATCH) {
            throw new IllegalArgumentException("INVALID_COMPLETE_BATCH");
        }
        var ids=new ArrayList<Long>();
        var seen=new java.util.HashSet<Long>();
        for(int i=1;i<=rowIds.len();i++) {
            Object raw=rowIds.rawget(i);
            if(!(raw instanceof String key)) {
                throw new IllegalArgumentException("INVALID_COMPLETE_ID");
            }
            long id=parseRowId(key);
            if(!seen.add(id)) throw new IllegalArgumentException("DUPLICATE_COMPLETE_ID");
            ids.add(id);
        }
        return ids;
    }

    private record RestoredBatch(KahluaTable items,
            java.util.Map<Long,byte[]> expectedPayloads) {}

    /** One SQL connection and native restoration for up to 100 snapshots. */
    private static RestoredBatch restoreBatch(StorageDatabase db,String storageId,List<Long> ids)
            throws Exception {
        var out=LuaManager.platform.newTable();
        var expected=new java.util.HashMap<Long,byte[]>();
        long bytes=0;
        int index=1;
        for(Long rowId:ids) {
            var snapshot=db.peekComplete(storageId,rowId);
            byte[] payload=snapshot.state().payload();
            bytes=Math.addExact(bytes,payload.length);
            if(bytes>16L*1024*1024) throw new IllegalArgumentException("BATCH_TOO_LARGE");
            InventoryItem item=restoreVerified(snapshot);
            expected.put(rowId,payload);
            out.rawset((double)index++,item);
        }
        return new RestoredBatch(out,expected);
    }

    public static KahluaTable previewBatch(String storageId,KahluaTable rowIds)
            throws Exception {
        String id=R8LiveStore.storage(storageId);
        var ids=completeIds(rowIds);
        StorageDatabase db=R8LiveStore.database();
        return restoreBatch(db,id,ids).items();
    }

    /**
     * Prepare native objects before SQL commit; then debit all rows together.
     * Return already-instantiated Java objects to Lua (no reserialization or
     * post-commit allocation of inventory objects).
     */
    public static KahluaTable withdrawBatch(String storageId,KahluaTable stackRows,
            KahluaTable rowIds) throws Exception {
        String id=R8LiveStore.storage(storageId);
        var ids=completeIds(rowIds);
        var stacks=stackRows==null || stackRows.len()==0
            ? List.<StorageDatabase.StackDebit>of()
            : R8LiveStore.parseStackDebits(stackRows);
        if(stacks.size()>StorageDatabase.MAX_BATCH
            || ids.size()>StorageDatabase.MAX_BATCH) {
            throw new IllegalArgumentException("INVALID_MIXED_WITHDRAW_BATCH");
        }
        StorageDatabase db=R8LiveStore.database();
        long stackPhysical=0;
        for(var debit:stacks) {
            var current=db.stack(id,debit.mode(),debit.fullType());
            if(current==null || current.units()<debit.units()) {
                throw new java.sql.SQLException("INSUFFICIENT_STACK");
            }
            stackPhysical+=StorageDatabase.physicalCount(debit.mode(),
                debit.units(),current.spec().maxUses());
            if(stackPhysical>StorageDatabase.MAX_STACK_ITEMS) {
                throw new IllegalArgumentException("STACK_BATCH_TOO_LARGE");
            }
        }
        var restored=restoreBatch(db,id,ids);
        db.withdrawMixed(id,stacks,ids,restored.expectedPayloads());
        return restored.items();
    }

    /** Convert bounded group quantities to immutable COMPLETE row IDs.
     * The existing R13 preview/transaction verifies these exact snapshots.
     */
    public static KahluaTable resolveGroups(String storageId,KahluaTable requests)
            throws Exception {
        String id=R8LiveStore.storage(storageId);
        if(requests==null || requests.len()<1 || requests.len()>StorageDatabase.MAX_BATCH)
            throw new IllegalArgumentException("INVALID_GROUP_SELECTION");
        StorageDatabase db=R8LiveStore.database();
        var seen=new java.util.HashSet<String>();
        var ids=new java.util.ArrayList<Long>();
        for(int i=1;i<=requests.len();i++) {
            Object raw=requests.rawget(i);
            if(!(raw instanceof KahluaTable entry))
                throw new IllegalArgumentException("INVALID_GROUP_ENTRY");
            Object key=entry.rawget("key"),n=entry.rawget("quantity");
            if(!(key instanceof String group) || !seen.add(group)
                || !(n instanceof Number amount) || !Double.isFinite(amount.doubleValue())
                || amount.doubleValue()!=Math.floor(amount.doubleValue())
                || amount.doubleValue()<1 || amount.doubleValue()>StorageDatabase.MAX_BATCH)
                throw new IllegalArgumentException("INVALID_GROUP_ENTRY");
            int quantity=((Number)n).intValue();
            if(ids.size()+quantity>StorageDatabase.MAX_BATCH)
                throw new IllegalArgumentException("BATCH_TOO_LARGE");
            ids.addAll(db.resolveStrictGroup(id,group,quantity));
        }
        KahluaTable result=LuaManager.platform.newTable();
        for(int i=0;i<ids.size();i++)
            result.rawset((double)(i+1),Long.toString(ids.get(i)));
        return result;
    }

    /** Read/restore for gameplay weight checks, without touching SQL stock. */
    public static InventoryItem previewOne(String storageId,String key) throws Exception {
        String id=R8LiveStore.storage(storageId);
        long rowId=parseRowId(key);
        StorageDatabase db=R8LiveStore.database();
        return restoreVerified(db.peekComplete(id,rowId));
    }
    private static long parseRowId(String key) {
        if(key==null || !key.matches("[1-9][0-9]{0,15}")) {
            throw new IllegalArgumentException("INVALID_COMPLETE_ID");
        }
        return Long.parseLong(key);
    }
    private static InventoryItem restoreVerified(StorageDatabase.Withdrawn snapshot)
            throws Exception {
        InventoryItem item=NativeItemCodec.restore(snapshot.state().payload(),
            snapshot.state().worldVersion());
        if(!snapshot.state().fullType().equals(item.getFullType())) {
            throw new IllegalStateException("SNAPSHOT_TYPE_MISMATCH");
        }
        return item;
    }

    /**
     * Restore before debit: an old or malformed native BLOB can never be
     * deleted on a failed reconstruction. Caller subsequently inserts the
     * recovered item into the authoritative world container.
     */
    public static InventoryItem withdrawOne(String storageId,String key) throws Exception {
        String id=R8LiveStore.storage(storageId);
        long rowId=parseRowId(key);
        StorageDatabase db=R8LiveStore.database();
        StorageDatabase.Withdrawn snapshot=db.peekComplete(id,rowId);
        InventoryItem restored=restoreVerified(snapshot);
        // Inspect-before-debit is not a general PZ world/SQLite transaction.
        List<StorageDatabase.Withdrawn> debited=db.withdraw(id,List.of(rowId));
        if(debited.size()!=1 || !Arrays.equals(debited.get(0).state().payload(),
            snapshot.state().payload())) {
            // The SQL debit has already committed. Do NOT throw away the
            // verified native item here: that would guarantee item loss.
            // This can only happen if an external writer changed the DB
            // between our preview and the single-row SQL debit.
            System.err.println("[KavalashStorage/R10] SNAPSHOT_CHANGED_AFTER_SQL_COMMIT"
                + " storage=" + id + " row=" + rowId);
        }
        return restored;
    }

    private static KahluaTable catalogRow(StorageDatabase.CatalogRow item) {
        KahluaTable out=LuaManager.platform.newTable();
        out.rawset("key",item.key());
        out.rawset("mode",item.mode());
        out.rawset("fullType",item.fullType());
        out.rawset("label",item.label());
        out.rawset("category",item.category());
        out.rawset("weight",item.weight());
        out.rawset("count",Long.toString(item.units()));
        out.rawset("maxUses",(double)item.maxUses());
        return out;
    }

    /** R11: one SQLite connection per requested catalog page, bounded output. */
    public static KahluaTable catalog(String storageId,int capacity,String search,
            String theme,String subcategory,String sort,boolean descending,
            int size,int offset,KahluaTable ignoredSelectedKeys,
            KahluaTable favoriteTypes) throws Exception {
        String id=R8LiveStore.storage(storageId);
        if(capacity<1 || capacity>1_000_000) throw new IllegalArgumentException("INVALID_CAPACITY");
        var favorites=new java.util.ArrayList<String>();
        if(("favorites".equals(theme) || "sellable".equals(theme)) && favoriteTypes!=null) {
            if("favorites".equals(theme) && favoriteTypes.len()>512) throw new IllegalArgumentException("TOO_MANY_FAVORITES");
            for(int i=1;i<=favoriteTypes.len();i++) {
                Object value=favoriteTypes.rawget(i);
                if(value instanceof String type && type.length()<= ("sellable".equals(theme) ? 256 : 128)) favorites.add(type);
            }
        }
        StorageDatabase db=R8LiveStore.database();
        db.createStorage(id,capacity);
        var page=db.catalogPage(id,search,theme,subcategory,sort,
            descending,size,offset,favorites);
        var result=LuaManager.platform.newTable();
        var rows=LuaManager.platform.newTable();
        int index=1;
        for(var entry:page.rows()) rows.rawset((double)index++,catalogRow(entry));
        result.rawset("rows",rows);
        result.rawset("total",(double)page.total());
        result.rawset("physicalCount",(double)db.stock(id).count());
        return result;
    }


}
