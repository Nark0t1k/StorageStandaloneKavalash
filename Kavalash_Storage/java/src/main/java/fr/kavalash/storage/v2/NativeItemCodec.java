package fr.kavalash.storage.v2;

import java.io.IOException;
import java.nio.BufferOverflowException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Arrays;
import zombie.inventory.InventoryItem;
import zombie.inventory.types.HandWeapon;
import zombie.inventory.types.Clothing;
import zombie.iso.IsoWorld;

/** Experimental native PZ B42 serializer. Game-thread only; no live-world operations here. */
public final class NativeItemCodec {
    private NativeItemCodec() {}
    public static final int MAX_ITEM_BYTES=StorageDatabase.MAX_BLOB_BYTES;
    // The authoritative REFUSED/SIMPLE/CHARGES/COMPLETE policy lives in
    // server-side V2Policy.lua. This codec only protects binary integrity.
    // Never pass unapproved gameplay objects to capture().
    public static byte[] capture(InventoryItem item) throws IOException {
        if (item == null) throw new IOException("INVALID_ITEM");
        for(int capacity=4096;capacity<=MAX_ITEM_BYTES;capacity*=2) {
            try {
                ByteBuffer out=ByteBuffer.allocate(capacity);
                item.saveWithSize(out,false);
                return Arrays.copyOf(out.array(),out.position());
            } catch(BufferOverflowException overflow) {
                if(capacity==MAX_ITEM_BYTES) break;
            }
        }
        throw new IOException("ITEM_TOO_LARGE");
    }

    /** Version must be taken from the original stored record, never the current server version. */
    public static InventoryItem restore(byte[] serialized,int worldVersion) throws IOException {
        if(serialized==null || serialized.length==0 || serialized.length>MAX_ITEM_BYTES || worldVersion<=0) {
            throw new IOException("INVALID_SNAPSHOT");
        }
        ByteBuffer buffer=ByteBuffer.wrap(serialized);
        InventoryItem item=InventoryItem.loadItem(buffer,worldVersion);
        if(item==null) throw new IOException("UNKNOWN_ITEM_CLASS_OR_TYPE");
        if(buffer.hasRemaining()) throw new IOException("TRAILING_SNAPSHOT_BYTES");
        return item;
    }

    /** Is the ranged weapon actually empty and free of installed parts? */
    private static boolean rangedWeaponGroupable(HandWeapon weapon) {
        if(!weapon.isRanged()) return true;
        if(weapon.getCurrentAmmoCount()!=0 || weapon.isContainsClip()
            || weapon.isRoundChambered() || weapon.isSpentRoundChambered()
            || weapon.getSpentRoundCount()!=0 || weapon.isJammed()) return false;
        var parts=weapon.getAllWeaponParts();
        return parts==null || parts.isEmpty();
    }

    /**
     * R20/R21 display-only grouping. Native snapshots, distinct item IDs, and
     * per-instance ModData always remain intact; the signature only drives
     * catalogue pagination and resolving a withdrawal quantity.
     *
     * Melee HandWeapon: game-relevant physical attributes selected by Kavalash.
     * Ranged HandWeapon: same attributes ONLY when entirely unloaded and free
     * from weapon parts; other states stay as separate COMPLETE rows.
     * Clothing: always separate. Other COMPLETE: existing strict fingerprint,
     * except Base.EngineParts: one visual group regardless of individual state.
     */
    static String enginePartsVisualGroupKey(String fullType) {
        if(!"Base.EngineParts".equals(fullType)) return null;
        try {
            byte[] seed="KSH:R21:ENGINE_PARTS:Base.EngineParts"
                .getBytes(StandardCharsets.UTF_8);
            return java.util.HexFormat.of().formatHex(
                MessageDigest.getInstance("SHA-256").digest(seed));
        } catch(NoSuchAlgorithmException unavailable) {
            throw new IllegalStateException("SHA256_UNAVAILABLE",unavailable);
        }
    }

