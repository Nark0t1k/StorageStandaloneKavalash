package fr.kavalash.storage.v2;

import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.*;
import java.util.*;

/** SQLite-only engine. All methods are server-side and synchronous, with no PZ world mutations. */
public final class StorageDatabase implements AutoCloseable {
    public static final int SCHEMA_VERSION = 3;
    /** Per-transfer SIMPLE item-unit limit (legacy contract). */
    public static final int MAX_STACK_DELTA = 100_000;
    /** Bounded resource-charge total per CHARGES transfer (200 x 42,000 fits). */
    public static final int MAX_CHARGE_TRANSFER_UNITS = 10_000_000;

    public static int maxTransferUnits(StackMode mode) {
        return mode == StackMode.CHARGES ? MAX_CHARGE_TRANSFER_UNITS : MAX_STACK_DELTA;
    }
    /** Independent limits: 200 SQL stack references, 200 COMPLETE snapshots. */
    public static final int MAX_BATCH = 200;
    /** Bound physical vanilla item mutations even for compact SQL stacks. */
    public static final int MAX_STACK_ITEMS = 1000;
    public static final int MAX_TRANSFER_ITEMS = MAX_BATCH + MAX_STACK_ITEMS;
    public static final int MAX_BLOB_BYTES = 8 * 1024 * 1024;
    public static final int MAX_BATCH_BYTES = 16 * 1024 * 1024;

    public record ItemState(String fullType, String label, String category,
                            double weight, int worldVersion, byte[] payload) {
        public ItemState {
            Objects.requireNonNull(fullType);
            Objects.requireNonNull(label);
            Objects.requireNonNull(category);
            Objects.requireNonNull(payload);
            if (fullType.isBlank() || fullType.length()>256 || label.length() > 512 || category.length() > 128
                    || payload.length == 0 || payload.length > MAX_BLOB_BYTES
                    || worldVersion <= 0 || !Double.isFinite(weight) || weight < 0) {
                throw new IllegalArgumentException("INVALID_ITEM_STATE");
            }
            payload = payload.clone();
        }
        @Override public byte[] payload() { return payload.clone(); }
    }

    public record Stock(int capacity, int count, int upgrades) {}
    public record Withdrawn(long id, ItemState state) {}

    /** SIMPLE units are objects; CHARGES units are integer resource charges. */
    public enum StackMode { SIMPLE, CHARGES }
    public record StackSpec(String fullType, String label, String category,
                            double weight, StackMode mode, int maxUses) {
        public StackSpec {
            Objects.requireNonNull(fullType);
            Objects.requireNonNull(label);
            Objects.requireNonNull(category);
            Objects.requireNonNull(mode);
            if (fullType.isBlank() || fullType.length()>256 || label.length()>512 || category.length()>128
                    || maxUses <= 0 || (mode == StackMode.SIMPLE && maxUses != 1)
                    || !Double.isFinite(weight) || weight < 0) {
                throw new IllegalArgumentException("INVALID_STACK_SPEC");
            }
        }
    }
    public record StackRow(StackSpec spec, long units, long physicalCount) {}

    private final Connection db;
    private boolean closed;

    public StorageDatabase(Path path) throws Exception {
        Objects.requireNonNull(path);
        Path absolute = path.toAbsolutePath().normalize();
        if (absolute.getParent() != null) Files.createDirectories(absolute.getParent());
        Class.forName("org.sqlite.JDBC");
        db = DriverManager.getConnection("jdbc:sqlite:" + absolute);
        try (Statement s = db.createStatement()) {
            s.execute("PRAGMA foreign_keys=ON");
            s.execute("PRAGMA busy_timeout=3000");
            s.execute("PRAGMA journal_mode=WAL");
            s.execute("PRAGMA synchronous=FULL");
            s.execute("CREATE TABLE IF NOT EXISTS schema_info (version INTEGER NOT NULL)");
        }
        try (Statement s = db.createStatement(); ResultSet r = s.executeQuery("SELECT version FROM schema_info")) {
            if (r.next()) {
                if (r.getInt(1) != SCHEMA_VERSION) throw new SQLException("UNSUPPORTED_SCHEMA_VERSION");
            } else {
                try (PreparedStatement insert = db.prepareStatement("INSERT INTO schema_info(version) VALUES(?)")) {
                    insert.setInt(1, SCHEMA_VERSION); insert.executeUpdate();
                }
            }
        }
        try (Statement s = db.createStatement()) {
            s.execute("CREATE TABLE IF NOT EXISTS storages (id TEXT PRIMARY KEY, capacity INTEGER NOT NULL CHECK(capacity >= 0), upgrades INTEGER NOT NULL DEFAULT 0)");
            s.execute("CREATE TABLE IF NOT EXISTS objects (id INTEGER PRIMARY KEY, storage_id TEXT NOT NULL REFERENCES storages(id), full_type TEXT NOT NULL, label TEXT NOT NULL, category TEXT NOT NULL, weight REAL NOT NULL, world_version INTEGER NOT NULL, payload BLOB NOT NULL)");
            s.execute("CREATE INDEX IF NOT EXISTS idx_objects_storage_label ON objects(storage_id, label, id)");
            s.execute("CREATE INDEX IF NOT EXISTS idx_objects_storage_category ON objects(storage_id, category, id)");
            s.execute("CREATE TABLE IF NOT EXISTS stacks (storage_id TEXT NOT NULL REFERENCES storages(id), mode TEXT NOT NULL CHECK(mode IN ('SIMPLE','CHARGES')), full_type TEXT NOT NULL, label TEXT NOT NULL, category TEXT NOT NULL, weight REAL NOT NULL, max_uses INTEGER NOT NULL CHECK(max_uses>0), units INTEGER NOT NULL CHECK(units>0), PRIMARY KEY (storage_id,mode,full_type))");
            s.execute("CREATE INDEX IF NOT EXISTS idx_stacks_storage_label ON stacks(storage_id,label,full_type)");
        }
        // Additive SQLite metadata columns: older JARs ignore these fields.
        // Keep schema version 3 and all original item BLOBs untouched.
        boolean signature=false,checked=false,groupVersion=false;
        try(Statement s=db.createStatement();
            ResultSet r=s.executeQuery("PRAGMA table_info(objects)")) {
            while(r.next()) {
                if("group_sig".equals(r.getString("name"))) signature=true;
                if("group_checked".equals(r.getString("name"))) checked=true;
                if("group_version".equals(r.getString("name"))) groupVersion=true;
            }
        }
        try(Statement s=db.createStatement()) {
            if(!signature) s.execute("ALTER TABLE objects ADD COLUMN group_sig TEXT");
            if(!checked) s.execute(
                "ALTER TABLE objects ADD COLUMN group_checked INTEGER NOT NULL DEFAULT 0");
            // R20 signatures replace all earlier policies.
            // Default 1 makes older rows eligible for bounded recheck.
            if(!groupVersion) s.execute(
                "ALTER TABLE objects ADD COLUMN group_version INTEGER NOT NULL DEFAULT 1");
            s.execute("DROP INDEX IF EXISTS idx_objects_group_recheck");
            s.execute("CREATE INDEX IF NOT EXISTS idx_objects_group_r20_pending"
                +" ON objects(id) WHERE group_checked=1 AND group_version<3");
            // Recheck only pre-R21 EngineParts rows: no full COMPLETE rescan.
            s.execute("CREATE INDEX IF NOT EXISTS idx_objects_engine_parts_r21_pending"
                +" ON objects(id) WHERE full_type='Base.EngineParts'"
                +" AND group_checked=1 AND group_version<4");
            s.execute("CREATE INDEX IF NOT EXISTS idx_objects_storage_group"
                +" ON objects(storage_id,group_sig,id)");
            s.execute("CREATE INDEX IF NOT EXISTS idx_objects_group_pending"
                +" ON objects(group_checked,id)");
        }
    }

