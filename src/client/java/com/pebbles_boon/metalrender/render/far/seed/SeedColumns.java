package com.pebbles_boon.metalrender.render.far.seed;

import com.pebbles_boon.metalrender.render.far.FarIngest;
import com.pebbles_boon.metalrender.render.far.FarKeys;
import com.pebbles_boon.metalrender.render.far.FarLooks;
import com.pebbles_boon.metalrender.render.far.FarStateIds;
import com.pebbles_boon.metalrender.render.far.FarTileData;
import com.pebbles_boon.metalrender.render.far.FarTints;
import java.util.Arrays;
import java.util.List;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Holder;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.item.DyeColor;
import net.minecraft.world.level.block.SnowyBlock;
import net.minecraft.world.level.block.state.BlockState;

public final class SeedColumns {
    private static final int GROUND_GRASS = 1;

    private static final class Spans {
        int[] y0 = new int[32];
        int[] len = new int[32];
        BlockState[] state = new BlockState[32];
        int[] sky = new int[32];
        int n;

        void clear() {
            n = 0;
        }

        void add(int a, int l, BlockState s, int skyLight) {
            if (l <= 0 || s == null) {
                return;
            }
            if (n == y0.length) {
                y0 = Arrays.copyOf(y0, n * 2);
                len = Arrays.copyOf(len, n * 2);
                state = Arrays.copyOf(state, n * 2);
                sky = Arrays.copyOf(sky, n * 2);
            }
            y0[n] = a;
            len[n] = l;
            state[n] = s;
            sky[n] = skyLight;
            n++;
        }
    }

    private static final ThreadLocal<Spans> SPANS = ThreadLocal.withInitial(Spans::new);
    private static final ThreadLocal<int[][]> CELLS = ThreadLocal.withInitial(() -> new int[4][1024]);
    private static final ThreadLocal<BlockState[]> CELL_STATES = ThreadLocal.withInitial(() -> new BlockState[1024]);

    private SeedColumns() {
    }