    public static String strictGroupKey(StorageDatabase.ItemState state) {
        if(state==null) return null;
        byte[] stored=state.payload();
        if(stored.length<16 || stored.length>MAX_ITEM_BYTES) return null;
        try {
            InventoryItem copy=restore(stored,state.worldVersion());
            if(!state.fullType().equals(copy.getFullType())) return null;
            // Only the catalogue key is shared: every engine part keeps its own
            // untouched native BLOB, condition, ModData, and SQLite object ID.
            // Restore/type validation above prevents malformed blobs joining a group.
            String engineGroup=enginePartsVisualGroupKey(state.fullType());
            if(engineGroup!=null) return engineGroup;
            if(copy instanceof Clothing) return null;
            // Weight differences are part of the key for correct withdrawal
            // capacity estimates, including customized weights.
            MessageDigest digest=MessageDigest.getInstance("SHA-256");

            if(copy instanceof HandWeapon weapon) {
                // A magazine, chambered round, spent casing, attachment or
                // enrayement changes gameplay; those guns remain individual.
                if(!rangedWeaponGroupable(weapon)) return null;

                // Length-prefix the FullType, and use exact float bit patterns.
                // Do not hash label/category/custom name or other ModData.
                // World version and unit weight are retained for compatibility
                // with saved item formats and accurate capacity estimation.
                StringBuilder key=new StringBuilder(160)
                    .append("KSH:R20:WEAPON:")
                    .append(state.fullType().length()).append(':')
                    .append(state.fullType()).append(':')
                    .append(state.worldVersion()).append(':')
                    .append(Double.doubleToLongBits(state.weight())).append(':')
                    .append(copy.getCondition()).append(':')
                    .append(copy.getConditionMax()).append(':')
                    .append(copy.hasSharpness()).append(':');
                if(copy.hasSharpness()) key.append(Float.floatToIntBits(copy.getSharpness()))
                    .append(':').append(Float.floatToIntBits(copy.getMaxSharpness()));
                key.append(':').append(copy.hasHeadCondition()).append(':');
                if(copy.hasHeadCondition()) key.append(copy.getHeadCondition())
                    .append(':').append(copy.getHeadConditionMax());
                key.append(':').append(copy.getTimesRepaired())
                    .append(':').append(copy.hasTimesHeadRepaired());
                if(copy.hasTimesHeadRepaired())
                    key.append(':').append(copy.getTimesHeadRepaired());

                key.append(':').append(copy.isCustomColor());
                if(copy.isCustomColor()) {
                    key.append(':').append(Float.floatToIntBits(copy.getColorRed()))
                        .append(':').append(Float.floatToIntBits(copy.getColorGreen()))
                        .append(':').append(Float.floatToIntBits(copy.getColorBlue()));
                }
                digest.update(key.toString().getBytes(StandardCharsets.UTF_8));
                return java.util.HexFormat.of().formatHex(digest.digest());
            }

            // Preserve strict grouping for other COMPLETE types, except clothing.
            if(copy.isCustomName() || copy.isCustomColor()
                || copy.isCustomWeight()) return null;
            copy.setID(0);
            byte[] normalized=capture(copy);
            if(!Arrays.equals(normalized,capture(copy))) return null;
            String metadata="KSH:R20:STRICT:"+state.fullType().length()+":"
                +state.fullType()+state.label().length()+":"+state.label()
                +state.category().length()+":"+state.category()
                +Double.toString(state.weight()).length()+":"
                +Double.toString(state.weight())+state.worldVersion()+":";
            digest.update(metadata.getBytes(StandardCharsets.UTF_8));
            return java.util.HexFormat.of().formatHex(digest.digest(normalized));
        } catch(IOException | NoSuchAlgorithmException | RuntimeException ignored) {
            // Unsupported or malformed saved items are shown individually.
            return null;
        }
    }

    /**
     * Read-only R20 pilot diagnostic. Called only for a few sampled rows when
     * explicitly requested; doesn't modify the real InventoryItem or SQLite.
     */
    public static String diagnoseStrictGroupKey(StorageDatabase.ItemState state) {
        if(state==null || state.payload()==null) return "INVALID_SNAPSHOT";
        byte[] stored=state.payload();
        if(stored.length<16 || stored.length>MAX_ITEM_BYTES) return "INVALID_PAYLOAD_SIZE";
        try {
            InventoryItem copy=restore(stored,state.worldVersion());
            if(!state.fullType().equals(copy.getFullType())) return "TYPE_MISMATCH";
            if(copy instanceof Clothing) return "CLOTHING_UNGROUPED";
            if(copy instanceof HandWeapon weapon
                && !rangedWeaponGroupable(weapon))
                return "RANGED_WEAPON_NOT_EMPTY";
            if(!(copy instanceof HandWeapon)
                && (copy.isCustomName() || copy.isCustomColor()
                    || copy.isCustomWeight()))
                return "NONWEAPON_STRICT_CUSTOM_STATE";
            if(strictGroupKey(state)==null) return "UNSUPPORTED_OR_UNSTABLE";
            return copy instanceof HandWeapon ? "ELIGIBLE_WEAPON_STATS"
                : "ELIGIBLE_STRICT";
        } catch(IOException | RuntimeException problem) {
            return "RESTORE_FAILED:"+problem.getClass().getSimpleName();
        }
    }

    /** Keep the catalog weight usable when a modded item has zero actualWeight. */
    private static float catalogWeight(InventoryItem item) {
        float weight=item.getActualWeight();
        if(Float.isFinite(weight) && weight>0f) return weight;
        weight=item.getWeight();
        if(Float.isFinite(weight) && weight>0f) return weight;
        var script=item.getScriptItem();
        if(script!=null) {
            weight=script.getActualWeight();
            if(Float.isFinite(weight) && weight>0f) return weight;
        }
        return 0f;
    }

    public static StorageDatabase.ItemState snapshot(InventoryItem item,String category) throws IOException {
        return snapshot(item,category,item.getDisplayName());
    }

    /** Label is SQL metadata only; the serialized vanilla item is untouched. */
    public static StorageDatabase.ItemState snapshot(InventoryItem item,String category,
                                                     String label) throws IOException {
        byte[] bytes=capture(item);
        return new StorageDatabase.ItemState(item.getFullType(),label,category,
            catalogWeight(item),IsoWorld.WorldVersion,bytes);
    }
}