    /** Bounded R20 backfill plus targeted R21 recheck for historical EngineParts. */
    public synchronized int backfillStrictGroups(int limit) throws SQLException {
        if(limit<1 || limit>16) throw new IllegalArgumentException("INVALID_BACKFILL_LIMIT");
        record Old(long id,String type,String label,String category,double weight,
                   int version,byte[] bytes) {}
        List<Old> batch=new ArrayList<>();
        // First unfinished rows, then only historical EngineParts (R21),
        // then remaining R18/R19 signatures. Each row is selected at most once.
        for(int phase=0;phase<3 && batch.size()<limit;phase++) {
            String condition=phase==0 ? "group_checked=0"
                : phase==1 ? "full_type='Base.EngineParts' AND group_checked=1 AND group_version<4"
                : "group_checked=1 AND group_version<3 AND full_type<>'Base.EngineParts'";
            String source=phase==0 ? "objects INDEXED BY idx_objects_group_pending"
                : phase==1 ? "objects INDEXED BY idx_objects_engine_parts_r21_pending"
                : "objects INDEXED BY idx_objects_group_r20_pending";
            try(PreparedStatement p=db.prepareStatement(
                "SELECT id,full_type,label,category,weight,world_version,"
                +" CASE WHEN length(payload)<=65536 THEN payload ELSE NULL END"
                +" AS payload FROM "+source+" WHERE "+condition
                +" ORDER BY id LIMIT ?")) {
                p.setInt(1,limit-batch.size());
                try(ResultSet r=p.executeQuery()) {
                    while(r.next()) batch.add(new Old(r.getLong(1),r.getString(2),
                        r.getString(3),r.getString(4),r.getDouble(5),r.getInt(6),
                        r.getBytes(7)));
                }
            }
        }
        if(batch.isEmpty()) {
            // Read-only, opt-in investigation of still-ungrouped COMPLETE rows.
            // Runs once when Lua's bounded historical backfill completes.
            if(Boolean.getBoolean("kavalash.storage.r18Diagnostics"))
                logStrictGroupDiagnostics();
            return -1;
        }
        db.setAutoCommit(false);
        try(PreparedStatement update=db.prepareStatement(
            "UPDATE objects SET group_sig=?,group_checked=1,"
            +"group_version=CASE WHEN full_type='Base.EngineParts' THEN 4 ELSE 3 END"
            +" WHERE id=? AND (group_checked=0 OR (group_checked=1"
            +" AND (group_version<3 OR (full_type='Base.EngineParts'"
            +" AND group_version<4))))")) {
            for(Old old:batch) {
                String key=null;
                try {
                    key=NativeItemCodec.strictGroupKey(new ItemState(
                        old.type(),old.label(),old.category(),old.weight(),
                        old.version(),old.bytes()));
                } catch(RuntimeException ignored) { /* stay individual */ }
                update.setString(1,key);update.setLong(2,old.id());
                update.executeUpdate();
            }
            db.commit();
        } catch(SQLException | RuntimeException error) {
            try {db.rollback();} catch(SQLException rollback) {error.addSuppressed(rollback);}
            throw error;
        } finally {db.setAutoCommit(true);}
        return batch.size();
    }

    /**
     * Read-only R18 diagnosis: at most three unmatched snapshots of each of
     * the two reported vanilla types. No SQL updates, no blob dumps, no
     * live-inventory scans, and no overhead unless explicitly enabled.
     */
    private void logStrictGroupDiagnostics() {
        for(String fullType:List.of("Base.Crowbar","Base.MetalBar")) {
            int found=0;
            try(PreparedStatement p=db.prepareStatement(
                "SELECT id,full_type,label,category,weight,world_version,"
                +" CASE WHEN length(payload)<=65536 THEN payload ELSE NULL END,"
                +" length(payload) FROM objects WHERE group_checked=1"
                +" AND group_sig IS NULL AND full_type=? ORDER BY id LIMIT 3")) {
                p.setString(1,fullType);
                try(ResultSet r=p.executeQuery()) {
                    while(r.next()) {
                        found++;
                        long rowId=r.getLong(1);
                        byte[] bytes=r.getBytes(7);
                        String reason;
                        if(bytes==null) {
                            reason="PAYLOAD_ABOVE_64K";
                        } else {
                            try {
                                reason=NativeItemCodec.diagnoseStrictGroupKey(
                                    new ItemState(r.getString(2),r.getString(3),
                                        r.getString(4),r.getDouble(5),
                                        r.getInt(6),bytes));
                            } catch(RuntimeException error) {
                                reason="INVALID_ITEM_STATE:"
                                    +error.getClass().getSimpleName();
                            }
                        }
                        System.out.println("[Kavalash_Storage/R18_DIAG] type="
                            +fullType+" id="+rowId+" bytes="+r.getLong(8)
                            +" reason="+reason);
                    }
                }
                if(found==0) System.out.println(
                    "[Kavalash_Storage/R18_DIAG] type="+fullType
                    +" no unmatched signatures in first query");
            } catch(SQLException error) {
                // Diagnosis must never block startup or persistence.
                System.out.println("[Kavalash_Storage/R18_DIAG] type="
                    +fullType+" query_failed="
                    +error.getClass().getSimpleName());
            }
        }
    }