    // fill
    public static void fill(FarTileData tile, FarSeedSource src, FarLooks looks) {
        if (src.volumetric) {
            fillVolumetric(tile, src, looks);
            return;
        }
        int level = tile.level;
        int w = 1 << level;
        int size = FarKeys.size(level);
        int ox = FarKeys.originX(tile.key);
        int oz = FarKeys.originZ(tile.key);
        int[] surface = new int[FarTileData.COLS];
        @SuppressWarnings("unchecked")
        Holder<Biome>[] biomes = new Holder[FarTileData.COLS];
        FarBiomeStyle[] styles = new FarBiomeStyle[FarTileData.COLS];
        boolean any = false;
        for (int i = 0; i < FarTileData.COLS; i++) {
            if (tile.kind(i) == FarTileData.MISSING) {
                any = true;
                break;
            }
        }
        if (!any) {
            return;
        }
        if (level <= 2) {
            int g = 4 << level;
            int n = size / g + 1;
            int[] gs = new int[n * n];
            @SuppressWarnings("unchecked")
            Holder<Biome>[] gb = new Holder[n * n];
            for (int j = 0; j < n; j++) {
                for (int i = 0; i < n; i++) {
                    int bx = ox + i * g;
                    int bz = oz + j * g;
                    int hint = i > 0 ? gs[j * n + i - 1] : (j > 0 ? gs[(j - 1) * n + i] : -1);
                    int sv = src.cachedHeight(bx, bz);
                    if (sv == Integer.MIN_VALUE) {
                        sv = solve(src, bx, bz, 0, hint);
                        src.cacheHeight(bx, bz, sv);
                    }
                    gs[j * n + i] = sv;
                    gb[j * n + i] = src.biome(bx, Math.max(sv, src.seaLevel), bz);
                }
            }
            for (int z = 0; z < 32; z++) {
                for (int x = 0; x < 32; x++) {
                    int i = z * 32 + x;
                    float fx = (x * w + (w >> 1)) / (float) g;
                    float fz = (z * w + (w >> 1)) / (float) g;
                    int ix = Math.min(n - 2, (int) fx);
                    int iz = Math.min(n - 2, (int) fz);
                    float tx = fx - ix;
                    float tz = fz - iz;
                    float h = gs[iz * n + ix] * (1 - tx) * (1 - tz) + gs[iz * n + ix + 1] * tx * (1 - tz)
                            + gs[(iz + 1) * n + ix] * (1 - tx) * tz + gs[(iz + 1) * n + ix + 1] * tx * tz;
                    surface[i] = Math.round(h);
                    Holder<Biome> b = gb[Math.round(fz) * n + Math.round(fx)];
                    biomes[i] = b;
                    styles[i] = FarBiomeStyle.of(b);
                }
            }
        } else {
            int[] half = new int[17 * 17];
            for (int j = 0; j < 17; j++) {
                for (int k = 0; k < 17; k++) {
                    half[j * 17 + k] = solve(src, ox + k * 2 * w + (w >> 1), oz + j * 2 * w + (w >> 1), level, -1);
                }
            }
            for (int z = 0; z < 32; z++) {
                for (int x = 0; x < 32; x++) {
                    int i = z * 32 + x;
                    int bx = ox + x * w + (w >> 1);
                    int bz = oz + z * w + (w >> 1);
                    int hx = x >> 1;
                    int hz = z >> 1;
                    int sv;
                    if ((x & 1) == 0 && (z & 1) == 0) {
                        sv = half[hz * 17 + hx];
                    } else if ((z & 1) == 0) {
                        sv = Math.max(half[hz * 17 + hx], half[hz * 17 + hx + 1]);
                    } else if ((x & 1) == 0) {
                        sv = Math.max(half[hz * 17 + hx], half[(hz + 1) * 17 + hx]);
                    } else {
                        sv = Math.max(Math.max(half[hz * 17 + hx], half[hz * 17 + hx + 1]),
                                Math.max(half[(hz + 1) * 17 + hx], half[(hz + 1) * 17 + hx + 1]));
                    }
                    surface[i] = sv;
                    if (((x | z) & 1) != 0) {
                        int pi = (z & ~1) * 32 + (x & ~1);
                        biomes[i] = biomes[pi];
                        styles[i] = styles[pi];
                        continue;
                    }
                    Holder<Biome> b = src.biome(bx, Math.max(sv, src.seaLevel), bz);
                    biomes[i] = b;
                    styles[i] = FarBiomeStyle.of(b);
                }
            }
        }
        int[] canopyLo = new int[FarTileData.COLS];
        int[] canopyHi = new int[FarTileData.COLS];
        BlockState[] canopyState = new BlockState[FarTileData.COLS];
        int[] trunkLo = new int[FarTileData.COLS];
        int[] trunkHi = new int[FarTileData.COLS];
        BlockState[] trunkState = new BlockState[FarTileData.COLS];
        Arrays.fill(canopyLo, Integer.MAX_VALUE);
        Arrays.fill(canopyHi, Integer.MIN_VALUE);
        Arrays.fill(trunkLo, Integer.MAX_VALUE);
        Arrays.fill(trunkHi, Integer.MIN_VALUE);
        if (level <= 2) {
            placeTrees(src, ox, oz, size, w, surface, styles, canopyLo, canopyHi, canopyState, trunkLo, trunkHi,
                    trunkState, level);
        } else {
            forestMass(src, ox, oz, w, surface, styles, canopyLo, canopyHi, canopyState);
        }
        int[][] structY = new int[FarTileData.COLS][];
        BlockState[][] structS = new BlockState[FarTileData.COLS][];
        FarStructures fs = src.structures;
        if (fs != null && level <= 1) {
            int[] counts = new int[FarTileData.COLS];
            List<FarStructures.Placed> placed = fs.collect(ox, oz, size);
            for (FarStructures.Placed p : placed) {
                for (int k = 0; k < p.x.length; k++) {
                    int lx = Math.floorDiv(p.x[k] - ox, w);
                    int lz = Math.floorDiv(p.z[k] - oz, w);
                    if (lx >= 0 && lx < 32 && lz >= 0 && lz < 32) {
                        counts[lz * 32 + lx]++;
                    }
                }
            }
            for (int i = 0; i < FarTileData.COLS; i++) {
                if (counts[i] > 0) {
                    structY[i] = new int[counts[i]];
                    structS[i] = new BlockState[counts[i]];
                    counts[i] = 0;
                }
            }
            for (FarStructures.Placed p : placed) {
                for (int k = 0; k < p.x.length; k++) {
                    int lx = Math.floorDiv(p.x[k] - ox, w);
                    int lz = Math.floorDiv(p.z[k] - oz, w);
                    if (lx < 0 || lx >= 32 || lz < 0 || lz >= 32) {
                        continue;
                    }
                    int i = lz * 32 + lx;
                    if (surface[i] < src.seaLevel) {
                        continue;
                    }
                    BlockState st = p.state[k];
                    int kind = looks.kindOf(st);
                    if (kind == FarLooks.KIND_SKIP || (kind == FarLooks.KIND_SOLID && looks.isSmallDecoration(st))) {
                        continue;
                    }
                    if (kind == FarLooks.KIND_WATER) {
                        st = Blocks.WATER.defaultBlockState();
                    }
                    int y = p.terrain[k] ? surface[i] + p.y[k] : p.y[k];
                    if (FarLooks.shape(looks.header(looks.lookOf(st))) == FarLooks.SHAPE_CROSS
                            && !FarIngest.keepCross(p.x[k], y, p.z[k])) {
                        continue;
                    }
                    structY[i][counts[i]] = y;
                    structS[i][counts[i]] = st;
                    counts[i]++;
                }
            }
            for (int i = 0; i < FarTileData.COLS; i++) {
                if (structY[i] != null) {
                    structY[i] = Arrays.copyOf(structY[i], counts[i]);
                    structS[i] = Arrays.copyOf(structS[i], counts[i]);
                    if (counts[i] > 0) {
                        canopyState[i] = null;
                        trunkState[i] = null;
                    }
                }
            }
        }
        FarTintView view = new FarTintView(src.minY, src.height);
        BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
        int[][] made = new int[FarTileData.COLS][];
        for (int z = 0; z < 32; z++) {
            for (int x = 0; x < 32; x++) {
                int i = z * 32 + x;
                if (tile.kind(i) != FarTileData.MISSING) {
                    continue;
                }
                int bx = ox + x * w + (w >> 1);
                int bz = oz + z * w + (w >> 1);
                int[] spans = column(src, looks, view, pos, bx, bz, surface[i], biomes[i], styles[i], level,
                        canopyLo[i], canopyHi[i], canopyState[i], trunkLo[i], trunkHi[i], trunkState[i], structY[i],
                        structS[i]);
                made[i] = spans;
            }
        }
        if (src.blend) {
            blendTints(made, level <= 2 ? 3 : 2);
        }
        for (int i = 0; i < FarTileData.COLS; i++) {
            if (made[i] != null) {
                tile.set(i, made[i], FarTileData.SEED);
            }
        }
    }

