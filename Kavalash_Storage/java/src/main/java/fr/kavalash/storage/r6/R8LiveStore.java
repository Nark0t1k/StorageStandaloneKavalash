package fr.kavalash.storage.r6;

import fr.kavalash.storage.v2.StorageDatabase;
import se.krka.kahlua.vm.KahluaTable;
import java.nio.file.Path;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.List;

/** Production SQLite adapter for already-validated server Lua item requests. */
public final class R8LiveStore {
    private static final String PROPERTY = "kavalash.storage.db";
    private R8LiveStore() {}

    // One SQLite connection per dedicated server process. Created on first
    // request, shared by catalog/lookup/transfers; no per-request reopen.
    private static StorageDatabase sharedDatabase;
    public static int backfillGroups(int limit) throws Exception {
        return database().backfillStrictGroups(limit);
    }

    static synchronized StorageDatabase database() throws Exception {
        if (sharedDatabase == null) sharedDatabase = new StorageDatabase(databasePath());
        return sharedDatabase;
    }

    static Path databasePath() {
        String configured = System.getProperty(PROPERTY, "").trim();
        if (configured.isEmpty()) throw new IllegalStateException("PROD_DB_NOT_CONFIGURED");
        Path path = Path.of(configured).toAbsolutePath().normalize();
        if (!Path.of(configured).isAbsolute() || path.getFileName() == null
                || !path.getFileName().toString().endsWith(".db")) {
            throw new IllegalArgumentException("PROD_DB_PATH_INVALID");
        }
        return path;
    }
    public static String ready() {
        try {
            Path path = databasePath();
            database(); // Fail closed if SQLite cannot open or schema is incompatible.
            return "READY:PROD_V1:" + path;
        } catch(Exception e) {
            return "DISABLED:" + e.getMessage();
        }
    }
    static String storage(String id) {
        if(id == null || !id.matches("ksh-[1-9][0-9]{0,18}")) {
            throw new IllegalArgumentException("R8_INVALID_STORAGE");
        }
        return id;
    }
    private static String text(KahluaTable table,String key,int max) {
        Object o=table.rawget(key);
        if (!(o instanceof String s) || s.isBlank() || s.length()>max) {
            throw new IllegalArgumentException("R8_INVALID_"+key);
        }
        return s;
    }
    private static int integer(KahluaTable table,String key,int min,int max) {
        Object o=table.rawget(key);
        if(!(o instanceof Number n) || !Double.isFinite(n.doubleValue())
                || n.doubleValue()!=Math.rint(n.doubleValue())
                || n.doubleValue()<min || n.doubleValue()>max) {
            throw new IllegalArgumentException("R8_INVALID_"+key);
        }
        return n.intValue();
    }
    private static double weight(KahluaTable table) {
        Object o=table.rawget("weight");
        if(!(o instanceof Number n) || !Double.isFinite(n.doubleValue())
                || n.doubleValue()<0 || n.doubleValue()>10000) {
            throw new IllegalArgumentException("R8_INVALID_WEIGHT");
        }
        return n.doubleValue();
    }
    private static StorageDatabase.StackMode mode(KahluaTable row) {
        String m=text(row,"mode",16);
        return switch(m) {
            case "SIMPLE" -> StorageDatabase.StackMode.SIMPLE;
            case "CHARGES" -> StorageDatabase.StackMode.CHARGES;
            default -> throw new IllegalArgumentException("R8_UNSUPPORTED_MODE");
        };
    }
    private static String fullType(KahluaTable row) {
        String type=text(row,"fullType",256);
        if(!type.matches("[A-Za-z0-9_.-]+") || !type.contains(".")) {
            throw new IllegalArgumentException("R8_INVALID_FULLTYPE");
        }
        return type;
    }
    private static List<KahluaTable> rows(KahluaTable batch) {
        if(batch==null || batch.len()<1 || batch.len()>StorageDatabase.MAX_BATCH) {
            throw new IllegalArgumentException("R8_INVALID_BATCH");
        }
        List<KahluaTable> list=new ArrayList<>(batch.len());
        for(int i=1;i<=batch.len();i++) {
            Object entry=batch.rawget(i);
            if(!(entry instanceof KahluaTable row)) {
                throw new IllegalArgumentException("R8_INVALID_ROW");
            }
            list.add(row);
        }
        return list;
    }
    private static String error(Exception e) {
        return "FAIL:" + e.getClass().getSimpleName()+":"+
            String.valueOf(e.getMessage()).replace('\n',' ').replace('\r',' ');
    }
    /** Fail closed if the production DB is missing; do not silently create an
     *  empty replacement while authorizing release of a previously used claim. */
    public static String stockStatus(String id) {
        try {
            id = storage(id);
            if (!java.nio.file.Files.isRegularFile(databasePath())) {
                return "FAIL:PROD_DB_MISSING";
            }
            return database().hasStoredItems(id) ? "NON_EMPTY" : "EMPTY";
        } catch(Exception e) {
            return error(e);
        }
    }

    public static String lookup(String id, String mode, String fullType) {
        try {
            StorageDatabase db=database();
            id=storage(id);
            var m=StorageDatabase.StackMode.valueOf(mode);
            if(fullType==null || fullType.length()>256) throw new IllegalArgumentException("R8_INVALID_TYPE");
            var row=db.stack(id,m,fullType);
            return row==null ? "OK:0:0" : "OK:"+row.units()+":"+row.spec().maxUses();
        } catch(Exception e) { return error(e); }
    }
    /** Shared by R8 stack-only and R12 mixed batch; same strict semantics. */
    static List<StorageDatabase.StackChange> parseStackChanges(KahluaTable batch) {
        List<StorageDatabase.StackChange> entries=new ArrayList<>();
        for(KahluaTable row:rows(batch)) {
            var stackMode=mode(row);
            var spec=new StorageDatabase.StackSpec(
                fullType(row),text(row,"label",512),text(row,"category",128),
                weight(row),stackMode,integer(row,"maxUses",1,100000));
            entries.add(new StorageDatabase.StackChange(
                spec,integer(row,"units",1,StorageDatabase.maxTransferUnits(stackMode))));
        }
        return entries;
    }

    public static String deposit(String id,int capacity,KahluaTable batch) {
        try {
            StorageDatabase db=database();
            id=storage(id);
            // Validate entire input before any database mutation.
            List<StorageDatabase.StackChange> entries=parseStackChanges(batch);
            if(capacity<1 || capacity>1_000_000) {
                throw new IllegalArgumentException("R8_INVALID_CAPACITY");
            }
            db.createStorage(id,capacity);
            db.setCapacity(id,capacity);
            db.depositStacks(id,entries);
            return "OK";
        } catch(Exception e) { return error(e); }
    }
    /** Shared exact integer/type parsing with R13 atomic mixed withdraw. */
    static List<StorageDatabase.StackDebit> parseStackDebits(KahluaTable batch) {
        List<StorageDatabase.StackDebit> debits=new ArrayList<>();
        for(KahluaTable row:rows(batch)) {
            var stackMode=mode(row);
            debits.add(new StorageDatabase.StackDebit(
                stackMode,fullType(row),
                integer(row,"units",1,StorageDatabase.maxTransferUnits(stackMode))));
        }
        return debits;
    }

    public static String withdraw(String id,KahluaTable batch) {
        try {
            StorageDatabase db=database();
            id=storage(id);
            db.withdrawStacks(id,parseStackDebits(batch));
            return "OK";
        } catch(Exception e) { return error(e); }
    }
}