    /** Expand a visible COMPLETE group into the exact native object IDs. */
    public synchronized List<Long> resolveStrictGroup(String storage,String key,int count)
            throws SQLException {
        storageId(storage);
        if(key==null || !key.matches("group:[0-9a-f]{64}")
            || count<1 || count>MAX_BATCH)
            throw new IllegalArgumentException("INVALID_GROUP_REQUEST");
        List<Long> ids=new ArrayList<>(count);
        try(PreparedStatement q=db.prepareStatement(
            "SELECT id FROM objects WHERE storage_id=? AND group_checked=1"
            +" AND group_sig=? ORDER BY id LIMIT ?")) {
            q.setString(1,storage);q.setString(2,key.substring(6));q.setInt(3,count);
            try(ResultSet r=q.executeQuery()) {
                while(r.next()) ids.add(r.getLong(1));
            }
        }
        if(ids.size()!=count) throw new SQLException("GROUP_STOCK_CHANGED");
        return List.copyOf(ids);
    }

    private static void storageId(String id) {
        if (id == null || id.isBlank() || id.length() > 128) throw new IllegalArgumentException("INVALID_STORAGE_ID");
    }

    public synchronized void createStorage(String id, int capacity) throws SQLException {
        storageId(id);
        if (capacity < 1) throw new IllegalArgumentException("INVALID_CAPACITY");
        try (PreparedStatement s = db.prepareStatement("INSERT OR IGNORE INTO storages(id,capacity,upgrades) VALUES(?,?,0)")) {
            s.setString(1,id); s.setInt(2,capacity); s.executeUpdate();
        }
    }

    /** Read-only release guard. Both COMPLETE rows and SIMPLE/CHARGES units count.
     *  Never creates a storage row and does not deserialize items. */
    public synchronized boolean hasStoredItems(String id) throws SQLException {
        storageId(id);
        try (PreparedStatement q = db.prepareStatement(
                "SELECT EXISTS(SELECT 1 FROM objects WHERE storage_id=? LIMIT 1) " +
                "OR EXISTS(SELECT 1 FROM stacks WHERE storage_id=? AND units>0 LIMIT 1)")) {
            q.setString(1,id);
            q.setString(2,id);
            try (ResultSet r=q.executeQuery()) {
                if (!r.next()) throw new SQLException("STORAGE_STATUS_UNAVAILABLE");
                return r.getInt(1) != 0;
            }
        }
    }

    public synchronized Stock stock(String id) throws SQLException {
        storageId(id);
        try (PreparedStatement s = db.prepareStatement("SELECT capacity,upgrades,(SELECT count(*) FROM objects WHERE storage_id=?) + (SELECT COALESCE(SUM(CASE WHEN mode='SIMPLE' THEN units ELSE 1+(units-1)/max_uses END),0) FROM stacks WHERE storage_id=?) FROM storages WHERE id=?")) {
            s.setString(1,id);s.setString(2,id);s.setString(3,id);
            try (ResultSet r=s.executeQuery()) {
                if (!r.next()) throw new SQLException("UNKNOWN_STORAGE");
                return new Stock(r.getInt(1),Math.toIntExact(r.getLong(3)),r.getInt(2));
            }
        }
    }

    /** R8 DEV: match the safehouse upgrade capacity without incrementing levels. */
    public synchronized void setCapacity(String id, int capacity) throws SQLException {
        storageId(id);
        if (capacity < 1 || capacity > 1_000_000) {
            throw new IllegalArgumentException("INVALID_CAPACITY");
        }
        Stock current = stock(id);
        if (capacity < current.count()) throw new SQLException("CAPACITY_BELOW_STOCK");
        try (PreparedStatement q = db.prepareStatement(
                "UPDATE storages SET capacity=? WHERE id=?")) {
            q.setInt(1,capacity);q.setString(2,id);
            if(q.executeUpdate()!=1) throw new SQLException("UNKNOWN_STORAGE");
        }
    }

    /** Return aggregate metadata only; never instantiate game items for a listing. */
    public synchronized StackRow stack(String storage, StackMode mode, String fullType) throws SQLException {
        storageId(storage);
        Objects.requireNonNull(mode);
        if (fullType == null || fullType.isBlank()) throw new IllegalArgumentException("INVALID_FULL_TYPE");
        try (PreparedStatement s=db.prepareStatement(
                "SELECT label,category,weight,max_uses,units FROM stacks WHERE storage_id=? AND mode=? AND full_type=?")) {
            s.setString(1,storage);s.setString(2,mode.name());s.setString(3,fullType);
            try (ResultSet r=s.executeQuery()) {
                if (!r.next()) return null;
                int max=r.getInt(4);
                long units=r.getLong(5);
                return new StackRow(
                    new StackSpec(fullType,r.getString(1),r.getString(2),r.getDouble(3),mode,max),
                    units,physicalCount(mode,units,max));
            }
        }
    }

    public static long physicalCount(StackMode mode,long units,int maxUses) {
        Objects.requireNonNull(mode);
        return mode == StackMode.SIMPLE ? units : StorageChargeMath.physicalCount(units,maxUses);
    }

    /** R7: one SQL transaction for a bounded, potentially multi-type Lua-approved batch. */
    public record StackChange(StackSpec spec, long units) {}
    public record StackDebit(StackMode mode, String fullType, long units) {}