    private static void fillVolumetric(FarTileData tile, FarSeedSource src, FarLooks looks) {
        long t0 = System.nanoTime();
        int level = tile.level;
        int w = 1 << level;
        int ox = FarKeys.originX(tile.key);
        int oz = FarKeys.originZ(tile.key);
        int minY = src.minY;
        int top = Math.min(src.minY + src.height - 1, src.noiseTop + 1);
        int step = level >= 2 ? 16 : 8;
        int cs = level <= 2 ? 4 : 2;
        BlockState block = src.defaultBlock;
        FarTintView view = new FarTintView(minY, src.height);
        BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
        Spans sp = SPANS.get();
        for (int cz = 0; cz < 32; cz += cs) {
            for (int cx = 0; cx < 32; cx += cs) {
                boolean missing = false;
                for (int z = cz; z < cz + cs && !missing; z++) {
                    for (int x = cx; x < cx + cs; x++) {
                        if (tile.kind(z * 32 + x) == FarTileData.MISSING) {
                            missing = true;
                            break;
                        }
                    }
                }
                if (!missing) {
                    continue;
                }
                int sx = ox + cx * w + ((cs * w) >> 1);
                int sz = oz + cz * w + ((cs * w) >> 1);
                sp.clear();
                int runStart = Integer.MIN_VALUE;
                int prev = minY;
                for (int y = minY; ; y += step) {
                    int sy = Math.min(y, top);
                    boolean solid = src.density(sx, sy, sz) > 0;
                    if (solid && runStart == Integer.MIN_VALUE) {
                        runStart = sy == minY ? minY : edge(src, sx, sz, prev, sy, true);
                    } else if (!solid && runStart != Integer.MIN_VALUE) {
                        int end = edge(src, sx, sz, prev, sy, false) + 1;
                        sp.add(runStart - minY, end - runStart, block, 15);
                        runStart = Integer.MIN_VALUE;
                    }
                    prev = sy;
                    if (sy == top) {
                        break;
                    }
                }
                if (runStart != Integer.MIN_VALUE) {
                    sp.add(runStart - minY, top + 1 - runStart, block, 15);
                }
                Holder<Biome> biome = sp.n > 0 ? src.biome(sx, 64, sz) : null;
                for (int z = cz; z < cz + cs; z++) {
                    for (int x = cx; x < cx + cs; x++) {
                        int i = z * 32 + x;
                        if (tile.kind(i) != FarTileData.MISSING) {
                            continue;
                        }
                        int[] made = sp.n == 0 ? FarTileData.EMPTY
                                : quantize(sp, level, looks, view, pos, ox + x * w + (w >> 1), oz + z * w + (w >> 1),
                                        minY, biome);
                        tile.set(i, made, FarTileData.SEED);
                    }
                }
            }
        }
        long ms = (System.nanoTime() - t0) / 1_000_000L;
        if (VOL_TILES.incrementAndGet() % 64 == 0) {
            com.pebbles_boon.metalrender.util.MetalLogger.info("far end seed tile level=%d took %d ms", level, ms);
        }
    }

