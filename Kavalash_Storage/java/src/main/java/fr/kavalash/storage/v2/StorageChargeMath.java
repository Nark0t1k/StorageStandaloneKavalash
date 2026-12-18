package fr.kavalash.storage.v2;

import java.util.ArrayList;
import java.util.List;

/**
 * Exact accounting for CHARGES items.
 * Store resource units, NEVER the number of source objects.
 * Reconstruct full items first, then at most one partial item.
 */
public final class StorageChargeMath {
    private StorageChargeMath() {}

    public static long physicalCount(long totalCharges, int maxUses) {
        if (totalCharges < 0 || maxUses <= 0) throw new IllegalArgumentException("INVALID_CHARGES");
        return totalCharges == 0 ? 0 : 1 + (totalCharges - 1) / maxUses;
    }

    public static long add(long a, long b) {
        if (a < 0 || b <= 0) throw new IllegalArgumentException("INVALID_CHARGES");
        return Math.addExact(a,b);
    }
}