    /**
     * Persist a complete SIMPLE/CHARGES batch atomically. The Lua server must
     * classify/inspect inventory items before calling this method; no vanilla
     * objects are changed here. Duplicate keys are consolidated before SQL.
     */
    public synchronized List<StackRow> depositStacks(String storage, List<StackChange> changes)
            throws SQLException {
        storageId(storage);
        Objects.requireNonNull(changes);
        if (changes.isEmpty() || changes.size() > MAX_BATCH) {
            throw new IllegalArgumentException("INVALID_BATCH");
        }
        Map<String,StackChange> aggregated=new LinkedHashMap<>();
        for (StackChange input:changes) {
            if(input==null || input.spec()==null || input.units()<1
                || input.units()>maxTransferUnits(input.spec().mode())) {
                throw new IllegalArgumentException("INVALID_STACK_CHANGE");
            }
            StackSpec spec=input.spec();
            String key=spec.mode().name()+"\0"+spec.fullType();
            StackChange old=aggregated.get(key);
            if(old==null) {
                aggregated.put(key,input);
            } else {
                if (old.spec().maxUses()!=spec.maxUses()) {
                    throw new IllegalArgumentException("INCONSISTENT_MAX_USES");
                }
                long units=Math.addExact(old.units(),input.units());
                if(units>maxTransferUnits(old.spec().mode()))
                    throw new IllegalArgumentException("INVALID_STACK_DELTA");
                aggregated.put(key,new StackChange(old.spec(),units));
            }
        }
        db.setAutoCommit(false);
        try {
            Stock available=stock(storage);
            long nextCount=available.count();
            List<StackRow> resulting=new ArrayList<>(aggregated.size());
            for(StackChange change:aggregated.values()) {
                StackSpec spec=change.spec();
                StackRow before=stack(storage,spec.mode(),spec.fullType());
                if(before!=null && before.spec().maxUses()!=spec.maxUses()) {
                    throw new SQLException("MAX_USES_CHANGED");
                }
                long oldUnits=before==null ? 0L : before.units();
                long newUnits=Math.addExact(oldUnits,change.units());
                long oldCount=physicalCount(spec.mode(),oldUnits,spec.maxUses());
                long newCount=physicalCount(spec.mode(),newUnits,spec.maxUses());
                nextCount=Math.addExact(nextCount,newCount-oldCount);
                resulting.add(new StackRow(before==null ? spec : before.spec(),
                        newUnits,newCount));
            }
            if(nextCount>available.capacity()) throw new SQLException("STORAGE_FULL");
            for(StackRow row:resulting) {
                StackSpec spec=row.spec();
                StackRow before=stack(storage,spec.mode(),spec.fullType());
                if(before==null) {
                    try(PreparedStatement insert=db.prepareStatement(
                        "INSERT INTO stacks(storage_id,mode,full_type,label,category,weight,max_uses,units) VALUES(?,?,?,?,?,?,?,?)")) {
                        insert.setString(1,storage);insert.setString(2,spec.mode().name());
                        insert.setString(3,spec.fullType());insert.setString(4,spec.label());
                        insert.setString(5,spec.category());insert.setDouble(6,spec.weight());
                        insert.setInt(7,spec.maxUses());insert.setLong(8,row.units());
                        insert.executeUpdate();
                    }
                } else {
                    try(PreparedStatement update=db.prepareStatement(
                        "UPDATE stacks SET units=? WHERE storage_id=? AND mode=? AND full_type=?")) {
                        update.setLong(1,row.units());update.setString(2,storage);
                        update.setString(3,spec.mode().name());update.setString(4,spec.fullType());
                        if(update.executeUpdate()!=1) throw new SQLException("STACK_CHANGED");
                    }
                }
            }
            db.commit();
            return List.copyOf(resulting);
        } catch(SQLException|RuntimeException error) {
            try { db.rollback(); } catch(SQLException rollback) { error.addSuppressed(rollback); }
            throw error;
        } finally { db.setAutoCommit(true); }
    }

    /**
     * Remove several SIMPLE/CHARGES rows together, or remove none.
     * Return the *withdrawn* amounts, not the remaining balances.
     */
    public synchronized List<StackRow> withdrawStacks(String storage, List<StackDebit> debits)
            throws SQLException {
        storageId(storage);
        Objects.requireNonNull(debits);
        if(debits.isEmpty() || debits.size()>MAX_BATCH) {
            throw new IllegalArgumentException("INVALID_BATCH");
        }
        Map<String,StackDebit> aggregated=new LinkedHashMap<>();
        for(StackDebit input:debits) {
            if(input==null || input.mode()==null || input.fullType()==null
                || input.fullType().isBlank() || input.units()<1
                || input.units()>maxTransferUnits(input.mode())) {
                throw new IllegalArgumentException("INVALID_STACK_DEBIT");
            }
            String key=input.mode().name()+"\0"+input.fullType();
            StackDebit old=aggregated.get(key);
            if(old==null) {
                aggregated.put(key,input);
            } else {
                long units=Math.addExact(old.units(),input.units());
                if(units>maxTransferUnits(old.mode()))
                    throw new IllegalArgumentException("INVALID_STACK_DELTA");
                aggregated.put(key,new StackDebit(old.mode(),old.fullType(),units));
            }
        }
        db.setAutoCommit(false);
        try {
            List<StackRow> withdrawn=new ArrayList<>(aggregated.size());
            for(StackDebit debit:aggregated.values()) {
                StackRow row=stack(storage,debit.mode(),debit.fullType());
                if(row==null || row.units()<debit.units()) {
                    throw new SQLException("INSUFFICIENT_STACK");
                }
                withdrawn.add(new StackRow(row.spec(),debit.units(),
                    physicalCount(debit.mode(),debit.units(),row.spec().maxUses())));
            }
            for(StackRow row:withdrawn) {
                StackSpec spec=row.spec();
                StackRow existing=stack(storage,spec.mode(),spec.fullType());
                long remaining=existing.units()-row.units();
                if(remaining==0) {
                    try(PreparedStatement delete=db.prepareStatement(
                        "DELETE FROM stacks WHERE storage_id=? AND mode=? AND full_type=?")) {
                        delete.setString(1,storage);delete.setString(2,spec.mode().name());
                        delete.setString(3,spec.fullType());
                        if(delete.executeUpdate()!=1) throw new SQLException("STACK_CHANGED");
                    }
                } else {
                    try(PreparedStatement update=db.prepareStatement(
                        "UPDATE stacks SET units=? WHERE storage_id=? AND mode=? AND full_type=?")) {
                        update.setLong(1,remaining);update.setString(2,storage);
                        update.setString(3,spec.mode().name());update.setString(4,spec.fullType());
                        if(update.executeUpdate()!=1) throw new SQLException("STACK_CHANGED");
                    }
                }
            }
            db.commit();
            return List.copyOf(withdrawn);
        } catch(SQLException|RuntimeException error) {
            try { db.rollback(); } catch(SQLException rollback) { error.addSuppressed(rollback); }
            throw error;
        } finally { db.setAutoCommit(true); }
    }