    private static final java.util.concurrent.atomic.AtomicInteger VOL_TILES = new java.util.concurrent.atomic.AtomicInteger();

    private static int edge(FarSeedSource src, int x, int z, int lowY, int highY, boolean risingSolid) {
        int lo = lowY;
        int hi = highY;
        while (hi - lo > 1) {
            int mid = (lo + hi) >>> 1;
            boolean solid = src.density(x, mid, z) > 0;
            if (risingSolid) {
                if (solid) {
                    hi = mid;
                } else {
                    lo = mid;
                }
            } else {
                if (solid) {
                    lo = mid;
                } else {
                    hi = mid;
                }
            }
        }
        return risingSolid ? hi : lo;
    }

    private static void blendTints(int[][] cols, int r) {
        int[][] out = new int[cols.length][];
        for (int z = 0; z < 32; z++) {
            for (int x = 0; x < 32; x++) {
                int[] col = cols[z * 32 + x];
                if (col == null) {
                    continue;
                }
                int[] copy = col.clone();
                for (int k = 0; k < col.length; k += 3) {
                    int sid = col[k + 1];
                    int own = col[k + 2];
                    if (own == FarTints.WHITE) {
                        continue;
                    }
                    int sr = 0;
                    int sg = 0;
                    int sb = 0;
                    int n = 0;
                    for (int dz = -r; dz <= r; dz++) {
                        int nz = z + dz;
                        if (nz < 0 || nz > 31) {
                            continue;
                        }
                        for (int dx = -r; dx <= r; dx++) {
                            int nx = x + dx;
                            if (nx < 0 || nx > 31) {
                                continue;
                            }
                            int[] nc = cols[nz * 32 + nx];
                            if (nc == null) {
                                continue;
                            }
                            for (int m = nc.length - 3; m >= 0; m -= 3) {
                                if (nc[m + 1] == sid && nc[m + 2] != FarTints.WHITE) {
                                    int c = nc[m + 2];
                                    sr += (c >> 16) & 255;
                                    sg += (c >> 8) & 255;
                                    sb += c & 255;
                                    n++;
                                    break;
                                }
                            }
                        }
                    }
                    if (n > 1) {
                        copy[k + 2] = ((sr / n) << 16) | ((sg / n) << 8) | (sb / n);
                    }
                }
                out[z * 32 + x] = copy;
            }
        }
        for (int i = 0; i < cols.length; i++) {
            if (out[i] != null) {
                cols[i] = out[i];
            }
        }
    }

    private static int solve(FarSeedSource src, int x, int z, int level, int hint) {
        int lo = src.minY + 1;
        int hi = src.minY + src.height - 2;
        if (level >= 3) {
            return Math.max(lo, Math.min(hi, src.sharedSurfaceEstimate(x, z)));
        }
        int est = Math.max(lo, Math.min(hi, src.surfaceEstimate(x, z)));
        int step = Math.max(4, Math.min(16, 1 << level));
        int prec = Math.max(1, (1 << level) >> 1);
        int y = Math.min(hi, est + 8);
        if (hint > lo && hint + step < hi && src.density(x, hint, z) > 0 && src.density(x, hint + step, z) <= 0) {
            y = hint;
        }
        int solid;
        int air;
        if (src.density(x, y, z) > 0) {
            solid = y;
            air = y + step;
            int guard = 0;
            while (air <= hi && src.density(x, air, z) > 0 && guard++ < 12) {
                solid = air;
                air += step;
            }
            if (air > hi) {
                return hi;
            }
        } else {
            air = y;
            solid = y - step;
            int guard = 0;
            while (solid > lo && src.density(x, solid, z) <= 0 && guard++ < 24) {
                air = solid;
                solid -= step;
            }
            if (solid <= lo) {
                return Math.max(lo, est);
            }
        }
        while (air - solid > prec) {
            int mid = (air + solid) >>> 1;
            if (src.density(x, mid, z) > 0) {
                solid = mid;
            } else {
                air = mid;
            }
        }
        return solid;
    }

