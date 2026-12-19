
package com.pebbles_boon.metalrender.render.chunk;

import com.pebbles_boon.metalrender.render.GlTextureAccess;
import com.pebbles_boon.metalrender.MetalRenderClient;
import com.pebbles_boon.metalrender.config.MetalRenderConfig;
import com.pebbles_boon.metalrender.nativebridge.NativeBridge;
import com.pebbles_boon.metalrender.nativebridge.NativeMemory;
import com.pebbles_boon.metalrender.performance.BuildBudgetEstimator;
import com.pebbles_boon.metalrender.performance.MetalRenderProfiler;
import com.pebbles_boon.metalrender.performance.PerformanceController;
import com.pebbles_boon.metalrender.util.MetalLogger;
import it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap;
import it.unimi.dsi.fastutil.longs.Long2ObjectOpenHashMap;
import it.unimi.dsi.fastutil.longs.LongOpenHashSet;
import it.unimi.dsi.fastutil.objects.Object2IntOpenHashMap;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.Arrays;
import java.util.IdentityHashMap;
import java.util.List;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.block.BlockStateModelSet;
import net.minecraft.client.renderer.block.dispatch.BlockStateModel;
import net.minecraft.client.renderer.block.dispatch.BlockStateModelPart;
import net.minecraft.client.renderer.texture.TextureHandle;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.resources.Identifier;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.util.RandomSource;
import net.minecraft.util.TriState;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.LeavesBlock;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.material.FluidState;
import net.minecraft.world.phys.Vec3;
import org.joml.Vector3f;

public class ChunkMesher {
    static final int VERTEX_STRIDE = 16;
    static final int QUAD_RECORD_STRIDE = 16;
    static final int VERTEX_FORMAT_UNCOMPRESSED = 0;
    static final int VERTEX_FORMAT_COMPRESSED_QUAD = 1;
    static final int[][] FACE_VERTS = {
            { 0, 0, 1, 0, 0, 0, 1, 0, 0, 1, 0, 1 },
            { 0, 1, 0, 0, 1, 1, 1, 1, 1, 1, 1, 0 },
            { 1, 1, 0, 1, 0, 0, 0, 0, 0, 0, 1, 0 },
            { 0, 1, 1, 0, 0, 1, 1, 0, 1, 1, 1, 1 },
            { 0, 1, 0, 0, 0, 0, 0, 0, 1, 0, 1, 1 },
            { 1, 1, 1, 1, 0, 1, 1, 0, 0, 1, 1, 0 },
    };
    static final int[][] UV_PAT = { { 0, 0 }, { 0, 1 }, { 1, 1 }, { 1, 0 } };
    static final int SECTION_SIZE = 16;
    static final int BIOME_TINT_SLOTS = 4;
    static final int PADDED_RADIUS = 2;
    static final int PADDED_SIZE = SECTION_SIZE + PADDED_RADIUS * 2;
    static final int PADDED_VOLUME = PADDED_SIZE * PADDED_SIZE * PADDED_SIZE;
    static final int MAX_QUADS = SECTION_SIZE * SECTION_SIZE * SECTION_SIZE * 6;
    static final int VERTEX_BUF_SIZE = MAX_QUADS * 4 * VERTEX_STRIDE;
    static final byte WATER_ALPHA = (byte) 168;
    static final byte TRANSLUCENT_BLOCK_ALPHA = (byte) 0xFF;
    static final float FLUID_EPSILON = 1.0f / 128.0f;
    static final float GRASS_OVERLAY_OFFSET = 1.0f / 256.0f;
    static final int UPLOAD_PARALLELISM = Math.min(6,
            Math.max(3, Runtime.getRuntime().availableProcessors() / 2));
    static final java.util.concurrent.Semaphore UPLOAD_SEMAPHORE = new java.util.concurrent.Semaphore(
            UPLOAD_PARALLELISM);
    static final java.util.concurrent.atomic.AtomicLong BUILD_WALL_ACC = new java.util.concurrent.atomic.AtomicLong(
            0L);
    static final java.util.concurrent.atomic.AtomicInteger BUILD_WALL_CNT = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_INVALID = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_EMPTY = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_BUILT = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_SUBMIT = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_CANCEL = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_REPLACE = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_NEW = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_MARKDIRTY = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_CONTENTCHANGED = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_FACE_TESTS = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_FACE_CULLED = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger DIAG_FACE_SHAPE = new java.util.concurrent.atomic.AtomicInteger(
            0);

    static final int STAGING_INITIAL_SOLID = 256 * 1024;
    static final int STAGING_INITIAL_WATER = 64 * 1024;
    static final int STAGING_INITIAL_BUCKET = 256 * 1024;

    static final class GrowableStagingBuffer {
        ByteBuffer buf;

        GrowableStagingBuffer(int initialCapacity) {
            this.buf = ByteBuffer.allocateDirect(initialCapacity)
                    .order(ByteOrder.nativeOrder());
        }

        void clear() {
            buf.clear();
        }

        void ensureRemaining(int need) {
            if (buf.remaining() < need) {
                grow(buf.position() + need);
            }
        }

        void ensureCapacity(int need) {
            if (buf.capacity() < need) {
                grow(need);
            }
        }

        void growPreservingPrefix(int minCapacity, int prefixBytes) {
            if (buf.capacity() >= minCapacity) {
                return;
            }
            int newCapacity = buf.capacity() * 2;
            while (newCapacity < minCapacity) {
                newCapacity *= 2;
            }
            ByteBuffer grown = ByteBuffer.allocateDirect(newCapacity)
                    .order(ByteOrder.nativeOrder());
            ByteBuffer src = buf.duplicate();
            src.position(0);
            src.limit(Math.min(prefixBytes, buf.capacity()));
            grown.put(src);
            grown.position(prefixBytes);
            buf = grown;
        }

        void grow(int minCapacity) {
            int newCapacity = buf.capacity() * 2;
            while (newCapacity < minCapacity) {
                newCapacity *= 2;
            }
            ByteBuffer grown = ByteBuffer.allocateDirect(newCapacity)
                    .order(ByteOrder.nativeOrder());
            buf.flip();
            grown.put(buf);
            buf = grown;
        }
    }

    static final ThreadLocal<GrowableStagingBuffer> VERTEX_BUF_POOL = ThreadLocal
            .withInitial(() -> new GrowableStagingBuffer(STAGING_INITIAL_SOLID));
    static final ThreadLocal<GrowableStagingBuffer> WATER_BUF_POOL = ThreadLocal
            .withInitial(() -> new GrowableStagingBuffer(STAGING_INITIAL_WATER));
    static final ThreadLocal<GrowableStagingBuffer> FACE_BUCKET_BUF_POOL = ThreadLocal
            .withInitial(() -> new GrowableStagingBuffer(STAGING_INITIAL_BUCKET));

    static final Direction[] ALL_DIRECTIONS = Direction.values();

    static final int BATCH_REG_CAPACITY = 2048;
    static final int BATCH_REG_STRIDE = 9;
    public static final int NEIGHBOR_MISSING_MINUS_X = 1;
    public static final int NEIGHBOR_MISSING_PLUS_X = 2;
    public static final int NEIGHBOR_MISSING_MINUS_Z = 4;
    public static final int NEIGHBOR_MISSING_PLUS_Z = 8;
    static final int MAX_STASHED_VARIANTS = 384;

    public static class ChunkMeshData {
        public final long bufferHandle;
        public final int quadCount;
        public final int chunkX;
        public final int chunkY;
        public final int chunkZ;
        public final long visibilityMask;
        public final int[] facingQuadCounts;
        public final int buildPlayerCX, buildPlayerCY, buildPlayerCZ;
        public final int lodTier;
        public final byte missingNeighborMask;
        public final int opaqueFormat;
        public boolean tiered;

        public ChunkMeshData(long bufferHandle, int quadCount, int chunkX, int chunkY, int chunkZ,
                int buildPlayerCX, int buildPlayerCY, int buildPlayerCZ) {
            this(bufferHandle, quadCount, chunkX, chunkY, chunkZ, buildPlayerCX, buildPlayerCY, buildPlayerCZ, 0L,
                    new int[7], 0, (byte) 0, VERTEX_FORMAT_UNCOMPRESSED);
        }

        public ChunkMeshData(long bufferHandle, int quadCount, int chunkX, int chunkY, int chunkZ,
                int buildPlayerCX, int buildPlayerCY, int buildPlayerCZ, long visibilityMask, int[] facingQuadCounts,
                int lodTier, byte missingNeighborMask) {
            this(bufferHandle, quadCount, chunkX, chunkY, chunkZ, buildPlayerCX, buildPlayerCY, buildPlayerCZ,
                    visibilityMask, facingQuadCounts, lodTier, missingNeighborMask,
                    VERTEX_FORMAT_UNCOMPRESSED);
        }

        public ChunkMeshData(long bufferHandle, int quadCount, int chunkX, int chunkY, int chunkZ,
                int buildPlayerCX, int buildPlayerCY, int buildPlayerCZ, long visibilityMask, int[] facingQuadCounts,
                int lodTier, byte missingNeighborMask, int opaqueFormat) {
            this.bufferHandle = bufferHandle;
            this.quadCount = quadCount;
            this.chunkX = chunkX;
            this.chunkY = chunkY;
            this.chunkZ = chunkZ;
            this.buildPlayerCX = buildPlayerCX;
            this.buildPlayerCY = buildPlayerCY;
            this.buildPlayerCZ = buildPlayerCZ;
            this.visibilityMask = visibilityMask;
            this.facingQuadCounts = facingQuadCounts != null ? Arrays.copyOf(facingQuadCounts, 14) : new int[14];
            this.lodTier = lodTier;
            this.missingNeighborMask = missingNeighborMask;
            this.opaqueFormat = opaqueFormat;
        }

        public int getChunkX() {
            return this.chunkX;
        }

        public int getChunkY() {
            return this.chunkY;
        }

        public int getChunkZ() {
            return this.chunkZ;
        }
    }

    static final class StashedVariants {
        final ChunkMeshData[] byTier = new ChunkMeshData[3];
        final long[] epoch = new long[3];
        final long[] stamp = new long[3];
        int liveSlots;
    }

    static volatile int lodThermalBias = 0;
    static volatile int lodForceCoarse = 0;

    static final java.util.concurrent.ConcurrentHashMap<Long, Integer> lodTierOverrides = new java.util.concurrent.ConcurrentHashMap<>(
            256);

    public static void setLodThermalBias(int bias) {
        lodThermalBias = Math.max(0, Math.min(2, bias));
    }

    public static void setLodTierOverride(long key, int tier) {
        if (tier <= 0) {
            lodTierOverrides.remove(key);
        } else {
            lodTierOverrides.put(key, Math.max(1, Math.min(2, tier)));
        }
    }

    public static void clearLodTierOverrides() {
        lodTierOverrides.clear();
    }

    public static int applyLodTierOverride(long key, int ringTier) {
        Integer override = lodTierOverrides.get(key);
        return override != null && override > ringTier ? override : ringTier;
    }

    public static void setLodForceCoarse(int cap) {
        lodForceCoarse = Math.max(0, Math.min(2, cap));
    }

    public static int lodNearRing() {
        MetalRenderConfig cfg = MetalRenderClient.getConfig();
        return cfg == null ? 6 : Math.max(2, cfg.lodNearChunks - lodThermalBias * 2);
    }

    public static int lodMidRing() {
        MetalRenderConfig cfg = MetalRenderClient.getConfig();
        return cfg == null ? 14 : Math.max(lodNearRing() + 2, cfg.lodMidChunks - lodThermalBias * 4);
    }

    public static int lodTierForDistance(int chunkDist) {
        MetalRenderConfig cfg = MetalRenderClient.getConfig();
        if (cfg == null || !cfg.enableDistanceLod) {
            return 0;
        }
        int bias = lodThermalBias;
        int near = Math.max(2, cfg.lodNearChunks - bias * 2);
        int mid = Math.max(near + 2, cfg.lodMidChunks - bias * 4);
        int tier;
        if (chunkDist <= near) {
            tier = 0;
        } else if (chunkDist <= mid) {
            tier = 1;
        } else {
            tier = 2;
        }
        int cap = lodForceCoarse;
        if (cap > 0 && tier < cap) {
            tier = cap;
        }
        return tier;
    }

    final Long2ObjectOpenHashMap<ChunkMeshData> meshCache;

    final Long2ObjectOpenHashMap<StashedVariants> stashedVariants = new Long2ObjectOpenHashMap<>(512);
    final Long2LongOpenHashMap contentEpochByKey = new Long2LongOpenHashMap();
    final Long2LongOpenHashMap meshEpochByKey = new Long2LongOpenHashMap();
    final Object variantLock = new Object();
    int stashedVariantCount;
    long variantTick;

    final java.util.ArrayList<ChunkMeshData> cachedMeshSnapshot = new java.util.ArrayList<>(8192);
    volatile int cachedSnapshotGen = Integer.MIN_VALUE;
    final LongOpenHashSet pendingKeys = new LongOpenHashSet();
    final LongOpenHashSet dirtyKeys = new LongOpenHashSet();
    final LongOpenHashSet emptyKeys = new LongOpenHashSet();
    final long[] batchRegData = new long[BATCH_REG_CAPACITY * BATCH_REG_STRIDE];
    int batchRegCount = 0;

    final java.util.concurrent.ThreadPoolExecutor immediatePool;
    final java.util.concurrent.ThreadPoolExecutor backgroundPool;

    final Long2LongOpenHashMap dirtyGeneration = new Long2LongOpenHashMap();
    final Long2LongOpenHashMap builtBlockLightHashByKey = new Long2LongOpenHashMap();
    final Long2LongOpenHashMap builtSkyLightHashByKey = new Long2LongOpenHashMap();
    final java.util.concurrent.atomic.AtomicLong globalBuildGeneration = new java.util.concurrent.atomic.AtomicLong();
    final Long2LongOpenHashMap pendingVisibleSectionNanos = new Long2LongOpenHashMap();
    final Long2LongOpenHashMap pendingBlockUpdateNanos = new Long2LongOpenHashMap();

    long deviceHandle;
    boolean initialized;
    long globalInXBuf;

    final java.util.concurrent.atomic.AtomicInteger meshCountAtomic = new java.util.concurrent.atomic.AtomicInteger(
            0);
    final java.util.concurrent.atomic.AtomicInteger vertexCountAtomic = new java.util.concurrent.atomic.AtomicInteger(
            0);
    final java.util.concurrent.atomic.AtomicInteger connectivityDirtyGeneration = new java.util.concurrent.atomic.AtomicInteger();
    final java.util.concurrent.atomic.AtomicInteger meshUpdateGeneration = new java.util.concurrent.atomic.AtomicInteger(
            0);

    final int immediateThreadCount;
    final int backgroundThreadCount;

    final java.util.concurrent.atomic.AtomicLong visibleSectionLatencyAccNs = new java.util.concurrent.atomic.AtomicLong(
            0L);
    final java.util.concurrent.atomic.AtomicInteger visibleSectionLatencySamples = new java.util.concurrent.atomic.AtomicInteger(
            0);
    final java.util.concurrent.atomic.AtomicLong blockUpdateLatencyAccNs = new java.util.concurrent.atomic.AtomicLong(
            0L);
    final java.util.concurrent.atomic.AtomicInteger blockUpdateLatencySamples = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger COMPRESS_ATTEMPTS = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.atomic.AtomicInteger COMPRESS_SUCCESS = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final boolean CIRCULAR_BUILD_RANGE = MetalRenderConfig.getBool("metalrender.circularDistance", true);

    record BuildRange(int x, int z, int distance) {
    }

    volatile BuildRange buildRange;

    public void updateBuildRange(int x, int z, int distance) {
        BuildRange previous = buildRange;
        if (previous == null || previous.x != x || previous.z != z || previous.distance != distance) {
            buildRange = new BuildRange(x, z, distance);
        }
    }