    /**
     * R12 DEV: one transaction for SIMPLE/CHARGES aggregates AND COMPLETE
     * snapshots. No calls into PZ world state; the Lua server must validate
     * the items and remove them only after this commit succeeds.
     *
     * Never call depositStacks() or deposit() from here: both commit their
     * own transactions and would allow a half-written mixed batch.
     */
    public synchronized void depositMixed(String storage,
            List<StackChange> changes,List<ItemState> snapshots) throws SQLException {
        storageId(storage);
        Objects.requireNonNull(changes);
        Objects.requireNonNull(snapshots);
        if(changes.isEmpty() || snapshots.isEmpty()
            || changes.size()>MAX_BATCH || snapshots.size()>MAX_BATCH) {
            throw new IllegalArgumentException("INVALID_MIXED_BATCH");
        }
        long bytes=0;
        for(ItemState state:snapshots) {
            bytes=Math.addExact(bytes,Objects.requireNonNull(state).payload().length);
            if(bytes>MAX_BATCH_BYTES) throw new IllegalArgumentException("BATCH_TOO_LARGE");
        }
        Map<String,StackChange> aggregate=new LinkedHashMap<>();
        for(StackChange change:changes) {
            if(change==null || change.spec()==null || change.units()<1
                || change.units()>maxTransferUnits(change.spec().mode())) {
                throw new IllegalArgumentException("INVALID_STACK_CHANGE");
            }
            StackSpec spec=change.spec();
            String key=spec.mode().name()+"\0"+spec.fullType();
            StackChange existing=aggregate.get(key);
            if(existing==null) {
                aggregate.put(key,change);
            } else {
                if(existing.spec().maxUses()!=spec.maxUses()) {
                    throw new IllegalArgumentException("INCONSISTENT_MAX_USES");
                }
                long next=Math.addExact(existing.units(),change.units());
                if(next>maxTransferUnits(existing.spec().mode()))
                    throw new IllegalArgumentException("INVALID_STACK_DELTA");
                aggregate.put(key,new StackChange(existing.spec(),next));
            }
        }
        db.setAutoCommit(false);
        try {
            Stock current=stock(storage);
            long physical=(long)current.count()+snapshots.size();
            List<StackRow> updates=new ArrayList<>(aggregate.size());
            for(StackChange change:aggregate.values()) {
                StackSpec spec=change.spec();
                StackRow before=stack(storage,spec.mode(),spec.fullType());
                if(before!=null && before.spec().maxUses()!=spec.maxUses()) {
                    throw new SQLException("MAX_USES_CHANGED");
                }
                long oldUnits=before==null?0:before.units();
                long nextUnits=Math.addExact(oldUnits,change.units());
                physical=Math.addExact(physical,
                    physicalCount(spec.mode(),nextUnits,spec.maxUses())
                    -physicalCount(spec.mode(),oldUnits,spec.maxUses()));
                updates.add(new StackRow(before==null?spec:before.spec(),nextUnits,
                    physicalCount(spec.mode(),nextUnits,spec.maxUses())));
            }
            if(physical>current.capacity()) throw new SQLException("STORAGE_FULL");

            for(StackRow row:updates) {
                StackSpec spec=row.spec();
                StackRow before=stack(storage,spec.mode(),spec.fullType());
                if(before==null) {
                    try(PreparedStatement p=db.prepareStatement(
                        "INSERT INTO stacks(storage_id,mode,full_type,label,category,weight,max_uses,units) VALUES(?,?,?,?,?,?,?,?)")) {
                        p.setString(1,storage);p.setString(2,spec.mode().name());
                        p.setString(3,spec.fullType());p.setString(4,spec.label());
                        p.setString(5,spec.category());p.setDouble(6,spec.weight());
                        p.setInt(7,spec.maxUses());p.setLong(8,row.units());
                        p.executeUpdate();
                    }
                } else {
                    try(PreparedStatement p=db.prepareStatement(
                        "UPDATE stacks SET units=? WHERE storage_id=? AND mode=? AND full_type=?")) {
                        p.setLong(1,row.units());p.setString(2,storage);
                        p.setString(3,spec.mode().name());p.setString(4,spec.fullType());
                        if(p.executeUpdate()!=1) throw new SQLException("STACK_CHANGED");
                    }
                }
            }
            try(PreparedStatement p=db.prepareStatement(
                    "INSERT INTO objects(storage_id,full_type,label,category,weight,world_version,payload,group_sig,group_checked,group_version) VALUES(?,?,?,?,?,?,?,?,1,?)")) {
                for(ItemState item:snapshots) {
                    p.setString(1,storage);p.setString(2,item.fullType());
                    p.setString(3,item.label());p.setString(4,item.category());
                    p.setDouble(5,item.weight());p.setInt(6,item.worldVersion());
                    p.setBytes(7,item.payload());
                    p.setString(8,NativeItemCodec.strictGroupKey(item));
                    p.setInt(9,"Base.EngineParts".equals(item.fullType()) ? 4 : 3);
                    p.executeUpdate();
                }
            }
            db.commit();
        } catch(SQLException|RuntimeException failure) {
            try { db.rollback(); }
            catch(SQLException rollback) { failure.addSuppressed(rollback); }
            throw failure;
        } finally {
            db.setAutoCommit(true);
        }
    }

    public synchronized List<Long> deposit(String id, List<ItemState> items) throws SQLException {
        storageId(id);
        Objects.requireNonNull(items);
        if (items.isEmpty() || items.size() > MAX_BATCH) throw new IllegalArgumentException("INVALID_BATCH");
        long totalBytes=0;
        for (ItemState item : items) {
            totalBytes+=Objects.requireNonNull(item).payload().length;
            if (totalBytes>MAX_BATCH_BYTES) throw new IllegalArgumentException("BATCH_TOO_LARGE");
        }
        db.setAutoCommit(false);
        try {
            Stock stock=stock(id);
            if (stock.count() + items.size() > stock.capacity()) throw new SQLException("STORAGE_FULL");
            List<Long> ids = new ArrayList<>(items.size());
            try (PreparedStatement s=db.prepareStatement("INSERT INTO objects(storage_id,full_type,label,category,weight,world_version,payload,group_sig,group_checked,group_version) VALUES(?,?,?,?,?,?,?,?,1,?)")) {
                for (ItemState item : items) {
                    s.setString(1,id);s.setString(2,item.fullType());s.setString(3,item.label());
                    s.setString(4,item.category());s.setDouble(5,item.weight());
                    s.setInt(6,item.worldVersion());s.setBytes(7,item.payload());
                    s.setString(8,NativeItemCodec.strictGroupKey(item));
                    s.setInt(9,"Base.EngineParts".equals(item.fullType()) ? 4 : 3);
                    s.executeUpdate();
                    try (Statement last=db.createStatement();ResultSet r=last.executeQuery("SELECT last_insert_rowid()")) {
                        if (!r.next()) throw new SQLException("NO_INSERT_ID");
                        ids.add(r.getLong(1));
                    }
                }
            }
            db.commit();
            return ids;
        } catch (SQLException|RuntimeException failure) {
            try {db.rollback();} catch (SQLException rollback) {failure.addSuppressed(rollback);}
            throw failure;
        } finally {
            db.setAutoCommit(true);
        }
    }

    /**
     * R10: read a COMPLETE snapshot without deleting it. Must be restored and
     * validated before the caller attempts the irreversible SQL debit.
     * Returns the native worldVersion and an owned copy of the payload.
     */
    public synchronized Withdrawn peekComplete(String storage, long rowId) throws SQLException {
        storageId(storage);
        if (rowId <= 0) throw new IllegalArgumentException("INVALID_ROW_ID");
        try (PreparedStatement s=db.prepareStatement(
                "SELECT full_type,label,category,weight,world_version,payload FROM objects WHERE storage_id=? AND id=?")) {
            s.setString(1,storage);
            s.setLong(2,rowId);
            try (ResultSet r=s.executeQuery()) {
                if (!r.next()) throw new SQLException("ITEM_NOT_FOUND");
                ItemState state=new ItemState(r.getString(1),r.getString(2),
                    r.getString(3),r.getDouble(4),r.getInt(5),r.getBytes(6));
                return new Withdrawn(rowId,state);
            }
        }
    }