    private static long hash(long a, long b, long salt) {
        long h = a * 0x9E3779B97F4A7C15L ^ b * 0xC2B2AE3D27D4EB4FL ^ salt * 0x165667B19E3779F9L;
        h ^= h >>> 29;
        h *= 0xBF58476D1CE4E5B9L;
        h ^= h >>> 32;
        return h;
    }

    private static float unit(long h) {
        return (h >>> 40) / (float) (1L << 24);
    }

    private static boolean treeGround(FarBiomeStyle style) {
        BlockState t = style.top;
        return t.is(Blocks.GRASS_BLOCK) || t.is(Blocks.PODZOL) || t.is(Blocks.MUD) || t.is(Blocks.DIRT)
                || t.is(Blocks.SNOW_BLOCK) || t.is(Blocks.COARSE_DIRT) || t.is(Blocks.RED_SAND);
    }

    private static int radiusAt(FarBiomeStyle.Species sp, int rel, int h) {
        int r = sp.radius();
        switch (sp.canopy()) {
            case BLOB -> {
                if (rel < h - 2 || rel > h + 1) {
                    return -1;
                }
                return rel <= h - 1 ? r : (rel == h ? Math.max(1, r - 1) : 1);
            }
            case CONE -> {
                if (rel < 2 || rel > h + 1) {
                    return -1;
                }
                float t = (rel - 2) / (float) Math.max(1, h - 1);
                return Math.max(0, Math.round(r * (1.0f - t)));
            }
            case FLAT -> {
                if (rel < h - 1 || rel > h) {
                    return -1;
                }
                return rel == h - 1 ? r : Math.max(1, r - 1);
            }
            default -> {
                if (rel < h - 3 || rel > h + 1) {
                    return -1;
                }
                return rel == h + 1 ? Math.max(1, r - 1) : r;
            }
        }
    }