    public boolean isInBuildRange(int x, int z) {
        BuildRange range = buildRange;
        return !CIRCULAR_BUILD_RANGE || range == null || net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                range.x, range.z, range.distance, x, z);
    }

    public LongOpenHashSet getConnectivityDirtySnapshot() {
        synchronized (dirtyKeys) {
            return new LongOpenHashSet(dirtyKeys);
        }
    }

    public ChunkMeshData[] getConnectivityMeshSnapshot() {
        synchronized (meshCache) {
            return meshCache.values().toArray(new ChunkMeshData[0]);
        }
    }

    static final boolean COMPRESS_BYTE_ORDER = MetalRenderConfig.getBool("metalrender.compressByteOrder", true);
    static final boolean VERIFY_COMPRESS = MetalRenderConfig.getBool("metalrender.verifyCompress", false);

    static boolean quadTiersWanted() {
        MetalRenderConfig cfg = MetalRenderClient.getConfig();
        return MetalRenderConfig.getBool("metalrender.quadTiers", cfg == null || cfg.gpuDrivenTerrain);
    }

    static final boolean QUAD_CENSUS = MetalRenderConfig.getBool("metalrender.quadCensus", false);
    static final ThreadLocal<QuadTiers.Section> TIER_SECTION = ThreadLocal.withInitial(QuadTiers.Section::new);
    static final boolean ARENA_WATER = MetalRenderConfig.getBool("metalrender.arenaWater", true);
    static final boolean MERGE_FLUID_TOPS = MetalRenderConfig.getBool("metalrender.mergeFluidTops", true);
    static final ThreadLocal<long[]> FLUID_TOP_GRID = ThreadLocal.withInitial(() -> new long[16 * 16 * 16]);
    static final java.util.concurrent.atomic.AtomicInteger TIER_VERIFIED = new java.util.concurrent.atomic.AtomicInteger();
    static volatile boolean arenaReady;

    static volatile int[] hostBlockIdTable;
    static volatile ChunkMesher hostInstance;

    public static void setBlockIdTable(int[] stateIdToBlockId) {
        hostBlockIdTable = stateIdToBlockId;
        ChunkMesher m = hostInstance;
        if (m != null) {
            m.markAllDirty();
        }
    }

    public static int hostBlockId(int stateId) {
        int[] t = hostBlockIdTable;
        return t != null && stateId >= 0 && stateId < t.length ? t[stateId] & 0xFFFF : 0;
    }

    public static boolean hostStreamWanted() {
        com.pebbles_boon.metalrender.api.ShaderHost h = com.pebbles_boon.metalrender.api.MetalRenderApi.getShaderHost();
        return h != null && h.isActive() && hostBlockIdTable != null;
    }

    public static boolean tiersActive() {
        return arenaReady && MetalRenderClient.isBackendMode();
    }

    public static boolean quadCensus() {
        return QUAD_CENSUS;
    }

    public static synchronized void configureArena(int renderDistanceChunks) {
        String path = System.getProperty("metalrender.terrainPath", "auto");
        if (arenaReady || !quadTiersWanted() || !MetalRenderClient.isBackendMode() || !NativeBridge.isLibLoaded()
                || "mesh".equals(path) || "vertex".equals(path)) {
            return;
        }
        try {
            long ramMb = NativeBridge.nGetPhysicalMemory() >> 20;
            int defaultCap = (int) Math.min(8192L, (ramMb / 4) / 128 * 128);
            int capMb = Integer.getInteger("metalrender.arenaCapMb", Math.max(512, defaultCap));
            boolean gpuCull = MetalRenderConfig.getBool("metalrender.gpuCull", true);
            boolean oracle = MetalRenderConfig.getBool("metalrender.cullOracle", false);
            arenaReady = NativeBridge.nArenaConfigure(renderDistanceChunks, capMb, gpuCull, oracle);
            MetalRenderConfig cfg = MetalRenderClient.getConfig();
            NativeBridge
                    .nSetArenaHizCull(MetalRenderConfig.getBool("metalrender.hizCull", cfg == null || cfg.hizCulling));
            MetalLogger.info("terrain arena %s (cap %d MB, gpuCull=%s, oracle=%s)",
                    arenaReady ? "ready" : "unavailable",
                    capMb, gpuCull, oracle);
        } catch (Throwable t) {
            MetalLogger.warn("terrain arena configure failed: %s", t.toString());
            arenaReady = false;
        }
    }

    public static void setAtlasSprites(
            java.util.List<net.minecraft.client.renderer.texture.TextureAtlasSprite> sprites) {
        try {
            QuadTiers.SpriteTable table = QuadTiers.SpriteTable.fromAtlas(sprites);
            QuadTiers.setSpriteTable(table);
            if (NativeBridge.isLibLoaded() && table.count > 0) {
                NativeBridge.nArenaSetSprites(table.toNative(), table.count);
            }
        } catch (Throwable t) {
            MetalLogger.warn("sprite table build failed: %s", t.toString());
        }
    }

    static final java.util.concurrent.atomic.AtomicInteger COMPRESS_VERIFIED = new java.util.concurrent.atomic.AtomicInteger();
    static final java.util.concurrent.atomic.AtomicLong COMPRESS_VERIFY_BAD = new java.util.concurrent.atomic.AtomicLong();

    public static long getCompressVerifyBad() {
        return COMPRESS_VERIFY_BAD.get();
    }

    static final java.util.concurrent.ConcurrentHashMap<String, java.util.concurrent.atomic.AtomicInteger> COMPRESS_REJECTS = new java.util.concurrent.ConcurrentHashMap<>();
    static final java.util.concurrent.atomic.AtomicInteger REBUILD_COUNT = new java.util.concurrent.atomic.AtomicInteger(
            0);
    static final java.util.concurrent.ConcurrentHashMap<String, java.util.concurrent.atomic.AtomicInteger> REBUILD_REASONS = new java.util.concurrent.ConcurrentHashMap<>();
    static {
        for (String r : new String[] { "empty", "short_buffer", "exception", "normal_mismatch",
                "color_mismatch", "alpha", "uv_degenerate", "uv_order", "plane_y", "plane_y_size",
                "grid_y", "bounds_y", "plane_x", "plane_x_size", "grid_x", "overlay_x", "bounds_x",
                "plane_z", "plane_z_size", "grid_z", "overlay_z", "bounds_z", "bounds", "size",
                "position", "dirty", "content_changed", "mark_all_dirty" }) {
            COMPRESS_REJECTS.put(r, new java.util.concurrent.atomic.AtomicInteger());
            REBUILD_REASONS.put(r, new java.util.concurrent.atomic.AtomicInteger());
        }
    }
    final java.util.concurrent.atomic.AtomicLong residentQuadBytesAcc = new java.util.concurrent.atomic.AtomicLong(
            0L);
    final java.util.concurrent.atomic.AtomicLong totalQuadCountAcc = new java.util.concurrent.atomic.AtomicLong(
            0L);

    static void noteCompressReject(String reason) {
        java.util.concurrent.atomic.AtomicInteger c = COMPRESS_REJECTS.get(reason);
        if (c != null)
            c.incrementAndGet();
    }

    public static int getCompressAttempts() {
        return COMPRESS_ATTEMPTS.get();
    }

    public static int getCompressSuccess() {
        return COMPRESS_SUCCESS.get();
    }

    public static java.util.Map<String, Integer> getCompressRejectCounts() {
        java.util.HashMap<String, Integer> out = new java.util.HashMap<>();
        for (var e : COMPRESS_REJECTS.entrySet()) {
            out.put(e.getKey(), e.getValue().get());
        }
        return out;
    }

    public static int getRebuildCount() {
        return REBUILD_COUNT.get();
    }

    public static java.util.Map<String, Integer> getRebuildReasonCounts() {
        java.util.HashMap<String, Integer> out = new java.util.HashMap<>();
        for (var e : REBUILD_REASONS.entrySet()) {
            out.put(e.getKey(), e.getValue().get());
        }
        return out;
    }

    public static void noteRebuild(String reason) {
        REBUILD_COUNT.incrementAndGet();
        if (reason != null) {
            REBUILD_REASONS.computeIfAbsent(reason, k -> new java.util.concurrent.atomic.AtomicInteger())
                    .incrementAndGet();
        }
    }

    public static void noteRebuildBulk(String reason, int count) {
        if (count <= 0)
            return;
        REBUILD_COUNT.addAndGet(count);
        if (reason != null) {
            java.util.concurrent.atomic.AtomicInteger c = REBUILD_REASONS.get(reason);
            if (c != null)
                c.addAndGet(count);
        }
    }

    public double getBuilderBusyPct() {
        int total = immediateThreadCount + backgroundThreadCount;
        if (total <= 0)
            return 0.0;
        return 100.0 * getBuilderActiveCount() / (double) total;
    }

    public double getImmediateBusyPct() {
        if (immediateThreadCount <= 0 || immediatePool == null)
            return 0.0;
        return 100.0 * immediatePool.getActiveCount() / (double) immediateThreadCount;
    }

    public double getBackgroundBusyPct() {
        if (backgroundThreadCount <= 0 || backgroundPool == null)
            return 0.0;
        return 100.0 * backgroundPool.getActiveCount() / (double) backgroundThreadCount;
    }

    public long getResidentQuadBytes() {
        return residentQuadBytesAcc.get();
    }

    public long getTotalQuadCount() {
        return totalQuadCountAcc.get();
    }

    public double getQuadsPerColumn() {
        long quads = totalQuadCountAcc.get();
        if (quads <= 0)
            return 0.0;
        LongOpenHashSet columns;
        synchronized (meshCache) {
            columns = new LongOpenHashSet(meshCache.size());
            for (var e : meshCache.values()) {
                if (e == null)
                    continue;
                columns.add((((long) e.chunkX) << 32) | (e.chunkZ & 0xFFFFFFFFL));
            }
        }
        if (columns.isEmpty())
            return 0.0;
        return (double) quads / (double) columns.size();
    }

    public int getDrawnQuadCount() {
        try {
            long[] out = new long[4];
            int n = NativeBridge.nGetQuadStats(out);
            if (n >= 3)
                return (int) Math.max(0L, out[2]);
        } catch (Throwable ignored) {
        }
        return (int) Math.min(Integer.MAX_VALUE, totalQuadCountAcc.get());
    }

    // chunk mesher
    public ChunkMesher() {
        hostInstance = this;
        this.meshCache = new Long2ObjectOpenHashMap<>();
        this.dirtyGeneration.defaultReturnValue(0L);
        this.builtBlockLightHashByKey.defaultReturnValue(0L);
        this.builtSkyLightHashByKey.defaultReturnValue(0L);
        this.contentEpochByKey.defaultReturnValue(0L);
        this.meshEpochByKey.defaultReturnValue(0L);
        this.pendingVisibleSectionNanos.defaultReturnValue(0L);
        this.pendingBlockUpdateNanos.defaultReturnValue(0L);

        int processors = Runtime.getRuntime().availableProcessors();
        int perf = NativeBridge.isLibLoaded() ? NativeBridge.nGetPerfCoreCount() : -1;
        if (perf <= 0)
            perf = Math.max(2, processors / 2);
        boolean sizedPools = MetalRenderConfig.getBool("metalrender.pool", true);
        this.immediateThreadCount = sizedPools ? Math.max(1, perf / 2) : Math.max(3, Math.min(6, processors / 3 + 1));
        this.backgroundThreadCount = sizedPools ? Math.max(2, perf - immediateThreadCount - 1)
                : Math.max(4, Math.min(8, processors - 2));
        MetalLogger.info("builder pools: perf=%d immediate=%d background=%d", perf, immediateThreadCount,
                backgroundThreadCount);

        final java.util.concurrent.ThreadFactory immediateFactory = r -> {
            Thread t = new Thread(() -> {
                lowerBuilderQos();
                r.run();
            }, "MetalRender-MeshBuilder-Immediate");
            t.setDaemon(true);
            t.setPriority(Thread.NORM_PRIORITY - 1);
            return t;
        };
        final java.util.concurrent.ThreadFactory backgroundFactory = r -> {
            Thread t = new Thread(() -> {
                lowerBuilderQos();
                r.run();
            }, "MetalRender-MeshBuilder-Background");
            t.setDaemon(true);
            t.setPriority(Thread.NORM_PRIORITY - 2);
            return t;
        };

        this.immediatePool = new java.util.concurrent.ThreadPoolExecutor(
                immediateThreadCount, immediateThreadCount, 10L,
                java.util.concurrent.TimeUnit.SECONDS,
                new java.util.concurrent.PriorityBlockingQueue<>(), immediateFactory);
        this.immediatePool.allowCoreThreadTimeOut(true);
        this.backgroundPool = new java.util.concurrent.ThreadPoolExecutor(
                backgroundThreadCount, backgroundThreadCount, 10L,
                java.util.concurrent.TimeUnit.SECONDS,
                new java.util.concurrent.PriorityBlockingQueue<>(), backgroundFactory);
        this.backgroundPool.allowCoreThreadTimeOut(true);
    }

    static volatile boolean qosUnavailable;

    static void lowerBuilderQos() {
        if (qosUnavailable || !NativeBridge.isLibLoaded())
            return;
        try {
            NativeBridge.nSetThreadQos(0x11);
        } catch (UnsatisfiedLinkError e) {
            qosUnavailable = true;
        }
    }

    public long getGlobalIndexBuffer() {
        return globalInXBuf;
    }

    public void initialize(long device) {
        this.deviceHandle = device;
        MetalLogger.info("mesher init: dev=%d cfg=%s",
                device, MetalRenderClient.getConfig() != null
                        ? MetalRenderClient.getConfig().enableMetalRendering
                        : false);
        int[] indices = new int[MAX_QUADS * 6];
        for (int i = 0; i < MAX_QUADS; i++) {
            indices[i * 6 + 0] = i * 4 + 0;
            indices[i * 6 + 1] = i * 4 + 1;
            indices[i * 6 + 2] = i * 4 + 2;
            indices[i * 6 + 3] = i * 4 + 0;
            indices[i * 6 + 4] = i * 4 + 2;
            indices[i * 6 + 5] = i * 4 + 3;
        }
        ByteBuffer ib = ByteBuffer.allocateDirect(indices.length * 4)
                .order(ByteOrder.nativeOrder());
        for (int idx : indices)
            ib.putInt(idx);
        ib.flip();
        byte[] ibData = new byte[ib.remaining()];
        ib.get(ibData);
        this.globalInXBuf = NativeBridge.nCreateBuffer(
                deviceHandle, ibData.length, NativeMemory.STORAGE_MODE_SHARED);
        NativeBridge.nUploadBufferData(this.globalInXBuf, ibData, 0,
                ibData.length);
        this.initialized = true;
        MetalLogger.info("mesher weady (maxq=%d ib=%d)",
                MAX_QUADS, ibData.length);
    }

    public boolean buildMeshFromWorld(int chunkX, int chunkY, int chunkZ, boolean highPriority) {
        return buildMeshFromWorld(chunkX, chunkY, chunkZ, highPriority, false);
    }

    public boolean buildMeshFromWorld(int chunkX, int chunkY, int chunkZ,
            boolean highPriority, boolean interactive) {
        if (!initialized)
            return false;
        Minecraft mc = Minecraft.getInstance();
        ClientLevel world = mc != null ? mc.level : null;
        if (world == null)
            return false;

        if (mc.player != null)
            updateBuildRange(mc.player.chunkPosition().x(), mc.player.chunkPosition().z(),
                    mc.options.renderDistance().get());
        if (!isInBuildRange(chunkX, chunkZ))
            return false;
        long key = packChunkKey(chunkX, chunkY, chunkZ);
        final long genAtSubmit;
        final long globalGenAtSubmit;
        final long epochAtSubmit;
        synchronized (dirtyGeneration) {
            synchronized (pendingKeys) {
                if (!pendingKeys.add(key)) {
                    return true;
                }
            }
            globalGenAtSubmit = globalBuildGeneration.get();
            genAtSubmit = dirtyGeneration.get(key);
            synchronized (variantLock) {
                epochAtSubmit = contentEpochByKey.get(key);
            }
        }

        int priority = interactive ? 0 : (highPriority ? 1 : 2);
        DIAG_SUBMIT.incrementAndGet();
        boolean submitted = submitMeshTask(priority, () -> {
            long taskStart = System.nanoTime();
            try {
                if (isTaskCancelled(key, genAtSubmit, globalGenAtSubmit)) {
                    DIAG_CANCEL.incrementAndGet();
                    return;
                }
                maybeFreshenLocals();
                MeshBuildContext context = captureBuildContext(world, chunkX, chunkY, chunkZ);
                int chunkDist = Math.max(
                        Math.abs(chunkX - context.buildPlayerCX),
                        Math.abs(chunkZ - context.buildPlayerCZ));
                int lodTier = lodTierForDistance(chunkDist);
                int prefetchLod = lodTierForDistance(Math.max(0, chunkDist - 1));
                if (prefetchLod < lodTier) {
                    lodTier = prefetchLod;
                }
                lodTier = applyLodTierOverride(key, lodTier);

                SectionSnapshot snapshot = captureSectionSnapshot(world, chunkX, chunkY, chunkZ, lodTier);
                if (!snapshot.valid) {
                    int v = DIAG_INVALID.incrementAndGet();
                    if (v % 2000 == 1) {
                        MetalLogger.debug("builddiag: invalid_snapshot=%d empty=%d built=%d",
                                DIAG_INVALID.get(), DIAG_EMPTY.get(), DIAG_BUILT.get());
                    }
                    return;
                }
                if (snapshot.empty) {
                    DIAG_EMPTY.incrementAndGet();
                    removeEmptyMesh(key, chunkX, chunkY, chunkZ, genAtSubmit, globalGenAtSubmit);
                    return;
                }
                DIAG_BUILT.incrementAndGet();
                doMeshBuild(chunkX, chunkY, chunkZ, snapshot, key, genAtSubmit,
                        globalGenAtSubmit, context, lodTier, epochAtSubmit);
            } catch (Exception e) {
                MetalLogger.error("mesher fail [%d,%d,%d]: %s", chunkX,
                        chunkY, chunkZ, e.getMessage());
            } finally {
                long taskWall = System.nanoTime() - taskStart;
                long acc = BUILD_WALL_ACC.getAndAdd(taskWall);
                int cnt = BUILD_WALL_CNT.incrementAndGet();
                if (cnt % 1000 == 0) {
                    MetalLogger.debug(
                            "builddiag: avg_wall=%.2fms over %d tasks sub=%d cancel=%d new=%d repl=%d inv=%d empty=%d mdirty=%d cchanged=%d",
                            (double) acc / cnt / 1e6, cnt, DIAG_SUBMIT.get(), DIAG_CANCEL.get(), DIAG_NEW.get(),
                            DIAG_REPLACE.get(), DIAG_INVALID.get(), DIAG_EMPTY.get(), DIAG_MARKDIRTY.get(),
                            DIAG_CONTENTCHANGED.get());
                    BUILD_WALL_ACC.set(0);
                    BUILD_WALL_CNT.set(0);
                }
                finishBuild(key, genAtSubmit, globalGenAtSubmit);
            }
        }, chunkX, chunkZ);
        if (!submitted) {
            finishBuild(key, genAtSubmit, globalGenAtSubmit);
        }
        return submitted;
    }

    public boolean buildMeshFromWorldInteractive(int chunkX, int chunkY, int chunkZ) {
        return buildMeshFromWorld(chunkX, chunkY, chunkZ, true, true);
    }

    public void clear() {
        clearAllMeshes();
    }

    public int getTotalVertexCount() {
        return vertexCountAtomic.get();
    }

    public boolean hasMesh(int cx, int cy, int cz) {
        long key = packChunkKey(cx, cy, cz);
        synchronized (dirtyKeys) {
            if (dirtyKeys.contains(key))
                return false;
        }
        synchronized (emptyKeys) {
            if (emptyKeys.contains(key))
                return true;
        }
        synchronized (meshCache) {
            if (meshCache.containsKey(key))
                return true;
        }
        synchronized (pendingKeys) {
            return pendingKeys.contains(key);
        }
    }

    public boolean hasMeshIgnoreDirty(int cx, int cy, int cz) {
        long key = packChunkKey(cx, cy, cz);
        synchronized (emptyKeys) {
            if (emptyKeys.contains(key))
                return true;
        }
        synchronized (meshCache) {
            return meshCache.containsKey(key);
        }
    }

    public boolean isBuildPending(int cx, int cy, int cz) {
        long key = packChunkKey(cx, cy, cz);
        synchronized (pendingKeys) {
            return pendingKeys.contains(key);
        }
    }

    public boolean noSide(int cx, int cy, int cz,
            int missingBit) {
        long key = packChunkKey(cx, cy, cz);
        synchronized (meshCache) {
            ChunkMeshData mesh = meshCache.get(key);
            return mesh != null && (mesh.missingNeighborMask & missingBit) != 0;
        }
    }

    static byte computeMissingNeighborMask(ClientLevel world, int chunkX,
            int chunkZ) {
        if (world == null) {
            return 0;
        }
        var source = world.getChunkSource();
        byte mask = 0;
        if (source.getChunkNow(chunkX - 1, chunkZ) == null) {
            mask |= NEIGHBOR_MISSING_MINUS_X;
        }
        if (source.getChunkNow(chunkX + 1, chunkZ) == null) {
            mask |= NEIGHBOR_MISSING_PLUS_X;
        }
        if (source.getChunkNow(chunkX, chunkZ - 1) == null) {
            mask |= NEIGHBOR_MISSING_MINUS_Z;
        }
        if (source.getChunkNow(chunkX, chunkZ + 1) == null) {
            mask |= NEIGHBOR_MISSING_PLUS_Z;
        }
        return mask;
    }

    public void markDirty(int cx, int cy, int cz) {
        markDirtyWithReason(cx, cy, cz, "dirty");
    }

    public void markDirtyWithReason(int cx, int cy, int cz, String reason) {
        DIAG_MARKDIRTY.incrementAndGet();
        long key = packChunkKey(cx, cy, cz);
        boolean newlyDirty;
        synchronized (dirtyGeneration) {
            synchronized (dirtyKeys) {
                newlyDirty = dirtyKeys.add(key);
            }
            dirtyGeneration.put(key, dirtyGeneration.get(key) + 1L);
            synchronized (emptyKeys) {
                emptyKeys.remove(key);
            }
            synchronized (pendingKeys) {
                pendingKeys.remove(key);
            }
        }
        if (newlyDirty)
            connectivityDirtyGeneration.incrementAndGet();
        noteRebuild(reason);
    }

    public void contentChanged(int cx, int cy, int cz, String source) {
        DIAG_CONTENTCHANGED.incrementAndGet();
        long key = packChunkKey(cx, cy, cz);
        synchronized (dirtyGeneration) {
            synchronized (variantLock) {
                contentEpochByKey.put(key, contentEpochByKey.get(key) + 1L);
                destroyStashForKeyLocked(key);
            }
            markDirtyWithReason(cx, cy, cz, "content_changed:" + source);
        }
    }

    public static long hashDataLayer(net.minecraft.world.level.chunk.DataLayer layer) {
        if (layer == null) {
            return 0L;
        }
        byte[] data = layer.getData();
        if (data == null) {
            return 0L;
        }
        long h = 0xcbf29ce484222325L;
        for (byte b : data) {
            h ^= (b & 0xFF);
            h *= 0x100000001b3L;
        }
        return h == Long.MIN_VALUE ? 0L : h;
    }

    public boolean shouldRebuildForLight(int cx, int cy, int cz, boolean skyLayer,
            long incomingHash, boolean hasData) {
        if (!hasData) {
            incomingHash = 0L;
        }
        long key = packChunkKey(cx, cy, cz);
        Long2LongOpenHashMap map = skyLayer ? builtSkyLightHashByKey : builtBlockLightHashByKey;
        synchronized (variantLock) {
            return map.get(key) != incomingHash;
        }
    }

    void recordBuiltLightHashes(long key, SectionSnapshot snapshot) {
        if (snapshot == null || !snapshot.valid || snapshot.empty) {
            return;
        }
        synchronized (variantLock) {
            builtBlockLightHashByKey.put(key, snapshot.blockLightHash);
            builtSkyLightHashByKey.put(key, snapshot.skyLightHash);
        }
    }

    void forgetLightHashes(long key) {
        synchronized (variantLock) {
            builtBlockLightHashByKey.remove(key);
            builtSkyLightHashByKey.remove(key);
        }
    }

    // try tier swap
    public boolean tryTierSwap(int cx, int cy, int cz, int targetTier) {
        if (targetTier < 0 || targetTier > 2 || tiersActive()) {
            return false;
        }
        long key = packChunkKey(cx, cy, cz);
        synchronized (dirtyGeneration) {
            synchronized (dirtyKeys) {
                if (dirtyKeys.contains(key)) {
                    return false;
                }
            }
            ChunkMeshData promoted = null;
            long currentEpoch;
            synchronized (variantLock) {
                currentEpoch = contentEpochByKey.get(key);
                StashedVariants sv = stashedVariants.get(key);
                if (sv != null && sv.byTier[targetTier] != null
                        && sv.epoch[targetTier] == currentEpoch) {
                    promoted = sv.byTier[targetTier];
                    sv.byTier[targetTier] = null;
                    sv.epoch[targetTier] = 0;
                    sv.stamp[targetTier] = 0;
                    sv.liveSlots--;
                    stashedVariantCount--;
                }
            }
            if (promoted == null) {
                return false;
            }

            synchronized (meshCache) {
                ChunkMeshData old = meshCache.get(key);
                if (old == null) {
                    NativeBridge.nDestroyBuffer(promoted.bufferHandle);
                    return true;
                }
                if (old.lodTier == promoted.lodTier) {
                    synchronized (variantLock) {
                        StashedVariants sv = stashedVariants.get(key);
                        if (sv == null) {
                            sv = new StashedVariants();
                            stashedVariants.put(key, sv);
                        }
                        sv.byTier[targetTier] = promoted;
                        sv.epoch[targetTier] = currentEpoch;
                        sv.stamp[targetTier] = ++variantTick;
                        sv.liveSlots++;
                        stashedVariantCount++;
                    }
                    return true;
                }

                meshCache.put(key, promoted);
                vertexCountAtomic.addAndGet((promoted.quadCount - old.quadCount) * 4);

                boolean demoted = false;
                synchronized (variantLock) {
                    long oldEpoch = meshEpochByKey.get(key);
                    meshEpochByKey.put(key, currentEpoch);
                    if (old.lodTier != targetTier && oldEpoch == currentEpoch) {
                        StashedVariants sv = stashedVariants.get(key);
                        if (sv == null) {
                            sv = new StashedVariants();
                            stashedVariants.put(key, sv);
                        }
                        if (sv.byTier[old.lodTier] == null) {
                            sv.byTier[old.lodTier] = old;
                            sv.epoch[old.lodTier] = currentEpoch;
                            sv.stamp[old.lodTier] = ++variantTick;
                            sv.liveSlots++;
                            stashedVariantCount++;
                            demoted = true;
                        }
                    }
                }
                if (!demoted && old.bufferHandle != promoted.bufferHandle) {
                    NativeBridge.nDestroyBuffer(old.bufferHandle);
                }
            }
            queueDrawRegistration(promoted);
            synchronized (dirtyKeys) {
                dirtyKeys.remove(key);
            }
            meshUpdateGeneration.incrementAndGet();
            return true;
        }
    }

    void destroyStashForKeyLocked(long key) {
        StashedVariants sv = stashedVariants.remove(key);
        if (sv == null) {
            return;
        }
        for (int t = 0; t < sv.byTier.length; t++) {
            if (sv.byTier[t] != null) {
                NativeBridge.nDestroyBuffer(sv.byTier[t].bufferHandle);
                sv.byTier[t] = null;
                sv.liveSlots--;
                stashedVariantCount--;
            }
        }
    }

    void stashVariant(long key, ChunkMeshData mesh, long epoch) {
        if (mesh == null || mesh.lodTier < 0 || mesh.lodTier > 2) {
            return;
        }
        synchronized (variantLock) {
            StashedVariants sv = stashedVariants.get(key);
            if (sv == null) {
                sv = new StashedVariants();
                stashedVariants.put(key, sv);
            }
            if (sv.byTier[mesh.lodTier] != null) {
                NativeBridge.nDestroyBuffer(sv.byTier[mesh.lodTier].bufferHandle);
                sv.liveSlots--;
                stashedVariantCount--;
            }
            sv.byTier[mesh.lodTier] = mesh;
            sv.epoch[mesh.lodTier] = epoch;
            sv.stamp[mesh.lodTier] = ++variantTick;
            sv.liveSlots++;
            stashedVariantCount++;
        }
        maybeDumpOld();
    }

    void maybeDumpOld() {
        if (stashedVariantCount <= MAX_STASHED_VARIANTS) {
            return;
        }
        synchronized (variantLock) {
            while (stashedVariantCount > MAX_STASHED_VARIANTS) {
                long oldestStamp = Long.MAX_VALUE;
                long oldestKey = Long.MIN_VALUE;
                int oldestTier = -1;
                var iter = stashedVariants.long2ObjectEntrySet().fastIterator();
                while (iter.hasNext()) {
                    var entry = iter.next();
                    StashedVariants sv = entry.getValue();
                    for (int t = 0; t < sv.byTier.length; t++) {
                        if (sv.byTier[t] != null && sv.stamp[t] < oldestStamp) {
                            oldestStamp = sv.stamp[t];
                            oldestKey = entry.getLongKey();
                            oldestTier = t;
                        }
                    }
                }
                if (oldestTier < 0) {
                    return;
                }
                StashedVariants sv = stashedVariants.get(oldestKey);
                NativeBridge.nDestroyBuffer(sv.byTier[oldestTier].bufferHandle);
                sv.byTier[oldestTier] = null;
                sv.epoch[oldestTier] = 0;
                sv.stamp[oldestTier] = 0;
                sv.liveSlots--;
                stashedVariantCount--;
                if (sv.liveSlots <= 0) {
                    stashedVariants.remove(oldestKey);
                }
            }
        }
    }

    void destroyAllStashedVariants() {
        synchronized (variantLock) {
            var iter = stashedVariants.long2ObjectEntrySet().fastIterator();
            while (iter.hasNext()) {
                var entry = iter.next();
                StashedVariants sv = entry.getValue();
                for (int t = 0; t < sv.byTier.length; t++) {
                    if (sv.byTier[t] != null) {
                        NativeBridge.nDestroyBuffer(sv.byTier[t].bufferHandle);
                        sv.byTier[t] = null;
                        sv.liveSlots--;
                        stashedVariantCount--;
                    }
                }
            }
            stashedVariants.clear();
            stashedVariantCount = 0;
        }
    }

    public void markAllDirty() {
        synchronized (dirtyGeneration) {
            wipeLocals();
            destroyAllStashedVariants();
            long[] keys;
            long[] emptyArr;
            synchronized (meshCache) {
                keys = meshCache.keySet().toLongArray();
            }
            synchronized (variantLock) {
                for (long key : keys) {
                    contentEpochByKey.put(key, contentEpochByKey.get(key) + 1L);
                }
            }
            synchronized (emptyKeys) {
                emptyArr = emptyKeys.toLongArray();
                emptyKeys.clear();
            }
            synchronized (dirtyKeys) {
                for (long k : keys)
                    dirtyKeys.add(k);
                for (long k : emptyArr)
                    dirtyKeys.add(k);
            }
            globalBuildGeneration.incrementAndGet();
            synchronized (pendingKeys) {
                pendingKeys.clear();
            }
            connectivityDirtyGeneration.incrementAndGet();
            noteRebuildBulk("mark_all_dirty", keys.length + emptyArr.length);
        }
    }

    public void removeMesh(int cx, int cy, int cz) {
        long key = packChunkKey(cx, cy, cz);
        synchronized (dirtyGeneration) {
            synchronized (dirtyKeys) {
                if (!dirtyKeys.contains(key) && !hasMeshIgnoreDirty(cx, cy, cz) && !isBuildPending(cx, cy, cz)) {
                    return;
                }
            }
            dirtyGeneration.put(key, dirtyGeneration.get(key) + 1L);
            removePublishedMesh(key, cx, cy, cz);
            synchronized (emptyKeys) {
                emptyKeys.remove(key);
            }
            synchronized (pendingKeys) {
                pendingKeys.remove(key);
            }
            synchronized (dirtyKeys) {
                if (dirtyKeys.remove(key))
                    connectivityDirtyGeneration.incrementAndGet();
            }
        }
    }

    void removePublishedMesh(long key, int cx, int cy, int cz) {
        synchronized (variantLock) {
            forgetLightHashes(key);
            destroyStashForKeyLocked(key);
            meshEpochByKey.remove(key);
        }
        ChunkMeshData old;
        synchronized (meshCache) {
            old = meshCache.remove(key);
        }
        if (old != null) {
            synchronized (batchRegData) {
                flushMeshRegistrations();
                NativeBridge.nUnregisterChunkMesh(cx, cy, cz);
            }
            if (old.bufferHandle != 0) {
                NativeBridge.nDestroyBuffer(old.bufferHandle);
            }
            meshCountAtomic.decrementAndGet();
            vertexCountAtomic.addAndGet(-old.quadCount * 4);
            totalQuadCountAcc.addAndGet(-(long) old.quadCount);
            residentQuadBytesAcc.addAndGet(-(long) old.quadCount * 4L * 16L);
        }
        meshUpdateGeneration.incrementAndGet();
    }

    public void clearAllMeshes() {
        int count;
        synchronized (dirtyGeneration) {
            globalBuildGeneration.incrementAndGet();
            wipeLocals();
            destroyAllStashedVariants();
            synchronized (variantLock) {
                meshEpochByKey.clear();
                contentEpochByKey.clear();
                builtBlockLightHashByKey.clear();
                builtSkyLightHashByKey.clear();
            }
            synchronized (batchRegData) {
                batchRegCount = 0;
                if (NativeBridge.isLibLoaded()) {
                    NativeBridge.nClearAllChunkRegistrations();
                }
            }
            synchronized (meshCache) {
                count = meshCache.size();
                for (ChunkMeshData mesh : meshCache.values()) {
                    if (mesh.bufferHandle != 0) {
                        NativeBridge.nDestroyBuffer(mesh.bufferHandle);
                    }
                }
                meshCache.clear();
                meshCountAtomic.set(0);
                vertexCountAtomic.set(0);
                totalQuadCountAcc.set(0);
                residentQuadBytesAcc.set(0);
            }
            synchronized (pendingKeys) {
                pendingKeys.clear();
            }
            synchronized (dirtyKeys) {
                dirtyKeys.clear();
            }
            synchronized (emptyKeys) {
                emptyKeys.clear();
            }
            lodTierOverrides.clear();
            meshUpdateGeneration.incrementAndGet();
            connectivityDirtyGeneration.incrementAndGet();
        }
        MetalLogger.info("mesher data cleared (%d)", count);
    }

    public int getMeshCount() {
        return meshCountAtomic.get();
    }

    public int getPendingCount() {
        synchronized (pendingKeys) {
            return pendingKeys.size();
        }
    }

    public int getBuilderActiveCount() {
        return (immediatePool != null ? immediatePool.getActiveCount() : 0) +
                (backgroundPool != null ? backgroundPool.getActiveCount() : 0);
    }

    public int getBuilderQueueDepth() {
        return (immediatePool != null ? immediatePool.getQueue().size() : 0) +
                (backgroundPool != null ? backgroundPool.getQueue().size() : 0);
    }

    public int getInstantActiveCount() {
        return getBuilderActiveCount();
    }

    public int getInstantQueueDepth() {
        return getBuilderQueueDepth();
    }

    public int getInteractiveActiveCount() {
        return immediatePool != null ? immediatePool.getActiveCount() : 0;
    }

    public int getInteractiveQueueDepth() {
        return immediatePool != null ? immediatePool.getQueue().size() : 0;
    }

    public int getBuilderThreadCount() {
        return (immediatePool != null ? immediatePool.getCorePoolSize() : 0) +
                (backgroundPool != null ? backgroundPool.getCorePoolSize() : 0);
    }

    public void noteSectionAvailable(int cx, int cy, int cz) {
        long key = packChunkKey(cx, cy, cz);
        long now = System.nanoTime();
        synchronized (pendingVisibleSectionNanos) {
            if (!pendingVisibleSectionNanos.containsKey(key)) {
                pendingVisibleSectionNanos.put(key, now);
            }
        }
    }

    public long getSectionAvailableNanos(int cx, int cy, int cz) {
        long key = packChunkKey(cx, cy, cz);
        synchronized (pendingVisibleSectionNanos) {
            return pendingVisibleSectionNanos.getOrDefault(key, 0L);
        }
    }

    public void noteBlockUpdate(int cx, int cy, int cz) {
        long key = packChunkKey(cx, cy, cz);
        synchronized (pendingBlockUpdateNanos) {
            pendingBlockUpdateNanos.put(key, System.nanoTime());
        }
    }

    public boolean hasPendingBlockUpdate(int cx, int cy, int cz) {
        long key = packChunkKey(cx, cy, cz);
        synchronized (pendingBlockUpdateNanos) {
            return pendingBlockUpdateNanos.containsKey(key);
        }
    }

    public double avgSecMs() {
        int samples = visibleSectionLatencySamples.get();
        return samples > 0 ? (visibleSectionLatencyAccNs.get() / 1e6) / samples : 0.0;
    }

    public int getVisibleSectionLatencySamples() {
        return visibleSectionLatencySamples.get();
    }

    public double avgBUpdMs() {
        int samples = blockUpdateLatencySamples.get();
        return samples > 0 ? (blockUpdateLatencyAccNs.get() / 1e6) / samples : 0.0;
    }

    public int getBlockUpdateLatencySamples() {
        return blockUpdateLatencySamples.get();
    }

    public int visSecs() {
        synchronized (pendingVisibleSectionNanos) {
            return pendingVisibleSectionNanos.size();
        }
    }

    public int getTrackedBlockUpdateCount() {
        synchronized (pendingBlockUpdateNanos) {
            return pendingBlockUpdateNanos.size();
        }
    }

    public void pruneStaleLatencyMaps(long nowNanos, long maxAgeNanos) {
        synchronized (pendingVisibleSectionNanos) {
            var it = pendingVisibleSectionNanos.long2LongEntrySet().fastIterator();
            while (it.hasNext()) {
                var e = it.next();
                if (nowNanos - e.getLongValue() > maxAgeNanos) {
                    it.remove();
                }
            }
        }
        synchronized (pendingBlockUpdateNanos) {
            var it = pendingBlockUpdateNanos.long2LongEntrySet().fastIterator();
            while (it.hasNext()) {
                var e = it.next();
                if (nowNanos - e.getLongValue() > maxAgeNanos) {
                    it.remove();
                }
            }
        }
    }

    public void flushMeshRegistrations() {
        int toFlush;
        synchronized (batchRegData) {
            toFlush = batchRegCount;
            if (toFlush <= 0)
                return;
            NativeBridge.nRegisterChunkMeshBatch(toFlush, batchRegData);
            batchRegCount = 0;
        }
    }

    public long getConnectivityGeneration() {
        return ((long) meshUpdateGeneration.get() << 32) | Integer.toUnsignedLong(connectivityDirtyGeneration.get());
    }

    public int getMeshUpdateGeneration() {
        return meshUpdateGeneration.get();
    }

    public Iterable<ChunkMeshData> getAllMeshes() {
        refreshCachedMeshSnapshot();
        return cachedMeshSnapshot;
    }

    public int getMeshSnapshotSize() {
        refreshCachedMeshSnapshot();
        return cachedMeshSnapshot.size();
    }

    public ChunkMeshData getMeshSnapshotAt(int index) {
        return index >= 0 && index < cachedMeshSnapshot.size()
                ? cachedMeshSnapshot.get(index)
                : null;
    }

    static final long SNAPSHOT_MIN_INTERVAL_NS = 100_000_000L;
    long cachedSnapshotNs;

    void refreshCachedMeshSnapshot() {
        int currentGen = meshUpdateGeneration.get();
        if (cachedSnapshotGen != currentGen) {
            long now = System.nanoTime();
            if (!cachedMeshSnapshot.isEmpty() && now - cachedSnapshotNs < SNAPSHOT_MIN_INTERVAL_NS) {
                return;
            }
            synchronized (meshCache) {
                cachedMeshSnapshot.clear();
                cachedMeshSnapshot.addAll(meshCache.values());
            }
            cachedSnapshotGen = currentGen;
            cachedSnapshotNs = now;
        }
    }

    static long packChunkKey(int x, int y, int z) {
        return ((long) (x & 0x3FFFFF) << 42) | ((long) (y & 0xFFFFF) << 22) |
                (z & 0x3FFFFF);
    }

    static int roundToSizeClass(int size) {
        return (size + 255) & ~255;
    }

    static final class PrioritizedMeshTask implements Runnable, Comparable<PrioritizedMeshTask> {
        final int priority;
        final long sequence;
        final Runnable task;
        static final java.util.concurrent.atomic.AtomicLong TASK_SEQUENCE = new java.util.concurrent.atomic.AtomicLong();

        PrioritizedMeshTask(int priority, Runnable task) {
            this.priority = priority;
            this.sequence = TASK_SEQUENCE.getAndIncrement();
            this.task = task;
        }

        @Override
        public void run() {
            task.run();
        }

        @Override
        public int compareTo(PrioritizedMeshTask other) {
            int byPriority = Integer.compare(priority, other.priority);
            return byPriority != 0 ? byPriority : Long.compare(sequence, other.sequence);
        }
    }

    static final int IMMEDIATE_QUEUE_CHUNK_RANGE = 8;

    boolean submitMeshTask(int priority, Runnable task, int chunkX, int chunkZ) {
        boolean isImmediate;
        if (priority == 0) {
            isImmediate = true;
        } else {
            Minecraft mc = Minecraft.getInstance();
            if (priority == 1 && mc != null && mc.player != null) {
                int pcx = mc.player.chunkPosition().x();
                int pcz = mc.player.chunkPosition().z();
                int dx = Math.abs(chunkX - pcx);
                int dz = Math.abs(chunkZ - pcz);
                int chunkDist = Math.max(dx, dz);
                isImmediate = chunkDist <= IMMEDIATE_QUEUE_CHUNK_RANGE;
            } else {
                isImmediate = false;
            }
        }
        BuildBudgetEstimator estimator = PerformanceController.getBudgetEstimator();
        int immediateCap = estimator != null ? estimator.recommendedInFlightFor(0) : 64;
        if (isImmediate && getImmediateInFlight() >= immediateCap) {
            isImmediate = false;
        }
        int backgroundCap = estimator != null ? estimator.recommendedInFlightFor(1) : 256;
        if (!isImmediate && getBackgroundInFlight() >= backgroundCap) {
            return false;
        }
        PrioritizedMeshTask ptask = new PrioritizedMeshTask(priority, task);
        if (isImmediate) {
            immediatePool.execute(ptask);
        } else {
            backgroundPool.execute(ptask);
        }
        return true;
    }

    int getImmediateInFlight() {
        return immediatePool.getActiveCount() + immediatePool.getQueue().size();
    }

    int getBackgroundInFlight() {
        return backgroundPool.getActiveCount() + backgroundPool.getQueue().size();
    }

    void finishBuild(long key, long generation, long globalGeneration) {
        synchronized (dirtyGeneration) {
            if (!isTaskCancelled(key, generation, globalGeneration)) {
                synchronized (pendingKeys) {
                    pendingKeys.remove(key);
                }
            }
        }
    }

    boolean isTaskCancelled(long key, long generation, long globalGeneration) {
        if (globalBuildGeneration.get() != globalGeneration) {
            return true;
        }
        synchronized (dirtyGeneration) {
            return dirtyGeneration.get(key) != generation;
        }
    }

    void recordVisibleLatency(long key) {
        long now = System.nanoTime();
        long visibleSectionStart = 0L;
        synchronized (pendingVisibleSectionNanos) {
            if (pendingVisibleSectionNanos.containsKey(key)) {
                visibleSectionStart = pendingVisibleSectionNanos.remove(key);
            }
        }
        if (visibleSectionStart != 0L) {
            visibleSectionLatencyAccNs.addAndGet(now - visibleSectionStart);
            visibleSectionLatencySamples.incrementAndGet();
        }

        long blockUpdateStart = 0L;
        synchronized (pendingBlockUpdateNanos) {
            if (pendingBlockUpdateNanos.containsKey(key)) {
                blockUpdateStart = pendingBlockUpdateNanos.remove(key);
            }
        }
        if (blockUpdateStart != 0L) {
            blockUpdateLatencyAccNs.addAndGet(now - blockUpdateStart);
            blockUpdateLatencySamples.incrementAndGet();
        }
    }

    void removeEmptyMesh(long key, int chunkX, int chunkY, int chunkZ,
            long generation, long globalGeneration) {
        synchronized (dirtyGeneration) {
            if (isTaskCancelled(key, generation, globalGeneration)) {
                return;
            }
            removePublishedMesh(key, chunkX, chunkY, chunkZ);
            synchronized (emptyKeys) {
                emptyKeys.add(key);
            }
            synchronized (dirtyKeys) {
                if (dirtyKeys.remove(key))
                    connectivityDirtyGeneration.incrementAndGet();
            }
            recordVisibleLatency(key);
        }
    }

    static final class SectionSnapshot {
        final boolean valid;
        final boolean empty;
        final int[] paddedBlockStates;
        final byte[] paddedLight;
        final byte[] paddedOcclusion;
        final byte[] paddedShade;
        final byte[] paddedEmission;
        final int[] biomeTints;
        final long blockLightHash;
        final long skyLightHash;

        SectionSnapshot(boolean valid, boolean empty,
                int[] paddedBlockStates, byte[] paddedLight, byte[] paddedOcclusion,
                byte[] paddedShade, byte[] paddedEmission, int[] biomeTints) {
            this(valid, empty, paddedBlockStates, paddedLight, paddedOcclusion,
                    paddedShade, paddedEmission, biomeTints, 0L, 0L);
        }

        SectionSnapshot(boolean valid, boolean empty,
                int[] paddedBlockStates, byte[] paddedLight, byte[] paddedOcclusion,
                byte[] paddedShade, byte[] paddedEmission, int[] biomeTints,
                long blockLightHash, long skyLightHash) {
            this.valid = valid;
            this.empty = empty;
            this.paddedBlockStates = paddedBlockStates;
            this.paddedLight = paddedLight;
            this.paddedOcclusion = paddedOcclusion;
            this.paddedShade = paddedShade;
            this.paddedEmission = paddedEmission;
            this.biomeTints = biomeTints;
            this.blockLightHash = blockLightHash;
            this.skyLightHash = skyLightHash;
        }
    }

    static final class SnapshotData {
        final int[] paddedBlockStates = new int[PADDED_VOLUME];
        final byte[] paddedLight = new byte[PADDED_VOLUME];
        final byte[] paddedOcclusion = new byte[PADDED_VOLUME];
        final byte[] paddedShade = new byte[PADDED_VOLUME];
        final byte[] paddedEmission = new byte[PADDED_VOLUME];
        final int[] biomeTints = new int[SECTION_SIZE * SECTION_SIZE * SECTION_SIZE * BIOME_TINT_SLOTS];
    }

    static final ThreadLocal<SnapshotData> SNAPSHOT_POOL = ThreadLocal.withInitial(SnapshotData::new);

    static final class MeshBuildContext {
        final BlockStateModelSet blockModels;
        final int buildPlayerCX, buildPlayerCY, buildPlayerCZ;
        final TextureAtlasSprite waterStillSprite;
        final TextureAtlasSprite waterFlowingSprite;
        final TextureAtlasSprite lavaStillSprite;
        final TextureAtlasSprite lavaFlowingSprite;
        final TextureAtlasSprite grassSideOverlaySprite;
        final ClientLevel world;
        final float[] faceShade;

        MeshBuildContext(BlockStateModelSet blockModels, int buildPlayerCX, int buildPlayerCY, int buildPlayerCZ,
                TextureAtlasSprite waterStillSprite, TextureAtlasSprite waterFlowingSprite,
                TextureAtlasSprite lavaStillSprite, TextureAtlasSprite lavaFlowingSprite,
                TextureAtlasSprite grassSideOverlaySprite, ClientLevel world,
                float[] faceShade) {
            this.blockModels = blockModels;
            this.buildPlayerCX = buildPlayerCX;
            this.buildPlayerCY = buildPlayerCY;
            this.buildPlayerCZ = buildPlayerCZ;
            this.waterStillSprite = waterStillSprite;
            this.waterFlowingSprite = waterFlowingSprite;
            this.lavaStillSprite = lavaStillSprite;
            this.lavaFlowingSprite = lavaFlowingSprite;
            this.grassSideOverlaySprite = grassSideOverlaySprite;
            this.world = world;
            this.faceShade = faceShade;
        }
    }

    static volatile TextureAtlasSprite cachedWaterStill;
    static volatile TextureAtlasSprite cachedWaterFlow;
    static volatile TextureAtlasSprite cachedLavaStill;
    static volatile TextureAtlasSprite cachedLavaFlow;
    static volatile TextureAtlasSprite cachedGrassOverlay;
    static volatile long cachedSpriteStamp;

    static final ThreadLocal<IdentityHashMap<BlockState, Byte>> OCCLUSION_CACHE = ThreadLocal
            .withInitial(IdentityHashMap::new);
    static final ThreadLocal<IdentityHashMap<BlockState, Byte>> SHADE_CACHE = ThreadLocal
            .withInitial(IdentityHashMap::new);
    static final ThreadLocal<IdentityHashMap<BlockState, Byte>> EMISSION_CACHE = ThreadLocal
            .withInitial(IdentityHashMap::new);
    static final int PROP_CACHE_CAP = 8192;

    // capture build context
    MeshBuildContext captureBuildContext(ClientLevel world, int chunkX, int chunkY, int chunkZ) {
        Minecraft mc = Minecraft.getInstance();
        BlockStateModelSet blockModels = null;
        int buildPCX = 0, buildPCY = 0, buildPCZ = 0;
        TextureAtlasSprite waterStill = cachedWaterStill;
        TextureAtlasSprite waterFlow = cachedWaterFlow;
        TextureAtlasSprite lavaStill = cachedLavaStill;
        TextureAtlasSprite lavaFlow = cachedLavaFlow;
        TextureAtlasSprite grassSideOverlay = cachedGrassOverlay;
        long nowMs = System.currentTimeMillis();
        if (mc != null) {
            if (mc.getModelManager() != null) {
                blockModels = mc.getModelManager().getBlockStateModelSet();
            }
            if (mc.player != null) {
                buildPCX = mc.player.chunkPosition().x();
                buildPCZ = mc.player.chunkPosition().z();
                buildPCY = (int) Math.floor(mc.player.getY()) >> 4;
            }
            if (waterStill == null || nowMs - cachedSpriteStamp > 30000L) {
                waterStill = getFluidSprite(mc, net.minecraft.world.level.material.Fluids.WATER, false);
                waterFlow = getFluidSprite(mc, net.minecraft.world.level.material.Fluids.WATER, true);
                lavaStill = getFluidSprite(mc, net.minecraft.world.level.material.Fluids.LAVA, false);
                lavaFlow = getFluidSprite(mc, net.minecraft.world.level.material.Fluids.LAVA, true);
                grassSideOverlay = getAtlasSprite(mc,
                        Identifier.fromNamespaceAndPath("minecraft", "block/grass_block_side_overlay"));
                cachedWaterStill = waterStill;
                cachedWaterFlow = waterFlow;
                cachedLavaStill = lavaStill;
                cachedLavaFlow = lavaFlow;
                cachedGrassOverlay = grassSideOverlay;
                cachedSpriteStamp = nowMs;
            }
        }
        float[] faceShade = new float[6];
        for (Direction direction : ALL_DIRECTIONS) {
            int index = direction.get3DDataValue();
            if (index < faceShade.length) {
                faceShade[index] = world.cardinalLighting().byFace(direction);
            }
        }
        return new MeshBuildContext(blockModels, buildPCX, buildPCY, buildPCZ,
                waterStill, waterFlow, lavaStill, lavaFlow, grassSideOverlay, world,
                faceShade);
    }

    static int getGrassTint(ClientLevel world, BlockPos pos) {
        if (world == null) {
            return net.minecraft.world.level.GrassColor.getDefaultColor();
        }
        try {
            return net.minecraft.client.renderer.BiomeColors.getAverageGrassColor(world, pos);
        } catch (RuntimeException ignored) {
            return net.minecraft.world.level.GrassColor.getDefaultColor();
        }
    }

    static TextureAtlasSprite getAtlasSprite(Minecraft mc, Identifier id) {
        if (mc == null || mc.getTextureManager() == null) {
            return null;
        }
        TextureHandle atlasTexture = GlTextureAccess.handle(TextureAtlas.LOCATION_BLOCKS);
        return GlTextureAccess.atlasOf(atlasTexture) instanceof TextureAtlas atlas ? atlas.getSprite(id) : null;
    }

    static TextureAtlasSprite getFluidSprite(Minecraft mc, net.minecraft.world.level.material.Fluid fluid,
            boolean flowing) {
        if (mc == null || mc.getTextureManager() == null) {
            return null;
        }
        TextureHandle atlasTexture = GlTextureAccess.handle(TextureAtlas.LOCATION_BLOCKS);
        if (!(GlTextureAccess.atlasOf(atlasTexture) instanceof TextureAtlas atlas)) {
            return null;
        }
        boolean lava = fluid == net.minecraft.world.level.material.Fluids.LAVA;
        Identifier id;
        if (lava) {
            id = flowing
                    ? Identifier.fromNamespaceAndPath("minecraft", "block/lava_flow")
                    : Identifier.fromNamespaceAndPath("minecraft", "block/lava_still");
        } else {
            id = flowing
                    ? Identifier.fromNamespaceAndPath("minecraft", "block/water_flow")
                    : Identifier.fromNamespaceAndPath("minecraft", "block/water_still");
        }
        return atlas.getSprite(id);
    }

    static BlockState getBorderBlockState(LevelChunk[] neighborChunks, LevelChunk centerChunk,
            int chunkX, int chunkZ, int chunkY, int wx, int wy, int wz,
            ClientLevel world, BlockPos.MutableBlockPos mutablePos) {
        int ncx = wx >> 4;
        int ncz = wz >> 4;
        int dx = ncx - chunkX;
        int dz = ncz - chunkZ;
        if (dx >= -1 && dx <= 1 && dz >= -1 && dz <= 1) {
            LevelChunk nc = neighborChunks[(dz + 1) * 3 + (dx + 1)];
            if (nc != null) {
                try {
                    int sectionIdx = nc.getSectionIndexFromSectionY(wy >> 4);
                    LevelChunkSection[] sections = nc.getSections();
                    if (sectionIdx >= 0 && sectionIdx < sections.length) {
                        LevelChunkSection sec = sections[sectionIdx];
                        if (sec != null && !sec.hasOnlyAir()) {
                            return sec.getStates().get(wx & 15, wy & 15, wz & 15);
                        }
                        if (sec != null) {
                            return Blocks.AIR.defaultBlockState();
                        }
                    }
                } catch (Exception ignored) {
                }
            } else {
                return Blocks.AIR.defaultBlockState();
            }
        }
        mutablePos.set(wx, wy, wz);
        try {
            return world.getBlockState(mutablePos);
        } catch (Exception e) {
            return Blocks.AIR.defaultBlockState();
        }
    }

    SectionSnapshot captureSectionSnapshot(ClientLevel world, int chunkX, int chunkY, int chunkZ,
            int lodTier) {
        if (world == null) {
            return new SectionSnapshot(false, false, null, null, null, null, null, null);
        }
        LevelChunk chunk = world.getChunkSource().getChunkNow(chunkX, chunkZ);
        if (chunk == null) {
            return new SectionSnapshot(false, false, null, null, null, null, null, null);
        }
        int sectionIdx = chunk.getSectionIndexFromSectionY(chunkY);
        LevelChunkSection[] chunkSections = chunk.getSections();
        if (sectionIdx < 0 || sectionIdx >= chunkSections.length) {
            return new SectionSnapshot(false, false, null, null, null, null, null, null);
        }
        LevelChunkSection section = chunkSections[sectionIdx];
        if (section == null || section.hasOnlyAir()) {
            return new SectionSnapshot(true, true, null, null, null, null, null, null);
        }

        SnapshotData data = SNAPSHOT_POOL.get();
        int[] paddedBlockStates = data.paddedBlockStates;
        byte[] paddedLight = data.paddedLight;
        byte[] paddedOcclusion = data.paddedOcclusion;
        byte[] paddedShade = data.paddedShade;
        byte[] paddedEmission = data.paddedEmission;
        int[] biomeTints = data.biomeTints;
        Arrays.fill(paddedBlockStates, 0);
        boolean hasAnyBlock = false;
        boolean far = lodTier >= 1;
        if (far) {
            Arrays.fill(paddedOcclusion, (byte) 0);
            Arrays.fill(paddedShade, (byte) 255);
            Arrays.fill(paddedEmission, (byte) 0);
        }
        int effR = 1;
        int effMin = PADDED_RADIUS - effR;
        int effMax = PADDED_RADIUS + SECTION_SIZE + effR;
        Object2IntOpenHashMap<BlockState> bsIdCacheLocal = BS_ID_CACHE.get();
        IdentityHashMap<BlockState, Byte> occCacheLocal = OCCLUSION_CACHE.get();
        IdentityHashMap<BlockState, Byte> shadeCacheLocal = SHADE_CACHE.get();
        IdentityHashMap<BlockState, Byte> emissionCacheLocal = EMISSION_CACHE.get();
        IdentityHashMap<BlockState, Byte> maskCacheLocal = TINT_SLOT_MASK_CACHE.get();
        BlockPos.MutableBlockPos mutablePos = new BlockPos.MutableBlockPos();
        net.minecraft.client.color.block.BlockColors blockColors = Minecraft.getInstance().getBlockColors();
        int baseX = chunkX * 16;
        int baseY = chunkY * 16;
        int baseZ = chunkZ * 16;
        mutablePos.set(baseX + 8, baseY + 8, baseZ + 8);
        BlockPos centerPos = mutablePos.immutable();
        net.minecraft.world.level.chunk.PalettedContainer<BlockState> localStates = section.getStates();
        SnapshotPalette palette = new SnapshotPalette(bsIdCacheLocal, occCacheLocal, shadeCacheLocal,
                emissionCacheLocal, maskCacheLocal, world, centerPos, blockColors);
        BlockState[] uniformHolder = new BlockState[1];
        int[] distinctHolder = new int[1];
        try {
            localStates.getAll(s -> {
                if (distinctHolder[0] == 0) {
                    uniformHolder[0] = s;
                }
                distinctHolder[0]++;
            });
        } catch (Exception ignored) {
            distinctHolder[0] = 0;
            uniformHolder[0] = null;
        }
        boolean uniformInner = distinctHolder[0] == 1 && uniformHolder[0] != null
                && !uniformHolder[0].isAir();
        if (uniformInner) {
            BlockState us = uniformHolder[0];
            int pu = palette.indexFor(us);
            int uid = palette.ids.get(pu);
            byte uo = palette.occ.get(pu);
            byte uh = palette.shade.get(pu);
            byte ue = palette.emission.get(pu);
            if (uid != 0) {
                hasAnyBlock = true;
            }
            for (int y = 0; y < SECTION_SIZE; y++) {
                for (int z = 0; z < SECTION_SIZE; z++) {
                    for (int x = 0; x < SECTION_SIZE; x++) {
                        int pIdx = ((y + PADDED_RADIUS) * PADDED_SIZE + (z + PADDED_RADIUS)) * PADDED_SIZE
                                + (x + PADDED_RADIUS);
                        paddedBlockStates[pIdx] = uid;
                        if (!far) {
                            paddedOcclusion[pIdx] = uo;
                            paddedShade[pIdx] = uh;
                            paddedEmission[pIdx] = ue;
                        }
                    }
                }
            }
        } else {
            BlockState lastState = null;
            int lastPi = -1;
            for (int y = 0; y < SECTION_SIZE; y++) {
                for (int z = 0; z < SECTION_SIZE; z++) {
                    for (int x = 0; x < SECTION_SIZE; x++) {
                        BlockState s = null;
                        try {
                            s = localStates.get(x, y, z);
                        } catch (Exception e) {
                            try {
                                mutablePos.set(baseX + x, baseY + y, baseZ + z);
                                s = world.getBlockState(mutablePos);
                            } catch (Exception ignored2) {
                                s = Blocks.AIR.defaultBlockState();
                            }
                        }
                        int pi;
                        if (s == lastState && lastPi >= 0) {
                            pi = lastPi;
                        } else {
                            pi = palette.indexFor(s);
                            lastState = s;
                            lastPi = pi;
                        }
                        int sid = 0;
                        try {
                            sid = palette.ids.get(pi);
                        } catch (Exception ignored) {
                        }
                        int pIdx = ((y + PADDED_RADIUS) * PADDED_SIZE + (z + PADDED_RADIUS)) * PADDED_SIZE
                                + (x + PADDED_RADIUS);
                        paddedBlockStates[pIdx] = sid;
                        if (sid != 0) {
                            hasAnyBlock = true;
                        }
                        if (!far) {
                            try {
                                paddedOcclusion[pIdx] = palette.occ.get(pi);
                                paddedShade[pIdx] = palette.shade.get(pi);
                                paddedEmission[pIdx] = palette.emission.get(pi);
                            } catch (Exception ignored) {
                            }
                        }
                    }
                }
            }
        }
        LevelChunk[] neighborChunks = new LevelChunk[9];
        var chunkSource = world.getChunkSource();
        for (int dz = -1; dz <= 1; dz++) {
            for (int dx = -1; dx <= 1; dx++) {
                if (dx == 0 && dz == 0) {
                    neighborChunks[(dz + 1) * 3 + (dx + 1)] = chunk;
                } else {
                    neighborChunks[(dz + 1) * 3 + (dx + 1)] = chunkSource.getChunkNow(chunkX + dx, chunkZ + dz);
                }
            }
        }

        net.minecraft.world.level.lighting.LayerLightEventListener blockLightListener = null;
        net.minecraft.world.level.lighting.LayerLightEventListener skyLightListener = null;
        net.minecraft.world.level.chunk.DataLayer[] blockLightLayers = null;
        net.minecraft.world.level.chunk.DataLayer[] skyLightLayers = null;
        boolean[] lightLayerResolved = null;

        blockLightListener = world.getChunkSource().getLightEngine()
                .getLayerListener(LightLayer.BLOCK);
        skyLightListener = world.getChunkSource().getLightEngine()
                .getLayerListener(LightLayer.SKY);
        blockLightLayers = new net.minecraft.world.level.chunk.DataLayer[27];
        skyLightLayers = new net.minecraft.world.level.chunk.DataLayer[27];
        lightLayerResolved = new boolean[27];

        boolean checkStaleLight = false;
        int snapshotSkyDarken = 0;
        try {
            if (world.dimensionType().hasSkyLight()) {
                snapshotSkyDarken = world.getSkyDarken();
                checkStaleLight = snapshotSkyDarken <= 0;
            }
        } catch (Exception ignored) {
            checkStaleLight = false;
        }

        boolean coarseTint = lodTier >= 1;
        int[] waterColumnTint = new int[256];
        boolean[] waterColumnInit = new boolean[256];
        int[] grassColumnTint = new int[256];
        boolean[] grassColumnInit = new boolean[256];
        int[] coarseTintState = coarseTint ? new int[64] : null;
        int[] coarseTint0 = coarseTint ? new int[64] : null;
        int[] coarseTint1 = coarseTint ? new int[64] : null;
        int[] coarseTint2 = coarseTint ? new int[64] : null;
        int[] coarseTint3 = coarseTint ? new int[64] : null;
        boolean[] coarseTintInit = coarseTint ? new boolean[64] : null;

        for (int py = effMin; py < effMax; py++) {
            for (int pz = effMin; pz < effMax; pz++) {
                for (int px = effMin; px < effMax; px++) {
                    int wx = baseX + px - PADDED_RADIUS;
                    int wy = baseY + py - PADDED_RADIUS;
                    int wz = baseZ + pz - PADDED_RADIUS;
                    int pIdx = (py * PADDED_SIZE + pz) * PADDED_SIZE + px;

                    mutablePos.set(wx, wy, wz);
                    boolean inner = px >= PADDED_RADIUS && px < PADDED_RADIUS + SECTION_SIZE
                            && py >= PADDED_RADIUS && py < PADDED_RADIUS + SECTION_SIZE
                            && pz >= PADDED_RADIUS && pz < PADDED_RADIUS + SECTION_SIZE;
                    int stateId;
                    BlockState state;
                    if (inner) {
                        stateId = paddedBlockStates[pIdx];
                        if (uniformInner) {
                            state = uniformHolder[0];
                        } else {
                            state = stateId != 0 ? StateTable.state(stateId) : Blocks.AIR.defaultBlockState();
                        }
                    } else {
                        BlockState bs = null;
                        try {
                            bs = getBorderBlockState(neighborChunks, chunk, chunkX, chunkZ, chunkY, wx, wy, wz,
                                    world, mutablePos);
                        } catch (Exception ignored) {
                            try {
                                bs = world.getBlockState(mutablePos);
                            } catch (Exception ignored2) {
                                bs = Blocks.AIR.defaultBlockState();
                            }
                        }
                        state = bs;
                        int pi = palette.indexFor(bs);
                        int sid = 0;
                        try {
                            sid = palette.ids.get(pi);
                        } catch (Exception ignored) {
                        }
                        stateId = sid;
                        paddedBlockStates[pIdx] = sid;
                        if (sid != 0) {
                            hasAnyBlock = true;
                        }
                        if (!far) {
                            try {
                                paddedOcclusion[pIdx] = palette.occ.get(pi);
                                paddedShade[pIdx] = palette.shade.get(pi);
                                paddedEmission[pIdx] = palette.emission.get(pi);
                            } catch (Exception ignored) {
                            }
                        }
                    }

                    boolean needLight = false;
                    if (stateId != 0) {
                        needLight = true;
                    } else if (far) {
                        if (px + 1 < PADDED_SIZE && paddedBlockStates[pIdx + 1] != 0) {
                            needLight = true;
                        } else if (px - 1 >= 0 && paddedBlockStates[pIdx - 1] != 0) {
                            needLight = true;
                        } else if (pz + 1 < PADDED_SIZE && paddedBlockStates[pIdx + PADDED_SIZE] != 0) {
                            needLight = true;
                        } else if (pz - 1 >= 0 && paddedBlockStates[pIdx - PADDED_SIZE] != 0) {
                            needLight = true;
                        } else {
                            int upIdx = pIdx + PADDED_SIZE * PADDED_SIZE;
                            int dnIdx = pIdx - PADDED_SIZE * PADDED_SIZE;
                            if (upIdx >= 0 && upIdx < PADDED_VOLUME && paddedBlockStates[upIdx] != 0) {
                                needLight = true;
                            } else if (dnIdx >= 0 && dnIdx < PADDED_VOLUME && paddedBlockStates[dnIdx] != 0) {
                                needLight = true;
                            }
                        }
                    } else {
                        boolean foundSolid = false;
                        for (int dy = -1; dy <= 1 && !foundSolid; dy++) {
                            int ny = py + dy;
                            if (ny < 0 || ny >= PADDED_SIZE) {
                                continue;
                            }
                            for (int dzz = -1; dzz <= 1 && !foundSolid; dzz++) {
                                int nz = pz + dzz;
                                if (nz < 0 || nz >= PADDED_SIZE) {
                                    continue;
                                }
                                for (int dxx = -1; dxx <= 1; dxx++) {
                                    if (dxx == 0 && dy == 0 && dzz == 0) {
                                        continue;
                                    }
                                    int nx = px + dxx;
                                    if (nx < 0 || nx >= PADDED_SIZE) {
                                        continue;
                                    }
                                    int nIdx = (ny * PADDED_SIZE + nz) * PADDED_SIZE + nx;
                                    if (paddedBlockStates[nIdx] != 0) {
                                        foundSolid = true;
                                        break;
                                    }
                                }
                            }
                        }
                        needLight = foundSolid;
                    }
                    if (!needLight) {
                        paddedLight[pIdx] = 0;
                    } else {
                        int sectionX = wx >> 4;
                        int sectionY = wy >> 4;
                        int sectionZ = wz >> 4;
                        int layerIdx = ((sectionY - chunkY + 1) * 3 + (sectionZ - chunkZ + 1)) * 3 +
                                (sectionX - chunkX + 1);
                        int bl;
                        int sl;
                        if (layerIdx < 0 || layerIdx >= 27) {
                            bl = blockLightListener.getLightValue(mutablePos);
                            sl = skyLightListener.getLightValue(mutablePos);
                        } else {
                            if (!lightLayerResolved[layerIdx]) {
                                net.minecraft.core.SectionPos sectionPos = net.minecraft.core.SectionPos.of(sectionX,
                                        sectionY,
                                        sectionZ);
                                blockLightLayers[layerIdx] = blockLightListener.getDataLayerData(sectionPos);
                                skyLightLayers[layerIdx] = skyLightListener.getDataLayerData(sectionPos);
                                lightLayerResolved[layerIdx] = true;
                            }
                            net.minecraft.world.level.chunk.DataLayer blockLayer = blockLightLayers[layerIdx];
                            net.minecraft.world.level.chunk.DataLayer skyLayer = skyLightLayers[layerIdx];
                            bl = blockLayer != null ? blockLayer.get(wx & 15, wy & 15, wz & 15)
                                    : blockLightListener.getLightValue(mutablePos);
                            sl = skyLayer != null ? skyLayer.get(wx & 15, wy & 15, wz & 15)
                                    : skyLightListener.getLightValue(mutablePos);
                        }
                        if (checkStaleLight && bl == 0 && sl == 0 && stateId == 0
                                && px > 0 && px < PADDED_SIZE - 1
                                && py > 0 && py < PADDED_SIZE - 1
                                && pz > 0 && pz < PADDED_SIZE - 1
                                && paddedBlockStates[pIdx - 1] == 0
                                && paddedBlockStates[pIdx + 1] == 0
                                && paddedBlockStates[pIdx - PADDED_SIZE] == 0
                                && paddedBlockStates[pIdx + PADDED_SIZE] == 0
                                && paddedBlockStates[pIdx - PADDED_SIZE * PADDED_SIZE] == 0
                                && paddedBlockStates[pIdx + PADDED_SIZE * PADDED_SIZE] == 0) {
                            int liveBl = blockLightListener.getLightValue(mutablePos);
                            int liveSl = skyLightListener.getLightValue(mutablePos);
                            if (liveBl != 0 || liveSl != 0) {
                                bl = liveBl;
                                sl = liveSl;
                            }
                        }
                        paddedLight[pIdx] = (byte) ((bl & 0xF) | ((sl & 0xF) << 4));
                    }

                    if (inner) {
                        int x = px - PADDED_RADIUS;
                        int y = py - PADDED_RADIUS;
                        int z = pz - PADDED_RADIUS;
                        int tintBase = (y * 256 + z * 16 + x) * BIOME_TINT_SLOTS;
                        int coarseIdx = -1;
                        if (coarseTint && stateId != 0) {
                            coarseIdx = ((y >> 2) * 4 + (z >> 2)) * 4 + (x >> 2);
                            if (coarseTintInit[coarseIdx] && coarseTintState[coarseIdx] == stateId) {
                                biomeTints[tintBase] = coarseTint0[coarseIdx];
                                biomeTints[tintBase + 1] = coarseTint1[coarseIdx];
                                biomeTints[tintBase + 2] = coarseTint2[coarseIdx];
                                biomeTints[tintBase + 3] = coarseTint3[coarseIdx];
                                continue;
                            }
                        }
                        biomeTints[tintBase] = 0xFFFFFF;
                        biomeTints[tintBase + 1] = 0xFFFFFF;
                        biomeTints[tintBase + 2] = 0xFFFFFF;
                        biomeTints[tintBase + 3] = 0xFFFFFF;
                        if (stateId != 0) {
                            mutablePos.set(baseX + x, baseY + y, baseZ + z);
                            FluidState fluid = state.getFluidState();
                            boolean water = !fluid.isEmpty() &&
                                    (fluid.getType() == net.minecraft.world.level.material.Fluids.WATER ||
                                            fluid.getType() == net.minecraft.world.level.material.Fluids.WATER);
                            boolean lava = !fluid.isEmpty() &&
                                    (fluid.getType() == net.minecraft.world.level.material.Fluids.LAVA ||
                                            fluid.getType() == net.minecraft.world.level.material.Fluids.LAVA);
                            if (water) {
                                int colIdx = (x * 16 + z) & 255;
                                int tint;
                                if (waterColumnInit[colIdx]) {
                                    tint = waterColumnTint[colIdx];
                                } else {
                                    tint = 0xFFFFFF;
                                    try {
                                        tint = net.minecraft.client.renderer.BiomeColors.getAverageWaterColor(world,
                                                mutablePos);
                                    } catch (Exception ignored) {
                                    }
                                    tint = tint == -1 ? 0xFFFFFF : tint;
                                    waterColumnTint[colIdx] = tint;
                                    waterColumnInit[colIdx] = true;
                                }
                                biomeTints[tintBase] = tint;
                            } else if (state.getBlock() == Blocks.GRASS_BLOCK) {
                                int colIdx = (x * 16 + z) & 255;
                                int tint;
                                if (grassColumnInit[colIdx]) {
                                    tint = grassColumnTint[colIdx];
                                } else {
                                    tint = 0xFFFFFF;
                                    try {
                                        net.minecraft.client.color.block.BlockTintSource source = getCachedTintSource(
                                                blockColors, state, 0);
                                        if (source != null) {
                                            tint = source.colorInWorld(state, world, mutablePos);
                                        } else {
                                            tint = getGrassTint(world, mutablePos);
                                        }
                                    } catch (Exception ignored) {
                                    }
                                    tint = tint == -1 ? 0xFFFFFF : tint;
                                    grassColumnTint[colIdx] = tint;
                                    grassColumnInit[colIdx] = true;
                                }
                                biomeTints[tintBase] = tint;
                            } else if (!lava) {
                                byte mask = 0;
                                try {
                                    Integer mpi = palette.index.get(state);
                                    if (mpi != null) {
                                        mask = palette.tintMask.get(mpi);
                                    } else {
                                        mask = getTintSlotMask(state, blockColors);
                                    }
                                } catch (Exception ignored) {
                                    mask = 0;
                                }
                                int remaining = mask;
                                while (remaining != 0) {
                                    int tintIndex = Integer.numberOfTrailingZeros(remaining);
                                    remaining &= remaining - 1;
                                    int tint = 0xFFFFFF;
                                    try {
                                        net.minecraft.client.color.block.BlockTintSource source = getCachedTintSource(
                                                blockColors, state, tintIndex);
                                        if (source != null) {
                                            tint = source.colorInWorld(state, world, mutablePos);
                                        }
                                    } catch (Exception ignored) {
                                    }
                                    biomeTints[tintBase + tintIndex] = tint == -1 ? 0xFFFFFF : tint;
                                }
                            }
                            if (coarseIdx >= 0) {
                                coarseTintInit[coarseIdx] = true;
                                coarseTintState[coarseIdx] = stateId;
                                coarseTint0[coarseIdx] = biomeTints[tintBase];
                                coarseTint1[coarseIdx] = biomeTints[tintBase + 1];
                                coarseTint2[coarseIdx] = biomeTints[tintBase + 2];
                                coarseTint3[coarseIdx] = biomeTints[tintBase + 3];
                            }
                        }
                    }
                }
            }
        }

        if (!hasAnyBlock) {
            return new SectionSnapshot(true, true, null, null, null, null, null, null);
        }

        if (!hasAnyBlock) {
            return new SectionSnapshot(true, true, null, null, null, null, null, null);
        }

        long centerBlockLightHash = 0L;
        long centerSkyLightHash = 0L;
        if (blockLightLayers != null && skyLightLayers != null) {
            centerBlockLightHash = hashDataLayer(blockLightLayers[13]);
            centerSkyLightHash = hashDataLayer(skyLightLayers[13]);
        }

        return new SectionSnapshot(true, false, paddedBlockStates, paddedLight,
                paddedOcclusion, paddedShade, paddedEmission, biomeTints,
                centerBlockLightHash, centerSkyLightHash);
    }

    static int pIdx(int x, int y, int z) {
        return ((y + PADDED_RADIUS) * PADDED_SIZE + (z + PADDED_RADIUS)) * PADDED_SIZE + (x + PADDED_RADIUS);
    }

    static final class SnapshotPalette {
        final java.util.HashMap<BlockState, Integer> index = new java.util.HashMap<>(128);
        final java.util.ArrayList<BlockState> states = new java.util.ArrayList<>(64);
        final java.util.ArrayList<Integer> ids = new java.util.ArrayList<>(64);
        final java.util.ArrayList<Byte> occ = new java.util.ArrayList<>(64);
        final java.util.ArrayList<Byte> shade = new java.util.ArrayList<>(64);
        final java.util.ArrayList<Byte> emission = new java.util.ArrayList<>(64);
        final java.util.ArrayList<Byte> tintMask = new java.util.ArrayList<>(64);
        final java.util.ArrayList<Boolean> solid = new java.util.ArrayList<>(64);
        final Object2IntOpenHashMap<BlockState> idCache;
        final IdentityHashMap<BlockState, Byte> occCache;
        final IdentityHashMap<BlockState, Byte> shadeCache;
        final IdentityHashMap<BlockState, Byte> emissionCache;
        final IdentityHashMap<BlockState, Byte> maskCache;
        final ClientLevel world;
        final BlockPos pos;
        final net.minecraft.client.color.block.BlockColors colors;

        SnapshotPalette(Object2IntOpenHashMap<BlockState> idCache,
                IdentityHashMap<BlockState, Byte> occCache,
                IdentityHashMap<BlockState, Byte> shadeCache,
                IdentityHashMap<BlockState, Byte> emissionCache,
                IdentityHashMap<BlockState, Byte> maskCache,
                ClientLevel world, BlockPos pos,
                net.minecraft.client.color.block.BlockColors colors) {
            this.idCache = idCache;
            this.occCache = occCache;
            this.shadeCache = shadeCache;
            this.emissionCache = emissionCache;
            this.maskCache = maskCache;
            this.world = world;
            this.pos = pos;
            this.colors = colors;
        }

        int indexFor(BlockState state) {
            Integer existing = index.get(state);
            if (existing != null) {
                return existing;
            }
            boolean air = true;
            try {
                air = state == null || state.isAir();
            } catch (Exception ignored) {
                air = false;
            }
            int id = 0;
            if (!air && state != null) {
                int cached = -1;
                try {
                    cached = idCache.getInt(state);
                } catch (Exception ignored) {
                    cached = -1;
                }
                if (cached != -1) {
                    id = cached;
                } else {
                    try {
                        id = Block.getId(state);
                    } catch (Exception ignored) {
                        id = 0;
                    }
                    if (id != 0) {
                        try {
                            if (idCache.size() < BS_ID_CACHE_CAP) {
                                idCache.put(state, id);
                            }
                        } catch (Exception ignored) {
                        }
                    }
                }
            }
            byte o = 0;
            byte s = (byte) 255;
            byte e = 0;
            if (id != 0 && state != null) {
                Byte cachedOcc = null;
                try {
                    cachedOcc = occCache.get(state);
                } catch (Exception ignored) {
                    cachedOcc = null;
                }
                if (cachedOcc != null) {
                    o = cachedOcc;
                    try {
                        Byte sh = shadeCache.get(state);
                        Byte em = emissionCache.get(state);
                        if (sh != null) {
                            s = sh;
                        }
                        if (em != null) {
                            e = em;
                        }
                    } catch (Exception ignored) {
                    }
                } else {
                    byte no = 0;
                    byte ns = (byte) 255;
                    byte ne = 0;
                    try {
                        boolean vb = false;
                        try {
                            vb = state.isViewBlocking(world, pos, new net.minecraft.world.phys.AABB(pos));
                        } catch (Exception ignored) {
                        }
                        int damp = 0;
                        try {
                            damp = state.getLightDampening();
                        } catch (Exception ignored) {
                        }
                        no = (byte) ((vb && damp != 0) ? 1 : 0);
                        float sf = 1.0f;
                        try {
                            sf = state.getShadeBrightness(world, pos);
                        } catch (Exception ignored) {
                        }
                        if (sf < 0.0f) {
                            sf = 0.0f;
                        }
                        if (sf > 1.0f) {
                            sf = 1.0f;
                        }
                        ns = (byte) Math.round(sf * 255.0f);
                        boolean er = false;
                        try {
                            er = state.emissiveRendering();
                        } catch (Exception ignored) {
                        }
                        ne = (byte) (er ? 1 : 0);
                    } catch (Exception ignored) {
                    }
                    try {
                        if (occCache.size() < PROP_CACHE_CAP) {
                            occCache.put(state, no);
                            shadeCache.put(state, ns);
                            emissionCache.put(state, ne);
                        }
                    } catch (Exception ignored) {
                    }
                    o = no;
                    s = ns;
                    e = ne;
                }
            }
            byte tm = 0;
            if (id != 0 && state != null) {
                try {
                    Byte cachedMask = maskCache.get(state);
                    if (cachedMask != null) {
                        tm = cachedMask;
                    } else {
                        byte mm = 0;
                        for (int i = 0; i < BIOME_TINT_SLOTS; i++) {
                            try {
                                if (colors != null && colors.getTintSource(state, i) != null) {
                                    mm |= (byte) (1 << i);
                                }
                            } catch (Exception ignored) {
                            }
                        }
                        try {
                            if (maskCache.size() < 8192) {
                                maskCache.put(state, mm);
                            }
                        } catch (Exception ignored) {
                        }
                        tm = mm;
                    }
                } catch (Exception ignored) {
                }
            }
            boolean sol = false;
            if (state != null) {
                try {
                    sol = state.isSolidRender();
                } catch (Exception ignored) {
                }
            }
            int idx = ids.size();
            try {
                index.put(state, idx);
            } catch (Exception ignored) {
                return 0;
            }
            states.add(state);
            ids.add(id);
            occ.add(o);
            shade.add(s);
            emission.add(e);
            tintMask.add(tm);
            solid.add(sol);
            return idx;
        }
    }

    static final ThreadLocal<Object2IntOpenHashMap<BlockState>> BS_ID_CACHE = ThreadLocal.withInitial(() -> {
        Object2IntOpenHashMap<BlockState> m = new Object2IntOpenHashMap<>(8192);
        m.defaultReturnValue(-1);
        return m;
    });
    static final int BS_ID_CACHE_CAP = 8192;

    static final ThreadLocal<RandomSource> REUSABLE_RANDOM = ThreadLocal
            .withInitial(() -> RandomSource.create(0));

    static final int STATE_BY_ID_CACHE_CAP = 16384;
    static final ThreadLocal<it.unimi.dsi.fastutil.ints.Int2ObjectOpenHashMap<BlockState>> STATE_BY_ID_CACHE = ThreadLocal
            .withInitial(() -> new it.unimi.dsi.fastutil.ints.Int2ObjectOpenHashMap<>(4096));
    static final ThreadLocal<IdentityHashMap<BlockState, BlockStateModel>> MODEL_CACHE = ThreadLocal
            .withInitial(IdentityHashMap::new);
    static final int MODEL_CACHE_CAP = 8192;
    static final ThreadLocal<IdentityHashMap<BlockState, net.minecraft.client.color.block.BlockTintSource[]>> TINT_SOURCE_CACHE = ThreadLocal
            .withInitial(IdentityHashMap::new);
    static final ThreadLocal<IdentityHashMap<BlockState, Byte>> TINT_SLOT_MASK_CACHE = ThreadLocal
            .withInitial(IdentityHashMap::new);
    static final ThreadLocal<java.util.ArrayList<BlockStateModelPart>> PARTS_POOL = ThreadLocal
            .withInitial(java.util.ArrayList::new);
    static final ThreadLocal<com.pebbles_boon.metalrender.culling.ShapeComparisonCache> SHAPE_CACHE = ThreadLocal
            .withInitial(com.pebbles_boon.metalrender.culling.ShapeComparisonCache::new);

    static final java.util.concurrent.atomic.AtomicInteger THREAD_LOCAL_GENERATION = new java.util.concurrent.atomic.AtomicInteger();
    static final ThreadLocal<Integer> THREAD_LOCAL_GEN = ThreadLocal.withInitial(() -> 0);

    public static void wipeLocals() {
        THREAD_LOCAL_GENERATION.incrementAndGet();
    }

    static void maybeFreshenLocals() {
        int gen = THREAD_LOCAL_GENERATION.get();
        if (THREAD_LOCAL_GEN.get() != gen) {
            STATE_BY_ID_CACHE.remove();
            MODEL_CACHE.remove();
            TINT_SOURCE_CACHE.remove();
            TINT_SLOT_MASK_CACHE.remove();
            PARTS_POOL.remove();
            BS_ID_CACHE.remove();
            OCCLUSION_CACHE.remove();
            SHADE_CACHE.remove();
            EMISSION_CACHE.remove();
            THREAD_LOCAL_GEN.set(gen);
        }
    }

    static net.minecraft.client.color.block.BlockTintSource getCachedTintSource(
            net.minecraft.client.color.block.BlockColors blockColors, BlockState state, int tintIndex) {
        if (tintIndex < 0 || tintIndex >= BIOME_TINT_SLOTS) {
            return null;
        }
        IdentityHashMap<BlockState, net.minecraft.client.color.block.BlockTintSource[]> cache = TINT_SOURCE_CACHE
                .get();
        net.minecraft.client.color.block.BlockTintSource[] sources = cache.get(state);
        if (sources == null) {
            sources = new net.minecraft.client.color.block.BlockTintSource[BIOME_TINT_SLOTS];
            if (cache.size() < 8192) {
                cache.put(state, sources);
            }
        }
        net.minecraft.client.color.block.BlockTintSource source = sources[tintIndex];
        if (source == null) {
            source = blockColors.getTintSource(state, tintIndex);
            sources[tintIndex] = source;
        }
        return source;
    }

    static byte getTintSlotMask(BlockState state,
            net.minecraft.client.color.block.BlockColors blockColors) {
        IdentityHashMap<BlockState, Byte> cache = TINT_SLOT_MASK_CACHE.get();
        Byte cached = cache.get(state);
        if (cached != null) {
            return cached;
        }
        byte mask = 0;
        for (int i = 0; i < BIOME_TINT_SLOTS; i++) {
            try {
                if (blockColors.getTintSource(state, i) != null) {
                    mask |= (byte) (1 << i);
                }
            } catch (Exception ignored) {
            }
        }
        if (cache.size() < 8192) {
            cache.put(state, mask);
        }
        return mask;
    }

    static boolean shouldMerge(int lodTier) {
        MetalRenderConfig cfg = MetalRenderClient.getConfig();
        if (lodTier == 0)
            return true;
        if (cfg == null)
            return false;
        return lodTier == 1 ? cfg.enableGreedyMid : cfg.enableGreedyFar;
    }

    // do mesh build
    void doMeshBuild(int chunkX, int chunkY, int chunkZ,
            SectionSnapshot snapshot, long key, long generation, long globalGeneration,
            MeshBuildContext context, int lodTier, long contentEpochAtSubmit) {
        long buildStart = System.nanoTime();
        try {
            if (isTaskCancelled(key, generation, globalGeneration)) {
                return;
            }

            if (snapshot != null && snapshot.paddedBlockStates != null &&
                    isSectionFullyOccluded(snapshot.paddedBlockStates)) {
                removeEmptyMesh(key, chunkX, chunkY, chunkZ, generation, globalGeneration);
                return;
            }

            GrowableStagingBuffer vertexHolder = VERTEX_BUF_POOL.get();
            GrowableStagingBuffer waterHolder = WATER_BUF_POOL.get();
            vertexHolder.clear();
            waterHolder.clear();

            MeshBuilder builder = new MeshBuilder(vertexHolder, waterHolder, context.blockModels,
                    snapshot, context, chunkX, chunkY, chunkZ, lodTier);
            boolean tiersNow = tiersActive();
            boolean arenaWater = tiersNow && ARENA_WATER;
            builder.arenaWater = arenaWater;

            builder.build();

            if (tiersNow && shouldMerge(lodTier) && !builder.hostStream) {
                builder.opaqueQuadCount = QuadTiers.mergeFullDetail(vertexHolder.buf, builder.opaqueQuadCount);
            }

            int opaqueQuadCount = builder.opaqueQuadCount;
            int waterQuadCount = builder.waterQuadCount;
            int quadCount = opaqueQuadCount + waterQuadCount;

            if (quadCount == 0) {
                removeEmptyMesh(key, chunkX, chunkY, chunkZ, generation, globalGeneration);
                return;
            }

            if (isTaskCancelled(key, generation, globalGeneration)) {
                return;
            }

            int opaqueBytesUncompressed = opaqueQuadCount * 4 * VERTEX_STRIDE;
            ByteBuffer vertexBuffer = vertexHolder.buf;
            vertexBuffer.flip();
            int[] facingQuadCounts = bucketQuadsByFacing(vertexHolder, opaqueQuadCount, waterQuadCount,
                    builder.opaqueMeta);

            boolean tiered = false;
            int tierPayloadBytes = 0;
            QuadTiers.Section tierSection = null;
            int arenaWaterQuads = 0;
            ByteBuffer hostExt = null;
            if (tiersNow) {
                tiered = true;
                arenaWaterQuads = arenaWater ? waterQuadCount : 0;
                if (opaqueQuadCount + arenaWaterQuads > 0) {
                    tierSection = TIER_SECTION.get();
                    boolean verify = VERIFY_COMPRESS && TIER_VERIFIED.getAndIncrement() < 256;
                    ByteBuffer waterSrc = null;
                    if (arenaWaterQuads > 0) {
                        waterSrc = waterHolder.buf.duplicate().order(waterHolder.buf.order());
                        waterSrc.flip();
                    }
                    QuadTiers.build(tierSection, vertexHolder.buf, facingQuadCounts, opaqueQuadCount, waterSrc,
                            arenaWaterQuads, true, verify);
                    tierPayloadBytes = tierSection.quadBytes;
                    if (builder.hostStream) {
                        hostExt = QuadTiers.buildHostStream(tierSection, builder.opaqueMeta, opaqueQuadCount,
                                builder.waterMeta, arenaWaterQuads);
                    }
                }
            }
            int legacyWaterQuads = waterQuadCount - arenaWaterQuads;

            int opaqueFormat = VERTEX_FORMAT_UNCOMPRESSED;
            int opaqueBytes = tiered ? 0 : opaqueBytesUncompressed;
            ByteBuffer compressedOpaque = null;
            boolean meshShadersOn = false;
            try {
                meshShadersOn = NativeBridge.nAreMeshShadersActive();
            } catch (Throwable ignored) {
                meshShadersOn = false;
            }
            if (!tiered && meshShadersOn && opaqueQuadCount > 0) {
                COMPRESS_ATTEMPTS.incrementAndGet();
                try {
                    ByteBuffer srcDup = vertexHolder.buf.duplicate();
                    if (COMPRESS_BYTE_ORDER)
                        srcDup.order(ByteOrder.nativeOrder());
                    srcDup.position(0);
                    srcDup.limit(opaqueBytesUncompressed);
                    compressedOpaque = tryCompressOpaqueQuads(srcDup, opaqueQuadCount);
                    if (compressedOpaque != null && VERIFY_COMPRESS && COMPRESS_VERIFIED.getAndIncrement() < 256) {
                        COMPRESS_VERIFY_BAD.addAndGet(verifyCompressedQuads(srcDup, compressedOpaque, opaqueQuadCount));
                    }
                } catch (Exception ignored) {
                    noteCompressReject("exception");
                    compressedOpaque = null;
                }
                if (compressedOpaque != null) {
                    COMPRESS_SUCCESS.incrementAndGet();
                    opaqueFormat = VERTEX_FORMAT_COMPRESSED_QUAD;
                    opaqueBytes = opaqueQuadCount * QUAD_RECORD_STRIDE;
                }
            }

            if (legacyWaterQuads > 0) {
                ByteBuffer waterBuffer = waterHolder.buf;
                waterBuffer.flip();
                int waterBytes = waterBuffer.remaining();
                if (compressedOpaque != null) {
                    if (vertexHolder.buf.capacity() < opaqueBytes + waterBytes) {
                        vertexHolder.growPreservingPrefix(opaqueBytes + waterBytes, 0);
                    }
                    vertexBuffer = vertexHolder.buf;
                    vertexBuffer.clear();
                    ByteBuffer cdup = compressedOpaque.duplicate();
                    vertexBuffer.put(cdup);
                    vertexBuffer.limit(vertexBuffer.capacity());
                    vertexBuffer.position(opaqueBytes);
                    vertexBuffer.put(waterBuffer);
                } else {
                    if (vertexHolder.buf.capacity() < opaqueBytes + waterBytes) {
                        vertexHolder.growPreservingPrefix(opaqueBytes + waterBytes, opaqueBytes);
                    }
                    vertexBuffer = vertexHolder.buf;
                    vertexBuffer.limit(vertexBuffer.capacity());
                    vertexBuffer.position(opaqueBytes);
                    vertexBuffer.put(waterBuffer);
                }
            } else if (compressedOpaque != null) {
                if (vertexHolder.buf.capacity() < opaqueBytes) {
                    vertexHolder.growPreservingPrefix(opaqueBytes, 0);
                }
                vertexBuffer = vertexHolder.buf;
                vertexBuffer.clear();
                vertexBuffer.put(compressedOpaque.duplicate());
            }
            vertexBuffer = vertexHolder.buf;
            vertexBuffer.flip();
            long visibilityMask = computeVisibilityMask(snapshot.paddedBlockStates);
            int dataLen = opaqueBytes + legacyWaterQuads * 4 * VERTEX_STRIDE;

            if (isTaskCancelled(key, generation, globalGeneration)) {
                return;
            }

            int roundedSize = dataLen > 0 ? roundToSizeClass(dataLen) : 0;
            long bufferHandle = 0;
            if (dataLen > 0) {
                UPLOAD_SEMAPHORE.acquireUninterruptibly();
                try {
                    bufferHandle = NativeBridge.nCreateBuffer(deviceHandle, roundedSize,
                            NativeMemory.STORAGE_MODE_SHARED);
                    if (bufferHandle == 0) {
                        return;
                    }
                    long uploadStart = System.nanoTime();
                    NativeBridge.nUploadBufferDataDirect(bufferHandle, vertexBuffer, 0, dataLen);
                    MetalRenderProfiler.getInstance().recordUploadTime(System.nanoTime() - uploadStart);
                    MetalRenderProfiler.getInstance().incrementUploadsDone(1);
                } finally {
                    UPLOAD_SEMAPHORE.release();
                }
            }
            if (tiered) {
                roundedSize += tierPayloadBytes;
            }

            ChunkMeshData mesh = new ChunkMeshData(bufferHandle, quadCount, chunkX, chunkY, chunkZ,
                    context.buildPlayerCX, context.buildPlayerCY, context.buildPlayerCZ,
                    visibilityMask, facingQuadCounts, lodTier,
                    builder.missingNeighbors,
                    opaqueFormat);
            mesh.tiered = tiered;
            synchronized (dirtyGeneration) {
                if (isTaskCancelled(key, generation, globalGeneration) || !isInBuildRange(chunkX, chunkZ)) {
                    if (bufferHandle != 0) {
                        NativeBridge.nDestroyBuffer(bufferHandle);
                    }
                    return;
                }
                if (tiered) {
                    boolean published = tierSection != null
                            ? NativeBridge.nArenaPublish(chunkX, chunkY, chunkZ, lodTier, tierSection.quads,
                                    tierSection.quadBytes, tierSection.units, tierSection.unitCount,
                                    opaqueQuadCount + arenaWaterQuads)
                            : NativeBridge.nArenaPublish(chunkX, chunkY, chunkZ, lodTier, null, 0, null, 0, 0);
                    if (published && hostExt != null && !NativeBridge.nArenaPublishExt(chunkX, chunkY, chunkZ, hostExt,
                            hostExt.remaining())) {
                        markDirtyWithReason(chunkX, chunkY, chunkZ, "host_stream_retry");
                    }
                    if (!published) {
                        if (bufferHandle != 0) {
                            NativeBridge.nDestroyBuffer(bufferHandle);
                        }
                        markDirtyWithReason(chunkX, chunkY, chunkZ, "arena_publish_retry");
                        MetalLogger.error("terrain arena publish failed [%d,%d,%d]", chunkX, chunkY, chunkZ);
                        return;
                    }
                }
                ChunkMeshData old;
                synchronized (meshCache) {
                    old = meshCache.put(key, mesh);
                }
                if (old == null) {
                    DIAG_NEW.incrementAndGet();
                    meshCountAtomic.incrementAndGet();
                    vertexCountAtomic.addAndGet(mesh.quadCount * 4);
                    totalQuadCountAcc.addAndGet(mesh.quadCount);
                    residentQuadBytesAcc.addAndGet((long) roundedSize);
                } else {
                    DIAG_REPLACE.incrementAndGet();
                    vertexCountAtomic.addAndGet(mesh.quadCount * 4 - old.quadCount * 4);
                    totalQuadCountAcc.addAndGet((long) mesh.quadCount - (long) old.quadCount);
                    residentQuadBytesAcc.addAndGet((long) (mesh.quadCount - old.quadCount) * 4L * 16L);
                }

                queueDrawRegistration(mesh, tiered ? legacyWaterQuads : quadCount,
                        tiered ? 0 : opaqueQuadCount, tiered ? null : facingQuadCounts);
                boolean stashedOld = false;
                synchronized (variantLock) {
                    long oldEpoch = meshEpochByKey.get(key);
                    meshEpochByKey.put(key, contentEpochAtSubmit);
                    if (old != null && old.bufferHandle != bufferHandle
                            && old.lodTier != mesh.lodTier && oldEpoch == contentEpochAtSubmit
                            && !tiered && !old.tiered && old.bufferHandle != 0) {
                        stashedOld = true;
                    }
                }
                if (stashedOld) {
                    stashVariant(key, old, contentEpochAtSubmit);
                } else if (old != null && old.bufferHandle != 0 && old.bufferHandle != bufferHandle) {
                    NativeBridge.nDestroyBuffer(old.bufferHandle);
                }

                meshUpdateGeneration.incrementAndGet();
                recordBuiltLightHashes(key, snapshot);
                recordVisibleLatency(key);
                MetalRenderProfiler.getInstance().incrementMeshesBuilt(1);
                synchronized (dirtyKeys) {
                    if (dirtyKeys.remove(key))
                        connectivityDirtyGeneration.incrementAndGet();
                }
            }
        } catch (Exception e) {
            java.io.StringWriter sw = new java.io.StringWriter();
            e.printStackTrace(new java.io.PrintWriter(sw));
            MetalLogger.error("mesh fail [%d,%d,%d]: %s\n%s", chunkX, chunkY, chunkZ, e.toString(), sw.toString());
        } finally {
            long buildElapsed = System.nanoTime() - buildStart;
            MetalRenderProfiler.getInstance().recordMeshingTime(buildElapsed);
        }
    }

    static void emitVertex(GrowableStagingBuffer target, short px, short py, short pz,
            short u, short v, byte r, byte g, byte b, byte a, byte light, byte nIdx) {
        target.ensureRemaining(VERTEX_STRIDE);
        ByteBuffer buf = target.buf;
        long w0 = (px & 0xFFFFL) | ((py & 0xFFFFL) << 16) | ((pz & 0xFFFFL) << 32) |
                ((u & 0xFFFFL) << 48);
        long w1 = (v & 0xFFFFL) | ((r & 0xFFL) << 16) | ((g & 0xFFL) << 24) |
                ((b & 0xFFL) << 32) | ((a & 0xFFL) << 40) |
                ((light & 0xFFL) << 48) | ((nIdx & 0xFFL) << 56);
        buf.putLong(w0);
        buf.putLong(w1);
    }

    static int[] bucketQuadsByFacing(GrowableStagingBuffer solidHolder, int opaqueQuadCount,
            int waterQuadCount, long[] meta) {
        ByteBuffer vertexBuffer = solidHolder.buf;
        int[] facingQuadCounts = new int[14];
        int totalQuads = Math.min(vertexBuffer.limit() / (4 * VERTEX_STRIDE),
                opaqueQuadCount + waterQuadCount);
        int boundedOpaqueQuadCount = Math.min(Math.max(opaqueQuadCount, 0), totalQuads);
        for (int i = 0; i < boundedOpaqueQuadCount; i++) {
            int nIdx = readNormalIndex(vertexBuffer, i);
            if (nIdx < 0 || nIdx >= 7) {
                nIdx = 6;
            }
            facingQuadCounts[nIdx]++;
        }

        final int quadBytes = 4 * VERTEX_STRIDE;
        int opaqueBytes = boundedOpaqueQuadCount * quadBytes;
        GrowableStagingBuffer bucketHolder = FACE_BUCKET_BUF_POOL.get();
        bucketHolder.clear();
        bucketHolder.ensureCapacity(Math.max(opaqueBytes, 1));
        ByteBuffer bucketBuffer = bucketHolder.buf;
        int[] bucketStarts = new int[7];
        int running = 0;
        for (int i = 0; i < 7; i++) {
            bucketStarts[i] = running;
            running += facingQuadCounts[i];
        }
        int[] bucketOffsets = Arrays.copyOf(bucketStarts, bucketStarts.length);
        long[] sortedMeta = meta != null ? new long[boundedOpaqueQuadCount] : null;
        for (int i = 0; i < boundedOpaqueQuadCount; i++) {
            int nIdx = readNormalIndex(vertexBuffer, i);
            if (nIdx < 0 || nIdx >= 7) {
                nIdx = 6;
            }
            bucketBuffer.put(bucketOffsets[nIdx] * quadBytes, vertexBuffer,
                    i * quadBytes, quadBytes);
            if (meta != null && sortedMeta != null) {
                sortedMeta[bucketOffsets[nIdx]] = meta[i];
            }
            bucketOffsets[nIdx]++;
        }
        if (sortedMeta != null) {
            System.arraycopy(sortedMeta, 0, meta, 0, boundedOpaqueQuadCount);
        }
        vertexBuffer.put(0, bucketBuffer, 0, opaqueBytes);
        return facingQuadCounts;
    }

    static byte readNormalIndex(ByteBuffer buf, int quadIndex) {
        int base = quadIndex * 4 * VERTEX_STRIDE;
        if (base + VERTEX_STRIDE > buf.limit())
            return 0;
        long w1 = buf.getLong(base + 8);
        return (byte) (w1 >>> 56);
    }

    static ByteBuffer rejectCompress(String reason) {
        noteCompressReject(reason);
        return null;
    }

    // try compress opaque quads
    static ByteBuffer tryCompressOpaqueQuads(ByteBuffer src, int opaqueQuadCount) {
        if (src == null || opaqueQuadCount <= 0)
            return rejectCompress("empty");
        if (src.limit() < opaqueQuadCount * 4 * VERTEX_STRIDE)
            return rejectCompress("short_buffer");
        ByteBuffer out = ByteBuffer.allocateDirect(opaqueQuadCount * QUAD_RECORD_STRIDE)
                .order(ByteOrder.nativeOrder());
        for (int q = 0; q < opaqueQuadCount; q++) {
            int base = q * 4 * VERTEX_STRIDE;
            long w0_0 = src.getLong(base + 0);
            long w1_0 = src.getLong(base + 8);
            long w0_1 = src.getLong(base + 16);
            long w1_1 = src.getLong(base + 24);
            long w0_2 = src.getLong(base + 32);
            long w1_2 = src.getLong(base + 40);
            long w0_3 = src.getLong(base + 48);
            long w1_3 = src.getLong(base + 56);

            int n0 = (int) ((w1_0 >>> 56) & 0xFF);
            int n1 = (int) ((w1_1 >>> 56) & 0xFF);
            int n2 = (int) ((w1_2 >>> 56) & 0xFF);
            int n3 = (int) ((w1_3 >>> 56) & 0xFF);
            if (n0 < 0 || n0 > 5 || n1 != n0 || n2 != n0 || n3 != n0)
                return rejectCompress("normal_mismatch");
            int normal = n0;

            int r0 = (int) ((w1_0 >>> 16) & 0xFF);
            int g0 = (int) ((w1_0 >>> 24) & 0xFF);
            int b0 = (int) ((w1_0 >>> 32) & 0xFF);
            int a0 = (int) ((w1_0 >>> 40) & 0xFF);
            int l0 = (int) ((w1_0 >>> 48) & 0xFF);
            int r1 = (int) ((w1_1 >>> 16) & 0xFF);
            int g1 = (int) ((w1_1 >>> 24) & 0xFF);
            int b1 = (int) ((w1_1 >>> 32) & 0xFF);
            int a1 = (int) ((w1_1 >>> 40) & 0xFF);
            int l1 = (int) ((w1_1 >>> 48) & 0xFF);
            int r2 = (int) ((w1_2 >>> 16) & 0xFF);
            int g2 = (int) ((w1_2 >>> 24) & 0xFF);
            int b2 = (int) ((w1_2 >>> 32) & 0xFF);
            int a2 = (int) ((w1_2 >>> 40) & 0xFF);
            int l2 = (int) ((w1_2 >>> 48) & 0xFF);
            int r3 = (int) ((w1_3 >>> 16) & 0xFF);
            int g3 = (int) ((w1_3 >>> 24) & 0xFF);
            int b3 = (int) ((w1_3 >>> 32) & 0xFF);
            int a3 = (int) ((w1_3 >>> 40) & 0xFF);
            int l3 = (int) ((w1_3 >>> 48) & 0xFF);
            if (r1 != r0 || g1 != g0 || b1 != b0 || a1 != a0 || l1 != l0)
                return rejectCompress("color_mismatch");
            if (r2 != r0 || g2 != g0 || b2 != b0 || a2 != a0 || l2 != l0)
                return rejectCompress("color_mismatch");
            if (r3 != r0 || g3 != g0 || b3 != b0 || a3 != a0 || l3 != l0)
                return rejectCompress("color_mismatch");
            if (a0 != 0xFF && a0 != 0xFE)
                return rejectCompress("alpha");

            int px0 = (short) (w0_0 & 0xFFFF);
            int py0 = (short) ((w0_0 >> 16) & 0xFFFF);
            int pz0 = (short) ((w0_0 >> 32) & 0xFFFF);
            int u0 = (int) ((w0_0 >>> 48) & 0xFFFF);
            int px1 = (short) (w0_1 & 0xFFFF);
            int py1 = (short) ((w0_1 >> 16) & 0xFFFF);
            int pz1 = (short) ((w0_1 >> 32) & 0xFFFF);
            int u1 = (int) ((w0_1 >>> 48) & 0xFFFF);
            int px2 = (short) (w0_2 & 0xFFFF);
            int py2 = (short) ((w0_2 >> 16) & 0xFFFF);
            int pz2 = (short) ((w0_2 >> 32) & 0xFFFF);
            int u2 = (int) ((w0_2 >>> 48) & 0xFFFF);
            int px3 = (short) (w0_3 & 0xFFFF);
            int py3 = (short) ((w0_3 >> 16) & 0xFFFF);
            int pz3 = (short) ((w0_3 >> 32) & 0xFFFF);
            int u3 = (int) ((w0_3 >>> 48) & 0xFFFF);
            int v0 = (int) (w1_0 & 0xFFFF);
            int v1 = (int) (w1_1 & 0xFFFF);
            int v2 = (int) (w1_2 & 0xFFFF);
            int v3 = (int) (w1_3 & 0xFFFF);

            int uMin = Math.min(Math.min(u0, u1), Math.min(u2, u3));
            int uMax = Math.max(Math.max(u0, u1), Math.max(u2, u3));
            int vMin = Math.min(Math.min(v0, v1), Math.min(v2, v3));
            int vMax = Math.max(Math.max(v0, v1), Math.max(v2, v3));
            if (uMin == uMax || vMin == vMax)
                return rejectCompress("uv_degenerate");
            if (u0 != (UV_PAT[0][0] == 0 ? uMin : uMax)
                    || v0 != (UV_PAT[0][1] == 0 ? vMin : vMax))
                return rejectCompress("uv_order");
            if (u1 != (UV_PAT[1][0] == 0 ? uMin : uMax)
                    || v1 != (UV_PAT[1][1] == 0 ? vMin : vMax))
                return rejectCompress("uv_order");
            if (u2 != (UV_PAT[2][0] == 0 ? uMin : uMax)
                    || v2 != (UV_PAT[2][1] == 0 ? vMin : vMax))
                return rejectCompress("uv_order");
            if (u3 != (UV_PAT[3][0] == 0 ? uMin : uMax)
                    || v3 != (UV_PAT[3][1] == 0 ? vMin : vMax))
                return rejectCompress("uv_order");

            int minX = Math.min(Math.min(px0, px1), Math.min(px2, px3));
            int maxX = Math.max(Math.max(px0, px1), Math.max(px2, px3));
            int minY = Math.min(Math.min(py0, py1), Math.min(py2, py3));
            int maxY = Math.max(Math.max(py0, py1), Math.max(py2, py3));
            int minZ = Math.min(Math.min(pz0, pz1), Math.min(pz2, pz3));
            int maxZ = Math.max(Math.max(pz0, pz1), Math.max(pz2, pz3));

            int bx = 0, by = 0, bz = 0, w = 0, h = 0;
            int overlay = 0;
            int[] pat = FACE_VERTS[normal];
            if (normal == 0 || normal == 1) {
                if (minY != maxY)
                    return rejectCompress("plane_y");
                if (minX == maxX || minZ == maxZ)
                    return rejectCompress("plane_y_size");
                if ((minX & 255) != 0 || (maxX & 255) != 0
                        || (minZ & 255) != 0 || (maxZ & 255) != 0)
                    return rejectCompress("grid_y");
                if ((minY & 255) != 0)
                    return rejectCompress("grid_y");
                int plane = minY;
                int expectedBy = (normal == 1) ? (plane / 256 - 1) : (plane / 256);
                if (expectedBy < 0 || expectedBy > 15)
                    return rejectCompress("bounds_y");
                bx = minX / 256;
                by = expectedBy;
                bz = minZ / 256;
                w = (maxX - minX) / 256;
                h = (maxZ - minZ) / 256;
            } else if (normal == 4 || normal == 5) {
                if (minX != maxX)
                    return rejectCompress("plane_x");
                if (minY == maxY || minZ == maxZ)
                    return rejectCompress("plane_x_size");
                if ((minY & 255) != 0 || (maxY & 255) != 0
                        || (minZ & 255) != 0 || (maxZ & 255) != 0)
                    return rejectCompress("grid_x");
                int plane = minX;
                int rem = plane & 255;
                int planeMod = ((plane % 256) + 256) % 256;
                int basePlane = plane;
                if (planeMod == 0) {
                    overlay = 0;
                } else if (planeMod == 1 && normal == 5) {
                    overlay = 1;
                    basePlane = plane - 1;
                } else if (planeMod == 255 && normal == 4) {
                    overlay = 1;
                    basePlane = plane + 1;
                } else {
                    return rejectCompress("overlay_x");
                }
                int expectedBx = (normal == 5) ? (basePlane / 256 - 1) : (basePlane / 256);
                if (expectedBx < 0 || expectedBx > 15)
                    return rejectCompress("bounds_x");
                if ((basePlane & 255) != 0)
                    return rejectCompress("grid_x");
                bx = expectedBx;
                by = minY / 256;
                bz = minZ / 256;
                w = (maxZ - minZ) / 256;
                h = (maxY - minY) / 256;
                if (rem != 0 && overlay == 0)
                    return rejectCompress("overlay_x");
            } else {
                if (minZ != maxZ)
                    return rejectCompress("plane_z");
                if (minX == maxX || minY == maxY)
                    return rejectCompress("plane_z_size");
                if ((minX & 255) != 0 || (maxX & 255) != 0
                        || (minY & 255) != 0 || (maxY & 255) != 0)
                    return rejectCompress("grid_z");
                int plane = minZ;
                int planeMod = ((plane % 256) + 256) % 256;
                int basePlane = plane;
                if (planeMod == 0) {
                    overlay = 0;
                } else if (planeMod == 1 && normal == 3) {
                    overlay = 1;
                    basePlane = plane - 1;
                } else if (planeMod == 255 && normal == 2) {
                    overlay = 1;
                    basePlane = plane + 1;
                } else {
                    return rejectCompress("overlay_z");
                }
                int expectedBz = (normal == 3) ? (basePlane / 256 - 1) : (basePlane / 256);
                if (expectedBz < 0 || expectedBz > 15)
                    return rejectCompress("bounds_z");
                if ((basePlane & 255) != 0)
                    return rejectCompress("grid_z");
                bx = minX / 256;
                by = minY / 256;
                bz = expectedBz;
                w = (maxX - minX) / 256;
                h = (maxY - minY) / 256;
            }
            if (bx < 0 || bx > 15 || by < 0 || by > 15 || bz < 0 || bz > 15)
                return rejectCompress("bounds");
            if (w < 1 || w > 16 || h < 1 || h > 16)
                return rejectCompress("size");
            if (bx + (normal == 1 || normal == 0 || normal == 3 || normal == 2 ? w : 0) > 16)
                return rejectCompress("bounds");
            int[] pxA = { px0, px1, px2, px3 };
            int[] pyA = { py0, py1, py2, py3 };
            int[] pzA = { pz0, pz1, pz2, pz3 };
            for (int j = 0; j < 4; j++) {
                int ex = (pat[j * 3 + 0] == 0) ? minX : maxX;
                int ey = (pat[j * 3 + 1] == 0) ? minY : maxY;
                int ez = (pat[j * 3 + 2] == 0) ? minZ : maxZ;
                if (pxA[j] != ex || pyA[j] != ey || pzA[j] != ez)
                    return rejectCompress("position");
            }

            int leavesBit = (a0 == 0xFE) ? 1 : 0;
            int word0 = (bx & 0xF) | ((by & 0xF) << 4) | ((bz & 0xF) << 8)
                    | ((normal & 0x7) << 12) | ((leavesBit & 0x1) << 15)
                    | (((w - 1) & 0xF) << 16) | (((h - 1) & 0xF) << 20)
                    | ((l0 & 0xFF) << 24);
            int flags = (overlay & 0x1);
            int word1 = (r0 & 0xFF) | ((g0 & 0xFF) << 8) | ((b0 & 0xFF) << 16)
                    | ((flags & 0xFF) << 24);
            int word2 = (uMin & 0xFFFF) | ((uMax & 0xFFFF) << 16);
            int word3 = (vMin & 0xFFFF) | ((vMax & 0xFFFF) << 16);
            out.putInt(word0);
            out.putInt(word1);
            out.putInt(word2);
            out.putInt(word3);
        }
        out.flip();
        return out;
    }

    static long verifyCompressedQuads(ByteBuffer source, ByteBuffer compressed, int count) {
        long bad = 0;
        for (int q = 0; q < count; q++) {
            int offset = q * QUAD_RECORD_STRIDE;
            int word0 = compressed.getInt(offset);
            int word1 = compressed.getInt(offset + 4);
            int word2 = compressed.getInt(offset + 8);
            int word3 = compressed.getInt(offset + 12);
            int bx = word0 & 15, by = (word0 >>> 4) & 15, bz = (word0 >>> 8) & 15;
            int normal = (word0 >>> 12) & 7;
            if (normal > 5) {
                bad++;
                continue;
            }
            int width = ((word0 >>> 16) & 15) + 1;
            int height = ((word0 >>> 20) & 15) + 1;
            int x0 = bx * 256, y0 = by * 256, z0 = bz * 256;
            int x1 = x0, y1 = y0, z1 = z0;
            int overlay = (word1 >>> 24) & 1;
            if (normal < 2) {
                x1 = (bx + width) * 256;
                z1 = (bz + height) * 256;
                y0 = y1 = (by + (normal == 1 ? 1 : 0)) * 256;
            } else if (normal >= 4) {
                y1 = (by + height) * 256;
                z1 = (bz + width) * 256;
                x0 = x1 = (bx + (normal == 5 ? 1 : 0)) * 256 + overlay * (normal == 5 ? 1 : -1);
            } else {
                x1 = (bx + width) * 256;
                y1 = (by + height) * 256;
                z0 = z1 = (bz + (normal == 3 ? 1 : 0)) * 256 + overlay * (normal == 3 ? 1 : -1);
            }
            boolean mismatch = false;
            for (int corner = 0; corner < 4; corner++) {
                int x = FACE_VERTS[normal][corner * 3] == 0 ? x0 : x1;
                int y = FACE_VERTS[normal][corner * 3 + 1] == 0 ? y0 : y1;
                int z = FACE_VERTS[normal][corner * 3 + 2] == 0 ? z0 : z1;
                int u = UV_PAT[corner][0] == 0 ? word2 & 65535 : word2 >>> 16;
                int v = UV_PAT[corner][1] == 0 ? word3 & 65535 : word3 >>> 16;
                int alpha = ((word0 >>> 15) & 1) == 0 ? 255 : 254;
                long decoded0 = (x & 65535L) | ((y & 65535L) << 16) | ((z & 65535L) << 32) | ((long) u << 48);
                long decoded1 = v | ((word1 & 0xffffffL) << 16) | ((long) alpha << 40)
                        | ((long) (word0 >>> 24) << 48) | ((long) normal << 56);
                int vertex = q * 4 * VERTEX_STRIDE + corner * VERTEX_STRIDE;
                if (source.getLong(vertex) != decoded0 || source.getLong(vertex + 8) != decoded1)
                    mismatch = true;
            }
            if (mismatch)
                bad++;
        }
        return bad;
    }

    public ChunkMeshData getMesh(int cx, int cy, int cz) {
        long key = packChunkKey(cx, cy, cz);
        synchronized (meshCache) {
            return meshCache.get(key);
        }
    }

    void queueDrawRegistration(ChunkMeshData mesh) {
        int opaqueQuadCount = 0;
        for (int face = 0; face < 7; face++) {
            opaqueQuadCount += faceCount(mesh.facingQuadCounts, face);
        }
        queueDrawRegistration(mesh, mesh.quadCount, opaqueQuadCount, mesh.facingQuadCounts);
    }

    void queueDrawRegistration(ChunkMeshData mesh, int quadCount, int opaqueQuadCount, int[] facing) {
        synchronized (batchRegData) {
            int idx = batchRegCount * BATCH_REG_STRIDE;
            batchRegData[idx] = (mesh.chunkX & 0xFFFFFFFFL) | ((long) mesh.chunkY << 32);
            batchRegData[idx + 1] = (mesh.chunkZ & 0xFFFFFFFFL) | ((long) quadCount << 32);
            batchRegData[idx + 2] = mesh.bufferHandle;
            batchRegData[idx + 3] = mesh.visibilityMask;
            batchRegData[idx + 4] = (opaqueQuadCount & 0xFFFFFFFFL) | ((long) faceCount(facing, 0) << 32);
            for (int i = 1; i < 7; i += 2) {
                batchRegData[idx + 4 + (i + 1) / 2] = (faceCount(facing, i) & 0xFFFFFFFFL)
                        | ((long) faceCount(facing, i + 1) << 32);
            }
            batchRegData[idx + 8] = (mesh.lodTier & 0xFF) | ((long) (mesh.opaqueFormat & 0xFF) << 16);
            if (++batchRegCount == BATCH_REG_CAPACITY) {
                flushMeshRegistrations();
            }
        }
    }

    static int faceCount(int[] facing, int face) {
        return facing != null && face < facing.length ? Math.max(0, facing[face]) : 0;
    }

    static final class ConnectivityScratch {
        final long[] opaque = new long[64];
        final long[] visited = new long[64];
        final int[] stack = new int[4096];
    }

    static final ThreadLocal<ConnectivityScratch> CONNECTIVITY_SCRATCH = ThreadLocal
            .withInitial(ConnectivityScratch::new);

    static long computeVisibilityMask(int[] paddedBlockStates) {
        if (paddedBlockStates == null)
            return (1L << 36) - 1;
        long[] opaque = CONNECTIVITY_SCRATCH.get().opaque;
        Arrays.fill(opaque, 0);
        int count = 0;
        for (int y = 0; y < 16; y++) {
            for (int z = 0; z < 16; z++) {
                for (int x = 0; x < 16; x++) {
                    int padded = ((y + PADDED_RADIUS) * PADDED_SIZE + z + PADDED_RADIUS) * PADDED_SIZE + x
                            + PADDED_RADIUS;
                    if (padded >= paddedBlockStates.length)
                        continue;
                    int state = paddedBlockStates[padded];
                    if (state != 0 && isOpaqueState(state)) {
                        int cell = y * 256 + z * 16 + x;
                        opaque[cell >>> 6] |= 1L << cell;
                        count++;
                    }
                }
            }
        }
        return connectOpenCells(opaque, count);
    }

    static long connectOpenCells(long[] opaque, int count) {
        if (count == 4096)
            return 0;
        if (count < 256)
            return (1L << 36) - 1;
        ConnectivityScratch scratch = CONNECTIVITY_SCRATCH.get();
        long[] visited = scratch.visited;
        int[] stack = scratch.stack;
        Arrays.fill(visited, 0);
        long result = 0;
        for (int start = 0; start < 4096; start++) {
            if (((opaque[start >>> 6] | visited[start >>> 6]) & (1L << start)) != 0)
                continue;
            int top = 0;
            stack[top++] = start;
            visited[start >>> 6] |= 1L << start;
            int faces = 0;
            while (top > 0) {
                int cell = stack[--top];
                int x = cell & 15, z = (cell >>> 4) & 15, y = cell >>> 8;
                if (y == 0)
                    faces |= 1;
                if (y == 15)
                    faces |= 2;
                if (z == 0)
                    faces |= 4;
                if (z == 15)
                    faces |= 8;
                if (x == 0)
                    faces |= 16;
                if (x == 15)
                    faces |= 32;
                for (int direction = 0; direction < 6; direction++) {
                    int next = switch (direction) {
                        case 0 -> y > 0 ? cell - 256 : -1;
                        case 1 -> y < 15 ? cell + 256 : -1;
                        case 2 -> z > 0 ? cell - 16 : -1;
                        case 3 -> z < 15 ? cell + 16 : -1;
                        case 4 -> x > 0 ? cell - 1 : -1;
                        default -> x < 15 ? cell + 1 : -1;
                    };
                    if (next < 0 || ((opaque[next >>> 6] | visited[next >>> 6]) & (1L << next)) != 0)
                        continue;
                    visited[next >>> 6] |= 1L << next;
                    stack[top++] = next;
                }
            }
            for (int face = 0; face < 6; face++)
                if ((faces & (1 << face)) != 0)
                    result |= (long) faces << (face * 6);
        }
        return result;
    }

    static boolean isSectionFullyOccluded(int[] paddedBlockStates) {
        if (paddedBlockStates == null) {
            return true;
        }
        for (Direction dir : ALL_DIRECTIONS) {
            if (!isSectionFaceOccluded(paddedBlockStates, dir)) {
                return false;
            }
        }
        return true;
    }

    static boolean isSectionFaceOccluded(int[] paddedBlockStates, Direction dir) {
        int stepX = dir.getStepX();
        int stepY = dir.getStepY();
        int stepZ = dir.getStepZ();
        int startX = stepX < 0 ? 0 : (stepX > 0 ? SECTION_SIZE - 1 : 0);
        int startY = stepY < 0 ? 0 : (stepY > 0 ? SECTION_SIZE - 1 : 0);
        int startZ = stepZ < 0 ? 0 : (stepZ > 0 ? SECTION_SIZE - 1 : 0);
        int endX = stepX != 0 ? startX + 1 : SECTION_SIZE;
        int endY = stepY != 0 ? startY + 1 : SECTION_SIZE;
        int endZ = stepZ != 0 ? startZ + 1 : SECTION_SIZE;

        for (int y = startY; y < endY; y++) {
            for (int z = startZ; z < endZ; z++) {
                for (int x = startX; x < endX; x++) {
                    int pIdx = ((y + PADDED_RADIUS) * PADDED_SIZE + (z + PADDED_RADIUS))
                            * PADDED_SIZE + (x + PADDED_RADIUS);
                    int stateId = paddedBlockStates[pIdx];
                    if (stateId == 0 || !isOpaqueState(stateId)) {
                        return false;
                    }
                    int nx = x + stepX;
                    int ny = y + stepY;
                    int nz = z + stepZ;
                    int nIdx = ((ny + PADDED_RADIUS) * PADDED_SIZE + (nz + PADDED_RADIUS))
                            * PADDED_SIZE + (nx + PADDED_RADIUS);
                    if (nIdx < 0 || nIdx >= paddedBlockStates.length) {
                        return false;
                    }
                    int neighborId = paddedBlockStates[nIdx];
                    if (neighborId == 0 || !isOpaqueState(neighborId)) {
                        return false;
                    }
                }
            }
        }
        return true;
    }

    static boolean isOpaqueState(int stateId) {
        return stateId != 0 && (StateTable.flags(stateId) & StateTable.SOLID_RENDER) != 0;
    }
}