    public synchronized List<Withdrawn> withdraw(String id, List<Long> ids) throws SQLException {
        storageId(id);
        Objects.requireNonNull(ids);
        if (ids.isEmpty() || ids.size()>MAX_BATCH || new HashSet<>(ids).size()!=ids.size()) {
            throw new IllegalArgumentException("INVALID_SELECTION");
        }
        db.setAutoCommit(false);
        try {
            List<Withdrawn> result=new ArrayList<>();
            try (PreparedStatement read=db.prepareStatement("SELECT full_type,label,category,weight,world_version,payload FROM objects WHERE storage_id=? AND id=?");
                 PreparedStatement delete=db.prepareStatement("DELETE FROM objects WHERE storage_id=? AND id=?")) {
                for (Long rowId:ids) {
                    if (rowId == null || rowId <= 0) throw new IllegalArgumentException("INVALID_ROW_ID");
                    read.setString(1,id);read.setLong(2,rowId);
                    try (ResultSet r=read.executeQuery()) {
                        if (!r.next()) throw new SQLException("ITEM_NOT_FOUND");
                        ItemState state=new ItemState(r.getString(1),r.getString(2),r.getString(3),r.getDouble(4),r.getInt(5),r.getBytes(6));
                        result.add(new Withdrawn(rowId,state));
                    }
                    delete.setString(1,id);delete.setLong(2,rowId);
                    if (delete.executeUpdate()!=1) throw new SQLException("CONCURRENT_WITHDRAW");
                }
            }
            db.commit();return result;
        } catch (SQLException|RuntimeException failure) {
            try {db.rollback();} catch(SQLException rollback) {failure.addSuppressed(rollback);}
            throw failure;
        } finally { db.setAutoCommit(true); }
    }


    /** R13 withdrawal of stacks AND exact native snapshots in one SQL commit. */
    public record MixedWithdrawal(List<StackRow> stacks,List<Withdrawn> complete) {}

    /**
     * R13 DEV: reconstructed COMPLETE objects must be verified by the Java
     * bridge before calling this method. expectedPayloads pins the exact
     * snapshots that were restored; any intervening change aborts the whole
     * transaction rather than returning the wrong physical item.
     */
    public synchronized MixedWithdrawal withdrawMixed(String storage,
            List<StackDebit> debits,List<Long> ids,
            Map<Long,byte[]> expectedPayloads) throws SQLException {
        storageId(storage);
        Objects.requireNonNull(debits);
        Objects.requireNonNull(ids);
        Objects.requireNonNull(expectedPayloads);
        if(debits.size()+ids.size()<1
            || debits.size()>MAX_BATCH || ids.size()>MAX_BATCH
            || new HashSet<>(ids).size()!=ids.size()
            || expectedPayloads.size()!=ids.size()) {
            throw new IllegalArgumentException("INVALID_MIXED_WITHDRAW_BATCH");
        }
        Set<String> seen=new HashSet<>();
        for(StackDebit debit:debits) {
            if(debit==null || debit.mode()==null || debit.fullType()==null
                || debit.fullType().isBlank()
                || debit.units()<1 || debit.units()>maxTransferUnits(debit.mode())
                || !seen.add(debit.mode().name()+"\0"+debit.fullType())) {
                throw new IllegalArgumentException("INVALID_MIXED_STACK_DEBIT");
            }
        }
        for(Long id:ids) {
            if(id==null || id<=0 || !expectedPayloads.containsKey(id)
                || expectedPayloads.get(id)==null) {
                throw new IllegalArgumentException("INVALID_MIXED_ROW_ID");
            }
        }
        db.setAutoCommit(false);
        try {
            List<StackRow> stacks=new ArrayList<>();
            long stackItems=0;
            for(StackDebit debit:debits) {
                StackRow existing=stack(storage,debit.mode(),debit.fullType());
                if(existing==null || existing.units()<debit.units()) {
                    throw new SQLException("INSUFFICIENT_STACK");
                }
                long physical=physicalCount(debit.mode(),debit.units(),
                    existing.spec().maxUses());
                stackItems=Math.addExact(stackItems,physical);
                if(stackItems>MAX_STACK_ITEMS) {
                    throw new IllegalArgumentException("STACK_BATCH_TOO_LARGE");
                }
                stacks.add(new StackRow(existing.spec(),debit.units(),physical));
            }
            List<Withdrawn> complete=new ArrayList<>();
            try(PreparedStatement read=db.prepareStatement(
                "SELECT full_type,label,category,weight,world_version,payload"
                +" FROM objects WHERE storage_id=? AND id=?")) {
                for(Long rowId:ids) {
                    read.setString(1,storage);read.setLong(2,rowId);
                    try(ResultSet r=read.executeQuery()) {
                        if(!r.next()) throw new SQLException("ITEM_NOT_FOUND");
                        ItemState state=new ItemState(r.getString(1),r.getString(2),
                            r.getString(3),r.getDouble(4),r.getInt(5),r.getBytes(6));
                        if(!Arrays.equals(state.payload(),expectedPayloads.get(rowId))) {
                            throw new SQLException("SNAPSHOT_CHANGED");
                        }
                        complete.add(new Withdrawn(rowId,state));
                    }
                }
            }
            // Do not commit partial changes if a later DELETE fails.
            for(StackRow row:stacks) {
                StackSpec spec=row.spec();
                StackRow existing=stack(storage,spec.mode(),spec.fullType());
                long remaining=existing.units()-row.units();
                if(remaining==0) {
                    try(PreparedStatement p=db.prepareStatement(
                        "DELETE FROM stacks WHERE storage_id=? AND mode=? AND full_type=?")) {
                        p.setString(1,storage);p.setString(2,spec.mode().name());
                        p.setString(3,spec.fullType());
                        if(p.executeUpdate()!=1) throw new SQLException("STACK_CHANGED");
                    }
                } else {
                    try(PreparedStatement p=db.prepareStatement(
                        "UPDATE stacks SET units=? WHERE storage_id=? AND mode=? AND full_type=?")) {
                        p.setLong(1,remaining);p.setString(2,storage);
                        p.setString(3,spec.mode().name());p.setString(4,spec.fullType());
                        if(p.executeUpdate()!=1) throw new SQLException("STACK_CHANGED");
                    }
                }
            }
            try(PreparedStatement delete=db.prepareStatement(
                    "DELETE FROM objects WHERE storage_id=? AND id=?")) {
                for(Long rowId:ids) {
                    delete.setString(1,storage);delete.setLong(2,rowId);
                    if(delete.executeUpdate()!=1) throw new SQLException("CONCURRENT_WITHDRAW");
                }
            }
            db.commit();
            return new MixedWithdrawal(List.copyOf(stacks),List.copyOf(complete));
        } catch(SQLException|RuntimeException failure) {
            try {db.rollback();} catch(SQLException rollback) {failure.addSuppressed(rollback);}
            throw failure;
        } finally {
            db.setAutoCommit(true);
        }
    }