    private static void placeTrees(FarSeedSource src, int ox, int oz, int size, int w, int[] surface,
            FarBiomeStyle[] styles, int[] canopyLo, int[] canopyHi, BlockState[] canopyState, int[] trunkLo,
            int[] trunkHi, BlockState[] trunkState, int level) {
        int reach = FarTreeTemplates.REACH;
        int minGrid = Integer.MAX_VALUE;
        for (FarBiomeStyle s : styles) {
            if (s.treeGrid > 0) {
                minGrid = Math.min(minGrid, s.treeGrid);
            }
        }
        if (minGrid == Integer.MAX_VALUE) {
            return;
        }
        for (int gridSize = minGrid; gridSize <= 32; gridSize++) {
            boolean used = false;
            for (FarBiomeStyle s : styles) {
                if (s.treeGrid == gridSize) {
                    used = true;
                    break;
                }
            }
            if (!used) {
                continue;
            }
            int g = gridSize;
            int gx0 = Math.floorDiv(ox - reach, g);
            int gx1 = Math.floorDiv(ox + size + reach, g);
            int gz0 = Math.floorDiv(oz - reach, g);
            int gz1 = Math.floorDiv(oz + size + reach, g);
            for (int gz = gz0; gz <= gz1; gz++) {
                for (int gx = gx0; gx <= gx1; gx++) {
                    long h = hash(gx, gz, g);
                    int tx = gx * g + (int) ((h >>> 8) & 0xFFFF) % g;
                    int tz = gz * g + (int) ((h >>> 24) & 0xFFFF) % g;
                    int cx = Math.max(0, Math.min(31, Math.floorDiv(tx - ox, w)));
                    int cz = Math.max(0, Math.min(31, Math.floorDiv(tz - oz, w)));
                    int ci = cz * 32 + cx;
                    FarBiomeStyle style = styles[ci];
                    if (style.treeGrid != g || style.species.length == 0 || unit(h) > style.treeChance) {
                        continue;
                    }
                    if (!treeGround(style) || surface[ci] < src.seaLevel - 1) {
                        continue;
                    }
                    FarBiomeStyle.Species sp = style.species[(int) ((h >>> 48) & 0xFF) % style.species.length];
                    int th = sp.minHeight() + (int) ((h >>> 4) & 0xF) % (sp.maxHeight() - sp.minHeight() + 1);
                    int base = surface[ci];
                    int[] tpl = FarTreeTemplates.pick(sp, h);
                    if (tpl != null) {
                        for (int e : tpl) {
                            int bx = tx + FarTreeTemplates.dx(e);
                            int bz = tz + FarTreeTemplates.dz(e);
                            int lx = Math.floorDiv(bx - ox, w);
                            int lz = Math.floorDiv(bz - oz, w);
                            if (lx < 0 || lx > 31 || lz < 0 || lz > 31) {
                                continue;
                            }
                            if (w > 1 && (bx != ox + lx * w + (w >> 1) || bz != oz + lz * w + (w >> 1))) {
                                continue;
                            }
                            int i = lz * 32 + lx;
                            int y = base + 1 + FarTreeTemplates.dy(e);
                            if (FarTreeTemplates.log(e)) {
                                if (level == 0) {
                                    trunkLo[i] = Math.min(trunkLo[i], y);
                                    trunkHi[i] = Math.max(trunkHi[i], y);
                                    trunkState[i] = sp.log();
                                }
                                continue;
                            }
                            canopyLo[i] = Math.min(canopyLo[i], y);
                            canopyHi[i] = Math.max(canopyHi[i], y);
                            canopyState[i] = sp.leaves();
                        }
                        continue;
                    }
                    int r = sp.radius();
                    for (int dz = -r - 1; dz <= r + 1; dz++) {
                        for (int dx = -r - 1; dx <= r + 1; dx++) {
                            int bx = tx + dx;
                            int bz = tz + dz;
                            int lx = Math.floorDiv(bx - ox, w);
                            int lz = Math.floorDiv(bz - oz, w);
                            if (lx < 0 || lx > 31 || lz < 0 || lz > 31) {
                                continue;
                            }
                            if (w > 1) {
                                int centerX = ox + lx * w + (w >> 1);
                                int centerZ = oz + lz * w + (w >> 1);
                                if (bx != centerX || bz != centerZ) {
                                    continue;
                                }
                            }
                            int i = lz * 32 + lx;
                            if (dx == 0 && dz == 0 && level == 0) {
                                trunkLo[i] = Math.min(trunkLo[i], base + 1);
                                trunkHi[i] = Math.max(trunkHi[i], base + th);
                                trunkState[i] = sp.log();
                            }
                            int d2 = dx * dx + dz * dz;
                            for (int rel = 0; rel <= th + 1; rel++) {
                                int rad = radiusAt(sp, rel, th);
                                if (rad < 0 || d2 > rad * rad + (rad > 1 ? 1 : 0)) {
                                    continue;
                                }
                                int y = base + rel;
                                if (dx == 0 && dz == 0 && level == 0 && rel <= th) {
                                    continue;
                                }
                                canopyLo[i] = Math.min(canopyLo[i], y);
                                canopyHi[i] = Math.max(canopyHi[i], y);
                                canopyState[i] = sp.leaves();
                            }
                        }
                    }
                }
            }
        }
    }

    private static void forestMass(FarSeedSource src, int ox, int oz, int w, int[] surface, FarBiomeStyle[] styles,
            int[] canopyLo, int[] canopyHi, BlockState[] canopyState) {
        for (int z = 0; z < 32; z++) {
            for (int x = 0; x < 32; x++) {
                int i = z * 32 + x;
                FarBiomeStyle s = styles[i];
                if (s.treeGrid <= 0 || s.species.length == 0 || !treeGround(s) || surface[i] < src.seaLevel - 1) {
                    continue;
                }
                FarBiomeStyle.Species sp = s.species[0];
                float area = (float) Math.PI * sp.radius() * sp.radius();
                float coverage = Math.min(1.0f, s.treeChance * area / (s.treeGrid * (float) s.treeGrid));
                int bx = ox + x * w;
                int bz = oz + z * w;
                long h = hash(bx, bz, 77);
                boolean keep = coverage >= 0.45f || unit(h) < coverage * 1.4f;
                if (!keep) {
                    continue;
                }
                int avg = (sp.minHeight() + sp.maxHeight()) / 2;
                canopyLo[i] = surface[i] + 1;
                canopyHi[i] = surface[i] + avg + 1;
                FarBiomeStyle.Species pick = s.species[(int) ((h >>> 50) & 0xFF) % s.species.length];
                canopyState[i] = pick.leaves();
            }
        }
    }