    /** R11 mixed SQLite catalog: bounded, metadata-only, never deserialize blobs. */
    public record CatalogRow(String key,String mode,String fullType,String label,
                             String category,double weight,long units,int maxUses) {}
    public record CatalogPage(List<CatalogRow> rows,int total) {}

    private static final String R11_ENTRIES = """
        WITH raw_entries AS (
          SELECT mode, full_type, label, category, weight, units, max_uses,
                 '' AS row_id FROM stacks WHERE storage_id=?
          UNION ALL
          SELECT 'COMPLETE' AS mode, full_type, label, category, weight,
                 1 AS units, 1 AS max_uses,
                 CASE WHEN group_checked=1 AND group_sig IS NOT NULL
                   THEN 'g:' || group_sig ELSE CAST(id AS TEXT) END AS row_id
                 FROM objects WHERE storage_id=?
        ), entries AS (
          SELECT mode,full_type,MIN(label) AS label,
                 CASE WHEN mode='COMPLETE' AND full_type='Base.EngineParts'
                   THEN 'ksh|vehicles|vehicle_mechanics'
                   ELSE MIN(category) END AS category,
                 MAX(weight) AS weight,SUM(units) AS units,max_uses,row_id
          FROM raw_entries
          GROUP BY mode,full_type,max_uses,row_id
        ), classified AS (
          SELECT *, CASE
            WHEN category LIKE 'ksh|%' THEN substr(category,5,instr(substr(category,5),'|')-1)
            WHEN lower(category) IN ('material','materialweapon','materials','craft','crafting',
                 'animalpart','animalparts','animalpartweapon') THEN 'materials'
            WHEN lower(category) IN ('weapons','weapon','weaponpart','weaponparts',
                 'magazine','magazines','ammo','ammunition','firearm',
                 'weaponcrafted','sportsweapon','brokenweapon','meleeweapon','weaponmelee') THEN 'armory'
            WHEN lower(category) IN ('tool','toolweapon','tools','mechanic',
                 'mechanics','vehicle','electronics','electronic') THEN 'workshop'
            WHEN lower(category) LIKE 'clothing%' OR lower(category)
                 IN ('containers','container','bag','bags') THEN 'gear'
            WHEN lower(category) IN ('food','medical','medicine','firstaid') THEN 'supplies'
            WHEN lower(category) IN ('literature','books','book','skillbook',
                 'book_skills','book_recipes','book_reading') THEN 'books'
            WHEN lower(category)='furniture' THEN 'furniture'
            ELSE 'other' END AS theme
          FROM entries
        ), subtyped AS (
          SELECT *, CASE
            WHEN category LIKE 'ksh|%' THEN substr(category,5+instr(substr(category,5),'|'))
            WHEN theme='materials' AND lower(category) IN
                 ('animalpart','animalparts','animalpartweapon') THEN 'animal'
            WHEN theme='materials' AND (instr(lower(full_type),'nail')>0
                OR instr(lower(full_type),'screw')>0 OR instr(lower(full_type),'bolt')>0
                OR instr(lower(full_type),'wire')>0 OR instr(lower(full_type),'ducttape')>0
                OR instr(lower(full_type),'glue')>0) THEN 'fasteners'
            WHEN theme='materials' AND (instr(lower(full_type),'plank')>0
                OR instr(lower(full_type),'wood')>0 OR instr(lower(full_type),'log')>0
                OR instr(lower(full_type),'branch')>0 OR instr(lower(full_type),'tree')>0) THEN 'wood'
            WHEN theme='materials' AND (instr(lower(full_type),'metal')>0
                OR instr(lower(full_type),'steel')>0 OR instr(lower(full_type),'iron')>0
                OR instr(lower(full_type),'copper')>0 OR instr(lower(full_type),'alumin')>0
                OR instr(lower(full_type),'lead')>0) THEN 'metal'
            WHEN theme='materials' AND (instr(lower(full_type),'cloth')>0
                OR instr(lower(full_type),'sheet')>0 OR instr(lower(full_type),'fabric')>0
                OR instr(lower(full_type),'thread')>0 OR instr(lower(full_type),'leather')>0
                OR instr(lower(full_type),'denim')>0 OR instr(lower(full_type),'yarn')>0
                OR instr(lower(full_type),'wool')>0) THEN 'textile'
            WHEN theme='materials' THEN 'materials_other'
            WHEN theme='armory' AND lower(category) IN
                 ('weaponcrafted','sportsweapon','brokenweapon','meleeweapon','weaponmelee')
                 THEN 'melee'
            WHEN theme='armory' AND lower(category) IN ('weaponpart','weaponparts') THEN 'weaponparts'
            WHEN theme='armory' AND lower(category) IN ('magazine','magazines') THEN 'magazines'
            WHEN theme='armory' AND lower(category) IN ('ammo','ammunition') THEN 'ammunition'
            WHEN theme='armory' THEN 'weapons'
            WHEN theme='workshop' AND lower(category) IN ('toolweapon','toolweapons') THEN 'toolweapons'
            WHEN theme='workshop' AND lower(category) IN ('electronic','electronics') THEN 'electronics'
            WHEN theme='workshop' AND lower(category) IN ('vehicle','mechanic','mechanics') THEN 'vehicle'
            WHEN theme='workshop' THEN 'tools'
            WHEN theme='gear' AND lower(category) IN ('containers','container','bag','bags') THEN 'containers'
            WHEN theme='gear' AND lower(category) IN ('clothing_head','clothing_body',
                'clothing_legs','clothing_feet','clothing_hands','clothing_accessories')
                THEN lower(category)
            WHEN theme='gear' THEN 'clothing'
            WHEN theme='supplies' AND lower(category) IN ('medical','medicine','firstaid') THEN 'medical'
            WHEN theme='supplies' THEN 'food'
            WHEN theme='books' AND lower(category) IN ('skillbook','book_skills') THEN 'book_skills'
            WHEN theme='books' AND lower(category)='book_recipes' THEN 'book_recipes'
            WHEN theme='books' THEN 'book_reading'
            ELSE '' END AS subcategory
          FROM classified
        )
        """;
    // Only the R11 text search is accent-insensitive. The SQL expression is
    // built once at class initialization; count and page queries keep their
    // original bounded LIMIT/OFFSET and parameter binding.
    private static String r11SearchFoldSql(String column) {
        String value="lower("+column+")";
        String[] accents={
            "à","á","â","ä","À","Á","Â","Ä",
            "é","è","ê","ë","É","È","Ê","Ë",
            "î","ï","í","Î","Ï","Í",
            "ô","ö","ó","Ô","Ö","Ó",
            "ù","û","ü","ú","Ù","Û","Ü","Ú",
            "ç","Ç","ñ","Ñ","œ","Œ","æ","Æ"};
        String[] ascii={
            "a","a","a","a","a","a","a","a",
            "e","e","e","e","e","e","e","e",
            "i","i","i","i","i","i",
            "o","o","o","o","o","o",
            "u","u","u","u","u","u","u","u",
            "c","c","n","n","oe","oe","ae","ae"};
        for(int i=0;i<accents.length;i++) {
            value="replace("+value+",'"+accents[i]+"','"+ascii[i]+"')";
        }
        return value;
    }
    private static String r11SearchFoldTerm(String term) {
        return java.text.Normalizer.normalize(term,java.text.Normalizer.Form.NFD)
            .replaceAll("\\p{M}+","").toLowerCase(java.util.Locale.ROOT)
            .replace("œ","oe").replace("æ","ae");
    }
    private static final String R11_WHERE =
        "WHERE (? IN ('all','favorites','sellable') OR theme=?) "
        +"AND (?='' OR subcategory=?) "
        +"AND (?='' OR instr("+r11SearchFoldSql("label")+",?)>0 "
        +"OR instr(lower(full_type),?)>0)";