    private static int[] column(FarSeedSource src, FarLooks looks, FarTintView view, BlockPos.MutableBlockPos pos,
            int bx, int bz, int surface, Holder<Biome> biome, FarBiomeStyle style, int level, int cLo, int cHi,
            BlockState cState, int tLo, int tHi, BlockState tState, int[] sY, BlockState[] sS) {
        boolean built = sY != null && sY.length > 0;
        Spans sp = SPANS.get();
        sp.clear();
        int minY = src.minY;
        int sea = src.seaLevel;
        int s = surface - minY;
        boolean under = surface < sea - 1;
        BlockState top = style.top;
        BlockState filler = style.filler;
        if (under) {
            top = style.floor;
            filler = style.floor;
        } else if (style.badlands && surface > sea + 10) {
            int band = Math.floorMod(surface / 3, 5);
            top = switch (band) {
                case 0 -> Blocks.TERRACOTTA.defaultBlockState();
                case 1 -> Blocks.DYED_TERRACOTTA.pick(DyeColor.ORANGE).defaultBlockState();
                case 2 -> Blocks.DYED_TERRACOTTA.pick(DyeColor.YELLOW).defaultBlockState();
                case 3 -> Blocks.DYED_TERRACOTTA.pick(DyeColor.BROWN).defaultBlockState();
                default -> Blocks.DYED_TERRACOTTA.pick(DyeColor.RED).defaultBlockState();
            };
            filler = Blocks.TERRACOTTA.defaultBlockState();
        }
        boolean snowy = false;
        if (!under) {
            try {
                snowy = style.snowy || biome.value().coldEnoughToSnow(new BlockPos(bx, surface + 1, bz), sea);
            } catch (RuntimeException ignored) {
                snowy = style.snowy;
            }
        }
        boolean grassTop = top.is(Blocks.GRASS_BLOCK) || top.is(Blocks.PODZOL) || top.is(Blocks.MYCELIUM);
        if (snowy && grassTop) {
            if (level == 0) {
                top = top.hasProperty(SnowyBlock.SNOWY) ? top.setValue(SnowyBlock.SNOWY, true) : top;
            } else {
                top = Blocks.SNOW_BLOCK.defaultBlockState();
            }
        }
        int depth = style.depth;
        int stoneTop = s - depth;
        int floorSky = under ? Math.max(0, 15 - (sea - 1 - surface)) : 15;
        if (stoneTop > 0) {
            sp.add(0, stoneTop, Blocks.STONE.defaultBlockState(), floorSky);
        }
        int fillStart = Math.max(0, stoneTop);
        sp.add(fillStart, s - fillStart, filler, floorSky);
        sp.add(s, 1, top, floorSky);
        if (under) {
            int waterTop = sea - 1 - minY;
            boolean frozen = style.frozenWater;
            if (!frozen) {
                try {
                    frozen = biome.value().coldEnoughToSnow(new BlockPos(bx, sea, bz), sea);
                } catch (RuntimeException ignored) {
                }
            }
            if (frozen) {
                sp.add(s + 1, waterTop - s - 1, Blocks.WATER.defaultBlockState(), 15);
                sp.add(waterTop, 1, Blocks.ICE.defaultBlockState(), 15);
            } else {
                sp.add(s + 1, waterTop - s, Blocks.WATER.defaultBlockState(), 15);
            }
        } else {
            int above = s + 1;
            if (tState != null && tHi >= tLo) {
                sp.add(tLo - minY, tHi - tLo + 1, tState, 15);
                above = Math.max(above, tHi - minY + 1);
            }
            if (cState != null && cHi >= cLo) {
                int lo = cLo - minY;
                int hi = cHi - minY;
                if (tState != null && tHi >= tLo) {
                    lo = Math.max(lo, tHi - minY + 1);
                }
                if (hi >= lo) {
                    sp.add(lo, hi - lo + 1, cState, 15);
                }
            } else if (level == 0 && tState == null && !built) {
                if (snowy && grassTop) {
                    sp.add(above, 1, Blocks.SNOW.defaultBlockState(), 15);
                } else if (top.is(Blocks.GRASS_BLOCK) && unit(hash(bx, bz, GROUND_GRASS)) < style.grassChance
                        && FarIngest.keepCross(bx, surface + 1, bz)) {
                    sp.add(above, 1, Blocks.SHORT_GRASS.defaultBlockState(), 15);
                }
            }
        }
        if (built) {
            for (int k = 0; k < sY.length; k++) {
                int yy = sY[k] - minY;
                if (yy >= 0 && yy < src.height) {
                    sp.add(yy, 1, sS[k], 15);
                }
            }
        }
        return quantize(sp, level, looks, view, pos, bx, bz, minY, biome);
    }