    private static int catalogParameters(PreparedStatement stmt,String storage,
            String theme,String subcategory,String search,
            List<String> favorites) throws SQLException {
        stmt.setString(1,storage);stmt.setString(2,storage);
        stmt.setString(3,theme);stmt.setString(4,theme);
        stmt.setString(5,subcategory);stmt.setString(6,subcategory);
        stmt.setString(7,search);stmt.setString(8,search);stmt.setString(9,search);
        int n=10;
        if("favorites".equals(theme)) {
            for(String type:favorites) stmt.setString(n++,type);
        } else if("sellable".equals(theme)) {
            stmt.setString(n++,new org.json.JSONArray(favorites).toString());
        }
        return n;
    }
    private static CatalogRow catalogRow(ResultSet r) throws SQLException {
        String mode=r.getString("mode"), type=r.getString("full_type");
        String id=r.getString("row_id");
        String key="COMPLETE".equals(mode)
            ? (id.startsWith("g:") ? "group:"+id.substring(2) : "complete:"+id)
            : mode.toLowerCase(java.util.Locale.ROOT)+":"+type;
        return new CatalogRow(key,mode,type,r.getString("label"),
            r.getString("category"),r.getDouble("weight"),r.getLong("units"),
            r.getInt("max_uses"));
    }
    /** All filters run before LIMIT/OFFSET; local favorites are never persisted. */
    public synchronized CatalogPage catalogPage(String storage,String search,
            String theme,String subcategory,String sort,boolean descending,
            int size,int offset,List<String> favoriteTypes) throws SQLException {
        storageId(storage);
        if(size<1 || size>20 || offset<0 || offset>1_000_000) {
            throw new IllegalArgumentException("INVALID_CATALOG_PAGE");
        }
        String term=r11SearchFoldTerm(search==null ? "" : search.substring(0,Math.min(80,search.length())));
        String filter=theme==null ? "all" : theme;
        String sub=subcategory==null ? "" : subcategory;
        if(!java.util.Set.of("all","favorites","sellable","materials","armory","workshop","gear","vehicles",
                "supplies","books","furniture","other").contains(filter)) {
            throw new IllegalArgumentException("INVALID_CATALOG_THEME");
        }
        if(!java.util.Set.of("","wood","metal","textile","fasteners","materials_other","animal","jewelry",
                "weapons","melee","weaponparts","magazines","ammunition",
                "toolweapons","tools","electronics","vehicle","clothing_head","clothing_body",
                "clothing_legs","clothing_feet","clothing_hands",
                "clothing_accessories","containers","clothing","food","medical",
                "book_skills","book_recipes","book_reading",
                "vehicle_mechanics","vehicle_tires","vehicle_brakes","vehicle_suspension",
                "vehicle_doors","vehicle_windows","vehicle_bodywork",
                "vehicle_batteries","vehicle_tanks","vehicle_exhaust",
                "vehicle_interior").contains(sub)) {
            throw new IllegalArgumentException("INVALID_CATALOG_SUBCATEGORY");
        }
        List<String> favorites=List.of();
        if("favorites".equals(filter)) {
            if(favoriteTypes==null || favoriteTypes.size()>512)
                throw new IllegalArgumentException("INVALID_CATALOG_FAVORITES");
            var types=new java.util.LinkedHashSet<String>();
            for(String type:favoriteTypes) {
                if(type!=null && !type.isBlank() && type.length()<=128) types.add(type);
            }
            if(types.isEmpty()) return new CatalogPage(List.of(),0);
            favorites=List.copyOf(types);
        }
        if("sellable".equals(filter)) {
            if(favoriteTypes==null || favoriteTypes.isEmpty()) return new CatalogPage(List.of(),0);
            favorites=favoriteTypes;
        }
        String favoritesSql="favorites".equals(filter)
            ? " AND full_type IN ("+String.join(",",
                java.util.Collections.nCopies(favorites.size(),"?"))+")"
            : "sellable".equals(filter) ? " AND full_type IN (SELECT value FROM json_each(?))" : "";
        String where=R11_WHERE+favoritesSql;
        String order=switch(sort==null?"name":sort) {
            case "name" -> "label COLLATE NOCASE";
            // Compare reconstructed items, never raw resource charges.
            // Integer division rounds down: ceil(units/max_uses).
            case "quantity" -> "CASE WHEN mode='CHARGES' THEN "
                +"1+(units-1)/max_uses ELSE units END";
            case "weight" -> "weight";
            // Keep legacy ordering except for entries with overridden categories.
            case "category" -> "CASE WHEN category LIKE 'ksh|%' THEN theme ELSE category END COLLATE NOCASE";
            default -> "label COLLATE NOCASE";
        };
        int total=0;
        try(PreparedStatement p=db.prepareStatement(R11_ENTRIES+
                "SELECT COUNT(*) FROM subtyped "+where)) {
            catalogParameters(p,storage,filter,sub,term,favorites);
            try(ResultSet r=p.executeQuery()) { if(r.next()) total=r.getInt(1); }
        }
        List<CatalogRow> items=new ArrayList<>();
        String query=R11_ENTRIES+
            "SELECT mode,full_type,label,category,weight,units,max_uses,row_id FROM subtyped "
            +where+" ORDER BY "+order+(descending?" DESC":" ASC")
            +", mode,full_type,row_id LIMIT ? OFFSET ?";
        try(PreparedStatement p=db.prepareStatement(query)) {
            int n=catalogParameters(p,storage,filter,sub,term,favorites);
            p.setInt(n++,size);p.setInt(n,offset);
            try(ResultSet r=p.executeQuery()) {
                while(r.next()) items.add(catalogRow(r));
            }
        }
        return new CatalogPage(List.copyOf(items),total);
    }

    @Override public synchronized void close() throws SQLException {
        if(!closed) {closed=true;db.close();}
    }
}