    private static int[] quantize(Spans sp, int level, FarLooks looks, FarTintView view, BlockPos.MutableBlockPos pos,
            int bx, int bz, int minY, Holder<Biome> biome) {
        int u = FarKeys.vunit(level);
        int maxCell = 0;
        for (int i = 0; i < sp.n; i++) {
            maxCell = Math.max(maxCell, (sp.y0[i] + sp.len[i] + u - 1) / u);
        }
        maxCell = Math.min(maxCell, 1023);
        int[][] cells = CELLS.get();
        int[] top = cells[0];
        int[] sky = cells[1];
        BlockState[] st = CELL_STATES.get();
        int[] cov = cells[2];
        int[] leafy = cells[3];
        Arrays.fill(top, 0, maxCell, -1);
        Arrays.fill(st, 0, maxCell, null);
        Arrays.fill(cov, 0, maxCell, 0);
        Arrays.fill(leafy, 0, maxCell, 0);
        for (int i = 0; i < sp.n; i++) {
            int a = sp.y0[i];
            int b = a + sp.len[i];
            if (level > 0 && looks.header(looks.lookOf(sp.state[i])) != 0
                    && FarLooks.shape(looks.header(looks.lookOf(sp.state[i]))) == FarLooks.SHAPE_CROSS) {
                continue;
            }
            boolean leaf = sp.state[i].is(net.minecraft.tags.BlockTags.LEAVES);
            for (int c = a / u; c < Math.min(maxCell, (b + u - 1) / u); c++) {
                int overlap = Math.min(b, (c + 1) * u) - Math.max(a, c * u);
                cov[c] += overlap;
                if (leaf) {
                    leafy[c] += overlap;
                }
                if (b >= top[c]) {
                    top[c] = b;
                    st[c] = sp.state[i];
                    sky[c] = sp.sky[i];
                }
            }
        }
        if (u > 1) {
            int topSolid = -1;
            for (int k = maxCell - 1; k >= 0; k--) {
                if (st[k] != null && !st[k].is(Blocks.WATER) && !st[k].is(net.minecraft.tags.BlockTags.LEAVES)) {
                    topSolid = k;
                    break;
                }
            }
            for (int k = 0; k < maxCell; k++) {
                if (st[k] != null && k != topSolid) {
                    boolean leafTop = st[k].is(net.minecraft.tags.BlockTags.LEAVES);
                    if (leafTop ? leafy[k] * 4 < u : cov[k] * 2 < u) {
                        st[k] = null;
                    }
                }
            }
        }
        int[] out = new int[maxCell * 3];
        int n = 0;
        int c = 0;
        //READ AGENTS.MD BEFORE EDITING THIS FILE - it saves you a lot of tokens!
        while (c < maxCell) {
            if (st[c] == null) {
                c++;
                continue;
            }
            BlockState s = st[c];
            int start = c;
            int last = c;
            while (c < maxCell && st[c] == s) {
                last = c;
                c++;
            }
            int len = c - start;
            int look = looks.lookOf(s);
            int ti = looks.tintIndexOf(look);
            int tint = FarTints.WHITE;
            if (ti >= 0) {
                pos.set(bx, minY + last * u, bz);
                tint = FarTints.color(s, ti, view.at(biome, s), pos);
            }
            int stateId = s.is(Blocks.WATER) ? FarStateIds.WATER : FarStateIds.id(s);
            out[n * 3] = FarTileData.lo(start, len, sky[last], 0);
            out[n * 3 + 1] = stateId;
            out[n * 3 + 2] = tint;
            n++;
        }
        return Arrays.copyOf(out, n * 3);
    }
}
