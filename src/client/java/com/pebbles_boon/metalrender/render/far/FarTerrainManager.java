package com.pebbles_boon.metalrender.render.far;

import com.pebbles_boon.metalrender.MetalRenderClient;
import com.pebbles_boon.metalrender.config.MetalRenderConfig;
import com.pebbles_boon.metalrender.nativebridge.NativeBridge;
import com.pebbles_boon.metalrender.render.chunk.ChunkMesher;
import com.pebbles_boon.metalrender.render.far.seed.FarSeedSource;
import com.pebbles_boon.metalrender.render.far.seed.SeedColumns;
import com.pebbles_boon.metalrender.util.MetalLogger;
import it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap;
import it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap;
import it.unimi.dsi.fastutil.longs.LongArrayList;
import it.unimi.dsi.fastutil.longs.LongOpenHashSet;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.PriorityBlockingQueue;
import java.util.concurrent.ThreadPoolExecutor;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import net.fabricmc.loader.api.FabricLoader;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.server.IntegratedServer;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.storage.LevelResource;

public final class FarTerrainManager {
    private static final FarTerrainManager INSTANCE = new FarTerrainManager();
    private static final int MAX_INFLIGHT_PER_THREAD = 8;
    private static final int QOS_UTILITY = 0x11;
    private static final int QOS_BACKGROUND = 0x09;
    private static volatile boolean qosUnavailable;
    private static final long REQUEST_INTERVAL_NS = 16_000_000L;
    private static final long NEAR_MASK_INTERVAL_NS = 50_000_000L;
    private static final double[] LADDER = { 0.0, 0.35, 1.0, 2.0, 4.0, 8.0, 16.0 };
    private static final double ZOOM_CAP = 3072.0;
    private static final double ZOOM_CAP_FULL = 16384.0;
    private static final long ZOOM_HOLD_MS = 3000L;
    private static final long UPLOAD_BYTES_PER_FRAME = 8L << 20;
    private static final int UPLOADS_PER_FRAME = 64;

    public static FarTerrainManager get() {
        return INSTANCE;
    }

    private abstract static class Job implements Runnable, Comparable<Job> {
        final double priority;
        final long seq;
        private static final AtomicLong SEQ = new AtomicLong();

        Job(double priority) {
            this.priority = priority;
            this.seq = SEQ.incrementAndGet();
        }

        @Override
        public int compareTo(Job o) {
            int c = Double.compare(priority, o.priority);
            return c != 0 ? c : Long.compare(seq, o.seq);
        }
    }

    private record Built(long key, long version, FarTileBuilder.Blob blob, int generation) {
    }

    private volatile boolean running;
    private volatile boolean initializing;
    private int pendingFar = -1;
    private int pendingQuality = -1;
    private long pendingSince;
    private volatile int generation;
    private ThreadPoolExecutor pool;
    private volatile FarStore store;
    private volatile Thread closing;
    private final java.util.concurrent.atomic.AtomicBoolean flushing = new java.util.concurrent.atomic.AtomicBoolean();
    private final java.util.concurrent.ExecutorService flusher = java.util.concurrent.Executors
            .newSingleThreadExecutor(r -> {
                Thread t = new Thread(() -> {
                    setThreadQos(QOS_BACKGROUND);
                    r.run();
                }, "metalrender-far-flush");
                t.setDaemon(true);
                t.setPriority(Thread.MIN_PRIORITY);
                return t;
            });
    private FarSeedSource seed;
    private FarLooks looks;
    private ClientLevel level;
    private int minY;
    private int farChunks;
    private int quality;
    private int startedMem;
    private int startedOpts = -1;
    private int sentOpts = -1;
    private boolean roughLod;
    private volatile boolean optCompact;
    private volatile boolean optPlane;
    private final it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap roughness = new it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap();
    private int selRd;
    private final LongOpenHashSet scaffold = new LongOpenHashSet();
    private LongOpenHashSet rootKeys = new LongOpenHashSet();
    private boolean rootsDirty = true;
    private int lastSelChunkX = Integer.MIN_VALUE;
    private int lastSelChunkZ = Integer.MIN_VALUE;
    private volatile float frameMsAvg;
    private long lastFrameNs;
    private long lastSwapNs;
    private long lastRequestNs;
    private long lastMaskNs;
    private int lastMaskRd = Integer.MIN_VALUE;
    private final LongArrayList requestScaffold = new LongArrayList();
    private final LongArrayList requestRoots = new LongArrayList();
    private long lastCoverageNs;
    private long lastHealMs;
    private long lastSelectNs;
    private final Long2LongOpenHashMap uncoveredSince = new Long2LongOpenHashMap();
    private long idleSince;
    private final LongOpenHashSet desiredAnc = new LongOpenHashSet();
    private float farRadius;
    private float radiusScale = 1.0f;
    private volatile boolean nativeReady;
    private volatile boolean nativeFailed;
    private int frame;
    private double lastSelX = Double.NaN;
    private double lastSelZ = Double.NaN;
    private int lastSelRd = -1;
    private final LongOpenHashSet desired = new LongOpenHashSet();
    private final LongArrayList desiredOrder = new LongArrayList();
    private int requestCursor;
    private final LongOpenHashSet live = new LongOpenHashSet();
    private final it.unimi.dsi.fastutil.longs.Long2ObjectOpenHashMap<LongOpenHashSet> liveUnder = new it.unimi.dsi.fastutil.longs.Long2ObjectOpenHashMap<>();
    private long zoomHoldUntil;
    private int baseThreads;
    private int boostThreads;
    private boolean poolBoosted;
    private final LongOpenHashSet built = new LongOpenHashSet();
    private final LongOpenHashSet inflight = new LongOpenHashSet();
    private final LongOpenHashSet uploaded = new LongOpenHashSet();
    private final Long2IntOpenHashMap missingMask = new Long2IntOpenHashMap();
    private final Long2LongOpenHashMap refreshAt = new Long2LongOpenHashMap();
    private final ConcurrentLinkedQueue<Built> results = new ConcurrentLinkedQueue<>();
    private final ConcurrentLinkedQueue<Long> changed = new ConcurrentLinkedQueue<>();
    private final ConcurrentLinkedQueue<Long> seeded = new ConcurrentLinkedQueue<>();
    private final ConcurrentLinkedQueue<Long> finished = new ConcurrentLinkedQueue<>();
    private final ArrayList<Built> uploadQueue = new ArrayList<>();
    private final long[] pollScratch = new long[4096];
    private final long[] liveScratch = new long[32768];
    private final FarNearMask nearMask = new FarNearMask();
    private final AtomicInteger ingestQueued = new AtomicInteger();
    private final java.util.concurrent.ConcurrentHashMap<Long, Long> editDue = new java.util.concurrent.ConcurrentHashMap<>();
    private long lastFlush;
    private boolean swapDirty = true;
    private volatile float fogReach;
    private float pixelScale = 700.0f;
    private float lastPixelScale = -1.0f;
    private int pixelVotes;
    private boolean zoomedView;
    private volatile double zoomK = 2.0;
    private static final long NO_TARGET = Long.MIN_VALUE;
    private volatile long zoomTarget = NO_TARGET;
    private volatile double zoomDist;
    private volatile double zoomReach = 24.0;
    private long lastSelTarget = NO_TARGET;
    private volatile double zoomCap = ZOOM_CAP_FULL;
    private float basePixelScale = 700.0f;
    private int fogShrinkFrames;
    private boolean coverageReset = true;
    private float viewX;
    private float viewZ = 1.0f;
    private float viewCos = -1.0f;
    private float viewSin;
    private float lastViewX;
    private float lastViewZ;
    private float coverage;
    private final long[] stats = new long[20];

    private FarTerrainManager() {
        Runtime.getRuntime().addShutdownHook(new Thread(() -> {
            FarStore s = store;
            if (s != null) {
                try {
                    s.flush();
                } catch (RuntimeException ignored) {
                }
            }
        }, "metalrender-far-shutdown"));
    }

    public boolean active() {
        return running && !initializing && nativeReady && farChunks > 0;
    }

    public int farChunks() {
        return running ? farChunks : 0;
    }

    public float totalBlocks(int renderDistanceChunks) {
        if (!active()) {
            return renderDistanceChunks * 16.0f;
        }
        return (renderDistanceChunks + farChunks) * 16.0f * radiusScale;
    }

    public float fogBlocks(int renderDistanceChunks) {
        float base = renderDistanceChunks * 16.0f;
        if (!active()) {
            return base;
        }
        float total = totalBlocks(renderDistanceChunks);
        return Math.max(base + 64.0f, total);
    }

    public float farDistanceBlocks(int renderDistanceChunks) {
        return totalBlocks(renderDistanceChunks);
    }

    public float farFogEnd(int renderDistanceChunks) {
        return fogBlocks(renderDistanceChunks);
    }

    public float farFogStart(int renderDistanceChunks) {
        float end = fogBlocks(renderDistanceChunks);
        return Math.min(end, Math.max(renderDistanceChunks * 16.0f, end * 0.75f));
    }

    public void drawExternalEx(long encoder, int width, int height, long opaque, long cutout) {
        if (isRunning()) {
            FarShaderNative.nFarExternalDrawEx(encoder, width, height, opaque, cutout);
        }
    }

    public void drawWaterEx(long encoder, int width, int height, long water) {
        if (isRunning()) {
            FarShaderNative.nFarExternalWaterDrawEx(encoder, width, height, water);
        }
    }

    public void drawShadow(com.pebbles_boon.metalrender.api.ShadowContext ctx, long encoder) {
        com.pebbles_boon.metalrender.api.ShaderHost host = com.pebbles_boon.metalrender.api.MetalRenderApi
                .getShaderHost();
        if (host == null || ctx == null || !isRunning() || !host.wantsShadowPass()) {
            return;
        }
        long pso = host.farTerrainPipelineOverride(3);
        if (pso == 0L) {
            pso = host.farTerrainPipelineOverride(com.pebbles_boon.metalrender.api.ShaderHost.PASS_OPAQUE);
        }
        float dist = 0.0f;
        float[] cb = ctx.cascadeBounds();
        if (cb != null) {
            for (float f : cb) {
                dist = Math.max(dist, f);
            }
        }
        if (pso != 0L && dist > 0.0f) {
            FarShaderNative.nFarShadowDraw(encoder, ctx.lightView(), ctx.lightProjection(), dist, pso);
        }
    }

    private void updateCoverage(int rd) {
        float reach = rd * 16.0f;
        int total = 0;
        int missing = 0;
        for (int i = 0; i < desiredOrder.size(); i++) {
            long k = desiredOrder.getLong(i);
            total++;
            if (!(live.contains(k) || liveAncestor(k) || liveChildren(k))) {
                missing++;
                if (missing > 48) {
                    break;
                }
            }
            if (missing * 20 <= total) {
                reach = (float) tileDistance(k, lastSelX, lastSelZ) + FarKeys.size(FarKeys.level(k));
            }
        }
        float c = Math.max(rd * 16.0f, Math.min(farRadius, reach));
        coverage = coverageReset ? c : Math.max(coverage, c);
        coverageReset = false;
    }

    private boolean liveChildren(long key) {
        if (FarKeys.level(key) == 0) {
            return false;
        }
        for (int i = 0; i < 4; i++) {
            if (!live.contains(FarKeys.child(key, i))) {
                return false;
            }
        }
        return true;
    }

    public boolean isRunning() {
        return running && !initializing;
    }

    public void onWorldLoad(ClientLevel lvl) {
        stop();
        level = lvl;
    }

    public void onWorldUnload() {
        stop();
        level = null;
    }

    // start
    private void start(ClientLevel lvl, MetalRenderConfig cfg) {
        looks = FarLooks.get();
        if (looks == null) {
            return;
        }
        if (nativeFailed || !NativeBridge.isLibLoaded()) {
            return;
        }
        level = lvl;
        minY = lvl.getMinY();
        int cores = Runtime.getRuntime().availableProcessors();
        int perf = NativeBridge.nGetPerfCoreCount();
        if (perf <= 0) {
            perf = Math.max(2, cores / 2);
        }
        int threads = cfg.farThreads > 0 ? cfg.farThreads : Math.max(2, perf / 2);
        baseThreads = threads;
        boostThreads = cfg.farThreads > 0 ? threads : Math.max(threads, Math.min(4, perf));
        poolBoosted = false;
        generation++;
        int gen = generation;
        pool = new ThreadPoolExecutor(threads, threads, 30, TimeUnit.SECONDS, new PriorityBlockingQueue<>(),
                r -> {
                    Thread t = new Thread(() -> {
                        setThreadQos(QOS_UTILITY);
                        r.run();
                    }, "metalrender-far");
                    t.setDaemon(true);
                    t.setPriority(Thread.MIN_PRIORITY);
                    return t;
                });
        desired.clear();
        rootsDirty = true;
        desiredOrder.clear();
        live.clear();
        liveUnder.clear();
        built.clear();
        inflight.clear();
        uploaded.clear();
        missingMask.clear();
        refreshAt.clear();
        results.clear();
        changed.clear();
        finished.clear();
        uploadQueue.clear();
        nearMask.reset();
        editDue.clear();
        radiusScale = 1.0f;
        fogReach = 0.0f;
        coverage = 0.0f;
        lastSelX = Double.NaN;
        seed = null;
        store = null;
        running = true;
        initializing = true;
        lastFlush = System.currentTimeMillis();
        boolean seedGen = cfg.farSeedGen;
        boolean blendBiomes = cfg.farBiomeBlend;
        String manual = cfg.farSeed;
        startedMem = cfg.farMemoryMb;
        startedOpts = buildOpts(cfg);
        optCompact = cfg.farCompactQuads;
        optPlane = cfg.farWaterPlane;
        roughness.clear();
        sentOpts = -1;
        long mem = (long) cfg.farMemoryMb << 20;
        long disk = (long) cfg.farDiskMb << 20;
        Path dir = storeDir(lvl);
        int nThreads = threads;
        int budget = cfg.farGpuBudgetMb;
        Thread init = new Thread(() -> {
            if (!nativeReady) {
                boolean ok = false;
                try {
                    ok = NativeBridge.nFarConfigure(budget, 96);
                } catch (Throwable t) {
                    MetalLogger.warn("far terrain native init failed: %s", t.toString());
                }
                if (!ok) {
                    nativeFailed = true;
                    MetalLogger.warn("far terrain native init failed");
                    Minecraft.getInstance().execute(() -> {
                        if (gen == generation) {
                            running = false;
                            initializing = false;
                        }
                    });
                    return;
                }
                nativeReady = true;
            }
            Thread pendingClose = closing;
            if (pendingClose != null) {
                try {
                    pendingClose.join(10000);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                }
            }
            NativeBridge.nFarClear();
            FarSeedSource sd = null;
            try {
                sd = seedGen ? FarSeedSource.forLevel(lvl, manual) : null;
            } catch (Throwable t) {
                MetalLogger.warn("far seed init failed: %s", t.toString());
            }
            if (sd != null) {
                sd.blend = blendBiomes;
            }
            FarStore st = new FarStore(dir, mem, disk, sd != null ? sd.fingerprint : 0L,
                    FarStateIds.registryFingerprint());
            FarSeedSource fsd = sd;
            Minecraft.getInstance().execute(() -> {
                if (gen != generation || !running) {
                    return;
                }
                seed = fsd;
                store = st;
                initializing = false;
                MetalLogger.info("far terrain started: %d chunks, quality %d, %d threads, seed %s", farChunks,
                        quality, nThreads, fsd != null ? "on" : "off");
                ingestLoaded(lvl, gen);
            });
        }, "metalrender-far-init");
        init.setDaemon(true);
        init.setPriority(Thread.MIN_PRIORITY);
        init.start();
    }

    private Path storeDir(ClientLevel lvl) {
        Minecraft mc = Minecraft.getInstance();
        String world = "unknown";
        IntegratedServer server = mc.getSingleplayerServer();
        if (server != null) {
            try {
                Path root = server.getWorldPath(LevelResource.ROOT).toAbsolutePath().normalize();
                world = "sp_" + root.getFileName();
                try {
                    long created = java.nio.file.Files.readAttributes(root,
                            java.nio.file.attribute.BasicFileAttributes.class).creationTime().toMillis();
                    world += "_" + Long.toHexString(created);
                } catch (java.io.IOException ignored) {
                }
            } catch (RuntimeException ignored) {
            }
        } else if (mc.getCurrentServer() != null) {
            world = "mp_" + mc.getCurrentServer().ip;
        }
        world = world.replaceAll("[^A-Za-z0-9._-]", "_");
        String dim = lvl.dimension().identifier().toString().replaceAll("[^A-Za-z0-9._-]", "_");
        return FabricLoader.getInstance().getGameDir().resolve("metalrender").resolve("far").resolve(world)
                .resolve(dim);
    }

    public void stop() {
        if (!running) {
            return;
        }
        running = false;
        generation++;
        ThreadPoolExecutor p = pool;
        pool = null;
        FarStore s = store;
        store = null;
        initializing = false;
        if (p != null || s != null) {
            Thread closer = new Thread(() -> {
                if (p != null) {
                    p.shutdownNow();
                    try {
                        p.awaitTermination(5, TimeUnit.SECONDS);
                    } catch (InterruptedException ignored) {
                        Thread.currentThread().interrupt();
                    }
                }
                if (s != null) {
                    try {
                        s.flush();
                    } catch (RuntimeException e) {
                        MetalLogger.warn("far flush failed: %s", e.toString());
                    }
                }
            }, "metalrender-far-close");
            closer.setDaemon(false);
            closing = closer;
            closer.start();
        }
        if (nativeReady) {
            NativeBridge.nFarClear();
        }
        desired.clear();
        rootsDirty = true;
        live.clear();
        liveUnder.clear();
        built.clear();
        inflight.clear();
        uploaded.clear();
        uploadQueue.clear();
        nearMask.reset();
    }

    private void ingestLoaded(ClientLevel lvl, int gen) {
        Minecraft mc = Minecraft.getInstance();
        if (mc.player == null) {
            return;
        }
        int rd = mc.options.getEffectiveRenderDistance();
        int pcx = mc.player.chunkPosition().x();
        int pcz = mc.player.chunkPosition().z();
        for (int dz = -rd - 1; dz <= rd + 1; dz++) {
            for (int dx = -rd - 1; dx <= rd + 1; dx++) {
                LevelChunk c = lvl.getChunkSource().getChunkNow(pcx + dx, pcz + dz);
                if (c != null) {
                    submitIngest(c, gen);
                }
            }
        }
    }

    public void onChunkLoaded(LevelChunk chunk) {
        if (!running || chunk == null) {
            return;
        }
        long ck = ((long) chunk.getPos().x() << 32) | (chunk.getPos().z() & 0xFFFFFFFFL);
        editDue.putIfAbsent(ck, System.currentTimeMillis() + 3000);
    }

    public void onBlockChanged(int blockX, int blockZ) {
        if (!running || level == null) {
            return;
        }
        long ck = ((long) (blockX >> 4) << 32) | ((blockZ >> 4) & 0xFFFFFFFFL);
        editDue.putIfAbsent(ck, System.currentTimeMillis() + 400);
    }

    private static void setThreadQos(int qosClass) {
        if (qosUnavailable || !NativeBridge.isLibLoaded()) {
            return;
        }
        try {
            NativeBridge.nSetThreadQos(qosClass);
        } catch (UnsatisfiedLinkError e) {
            qosUnavailable = true;
        }
    }

    public void onLightChanged(int sectionX, int sectionZ) {
        if (!running || level == null) {
            return;
        }
        long ck = ((long) sectionX << 32) | (sectionZ & 0xFFFFFFFFL);
        editDue.putIfAbsent(ck, System.currentTimeMillis() + 1500);
    }

    private void drainEdits() {
        if (editDue.isEmpty() || level == null) {
            return;
        }
        long now = System.currentTimeMillis();
        var it = editDue.entrySet().iterator();
        int n = 0;
        while (it.hasNext() && n < 16) {
            var e = it.next();
            if (e.getValue() > now) {
                continue;
            }
            it.remove();
            long ck = e.getKey();
            LevelChunk c = level.getChunkSource().getChunkNow((int) (ck >> 32), (int) ck);
            if (c != null) {
                submitIngest(c, generation);
                n++;
            }
        }
    }

    private void submitIngest(LevelChunk chunk, int gen) {
        ThreadPoolExecutor p = pool;
        ClientLevel lvl = level;
        FarLooks lk = looks;
        FarStore st = store;
        if (p == null || lvl == null || lk == null || st == null) {
            return;
        }
        ingestQueued.incrementAndGet();
        p.execute(new Job(-1.0) {
            @Override
            public void run() {
                ingestQueued.decrementAndGet();
                if (gen != generation) {
                    return;
                }
                try {
                    ingest(chunk, lvl, lk, st);
                } catch (Throwable t) {
                    MetalLogger.warn("far ingest failed: %s", t.toString());
                }
            }
        });
    }

    private void ingest(LevelChunk chunk, ClientLevel lvl, FarLooks lk, FarStore st) {
        int[][] cols = FarIngest.ingest(chunk, lvl, lk);
        int bx0 = chunk.getPos().getMinBlockX();
        int bz0 = chunk.getPos().getMinBlockZ();
        long k0 = FarKeys.containing(0, bx0, bz0);
        FarTileData t0 = st.get(k0, true);
        int lx0 = bx0 - FarKeys.originX(k0);
        int lz0 = bz0 - FarKeys.originZ(k0);
        for (int z = 0; z < 16; z++) {
            for (int x = 0; x < 16; x++) {
                t0.set((lz0 + z) * 32 + lx0 + x, cols[z * 16 + x], FarTileData.REAL);
            }
        }
        st.markDirty(t0);
        noteChanged(k0, lx0 == 0, lx0 + 16 == 32, lz0 == 0, lz0 + 16 == 32);
        for (int lv = 1; lv <= FarKeys.MAX_LEVEL; lv++) {
            int w = 1 << lv;
            int gx0 = Math.floorDiv(bx0, w);
            int gx1 = Math.floorDiv(bx0 + 15, w);
            int gz0 = Math.floorDiv(bz0, w);
            int gz1 = Math.floorDiv(bz0 + 15, w);
            for (int gz = gz0; gz <= gz1; gz++) {
                for (int gx = gx0; gx <= gx1; gx++) {
                    long pk = FarKeys.containing(lv, gx * w, gz * w);
                    FarTileData pt = st.get(pk, true);
                    int[][] kids = new int[4][];
                    boolean anyReal = false;
                    boolean allPresent = true;
                    for (int i = 0; i < 4; i++) {
                        int cgx = gx * 2 + (i & 1);
                        int cgz = gz * 2 + (i >> 1);
                        int cw = w >> 1;
                        long ck = FarKeys.containing(lv - 1, cgx * cw, cgz * cw);
                        FarTileData ct = st.get(ck, false);
                        if (ct == null) {
                            allPresent = false;
                            break;
                        }
                        int cix = cgx - FarKeys.tx(ck) * 32;
                        int ciz = cgz - FarKeys.tz(ck) * 32;
                        int idx = ciz * 32 + cix;
                        byte kind = ct.kind(idx);
                        kids[i] = ct.column(idx);
                        anyReal |= kind == FarTileData.REAL;
                        if (kind == FarTileData.MISSING) {
                            allPresent = false;
                            break;
                        }
                    }
                    if (!allPresent) {
                        continue;
                    }
                    int pix = gx - FarKeys.tx(pk) * 32;
                    int piz = gz - FarKeys.tz(pk) * 32;
                    pt.set(piz * 32 + pix, FarDownsample.merge(kids[0], kids[1], kids[2], kids[3],
                            FarKeys.vshift(lv) - FarKeys.vshift(lv - 1)),
                            anyReal ? FarTileData.REAL : FarTileData.SEED);
                    st.markDirty(pt);
                    noteChanged(pk, pix == 0, pix == 31, piz == 0, piz == 31);
                }
            }
        }
    }

    private void noteChanged(long key, boolean west, boolean east, boolean north, boolean south) {
        changed.add(key);
        if (west) {
            changed.add(FarKeys.neighbor(key, -1, 0));
        }
        if (east) {
            changed.add(FarKeys.neighbor(key, 1, 0));
        }
        if (north) {
            changed.add(FarKeys.neighbor(key, 0, -1));
        }
        if (south) {
            changed.add(FarKeys.neighbor(key, 0, 1));
        }
    }

    public void setView(float m11, float m00, int screenHeight, float lookX, float lookZ) {
        if (m11 > 0.0f && screenHeight > 0) {
            float raw = m11 * screenHeight * 0.5f;
            if (raw > pixelScale * 1.5f || raw < pixelScale / 1.5f) {
                if (++pixelVotes >= 2) {
                    pixelScale = raw;
                    pixelVotes = 0;
                    zoomedView = m11 > 3.0f;
                    if (!zoomedView) {
                        basePixelScale = raw;
                    }
                }
            } else {
                pixelVotes = 0;
            }
        }
        float len = (float) Math.sqrt(lookX * lookX + lookZ * lookZ);
        if (len > 1e-4f) {
            viewX = lookX / len;
            viewZ = lookZ / len;
        }
        if (m00 > 0.0f) {
            double half = Math.min(Math.PI, Math.atan(1.0 / m00) * 1.25 + 0.03);
            viewCos = half >= Math.PI ? -1.0f : (float) Math.cos(half);
            viewSin = (float) Math.sqrt(Math.max(0.0, 1.0 - (double) viewCos * viewCos));
        }
    }

    // frame
    public void frame(double camX, double camY, double camZ) {
        MetalRenderConfig cfg = MetalRenderClient.getConfig();
        Minecraft mc = Minecraft.getInstance();
        if (cfg == null || mc.level == null || mc.player == null) {
            return;
        }
        long nowMs = System.currentTimeMillis();
        if (cfg.farDistanceChunks != pendingFar || cfg.farQuality != pendingQuality) {
            pendingFar = cfg.farDistanceChunks;
            pendingQuality = cfg.farQuality;
            pendingSince = nowMs;
        }
        boolean settled = mc.gui.screen() == null && nowMs - pendingSince > 400;
        int wantFar = settled ? pendingFar : (running ? farChunks : 0);
        int wantQuality = settled ? pendingQuality : (running ? quality : pendingQuality);
        if (!settled && !running) {
            return;
        }
        if (wantFar <= 0 || !ChunkMesher.tiersActive()) {
            if (running) {
                stop();
            }
            farChunks = 0;
            return;
        }
        boolean memChanged = settled && running && (cfg.farMemoryMb != startedMem || buildOpts(cfg) != startedOpts);
        if (!running || mc.level != level || wantQuality != quality || memChanged) {
            farChunks = wantFar;
            quality = wantQuality;
            start(mc.level, cfg);
            if (!running) {
                return;
            }
        }
        if (wantFar != farChunks) {
            farChunks = wantFar;
            lastSelX = Double.NaN;
        }
        if (initializing || store == null) {
            return;
        }
        int opts = (cfg.farFlatColor ? 1 : 0) | (cfg.farHiZ ? 16 : 0) | (cfg.farLodFade ? 32 : 0)
                | (cfg.leafCullingMode == 0 ? 64 : 0);
        FarSeedSource seaSrc = seed;
        int seaLevel = seaSrc != null ? seaSrc.seaLevel : 63;
        opts |= ((seaLevel + 512) & 0xFFF) << 8;
        if (opts != sentOpts) {
            sentOpts = opts;
            NativeBridge.nFarSetOptions(opts);
        }
        if (cfg.farRoughLod != roughLod) {
            roughLod = cfg.farRoughLod;
            lastSelX = Double.NaN;
        }
        frame++;
        long frameNow = System.nanoTime();
        if (lastFrameNs != 0L) {
            float dt = Math.min(100.0f, (frameNow - lastFrameNs) / 1.0e6f);
            frameMsAvg = frameMsAvg * 0.95f + dt * 0.05f;
        }
        lastFrameNs = frameNow;
        if (radiusScale < 1.0f && frame % 900 == 0) {
            radiusScale = Math.min(1.0f, radiusScale * 1.05f);
            lastSelX = Double.NaN;
        }
        int rd = mc.options.getEffectiveRenderDistance();
        farRadius = (rd + farChunks) * 16.0f * radiusScale;
        store.focus((int) camX, (int) camZ);
        if (looks.takeDirty()) {
            int[] n = new int[1];
            var buf = looks.snapshot(n);
            NativeBridge.nFarSetLooks(buf, n[0]);
        }
        long maskNow = System.nanoTime();
        if (rd != lastMaskRd || maskNow - lastMaskNs >= NEAR_MASK_INTERVAL_NS) {
            lastMaskNs = maskNow;
            lastMaskRd = rd;
            nearMask.update(mc.level, rd, camX, camZ, farRadius);
        }
        drainEdits();
        drainChanged();
        drainFinished();
        int polled = NativeBridge.nFarPollBuilt(pollScratch);
        for (int i = 0; i < polled; i++) {
            uploaded.remove(pollScratch[i]);
            if (desired.contains(pollScratch[i]) || live.contains(pollScratch[i])
                    || scaffold.contains(pollScratch[i]) || ahead.contains(pollScratch[i])) {
                built.add(pollScratch[i]);
                swapDirty = true;
            }
        }
        if (!zoomedView) {
            zoomTarget = NO_TARGET;
        } else if (frame % 4 == 0) {
            zoomTarget = findTarget(mc, camX, camY, camZ);
        }
        double dx = camX - lastSelX;
        double dz = camZ - lastSelZ;
        boolean zoomed = lastPixelScale > 0.0f && pixelScale != lastPixelScale;
        boolean retarget = zoomTarget != lastSelTarget && (zoomTarget == NO_TARGET || lastSelTarget == NO_TARGET
                || Math.abs((int) (zoomTarget >> 32) - (int) (lastSelTarget >> 32)) > zoomReach * 0.25
                || Math.abs((int) zoomTarget - (int) lastSelTarget) > zoomReach * 0.25);
        boolean turned = viewX * lastViewX
                + viewZ * lastViewZ < (zoomedView ? Math.max(0.85f, viewCos + (1.0f - viewCos) * 0.6f) : 0.85f);
        boolean selectDue = Double.isNaN(lastSelX) || rd != lastSelRd || zoomed
                || ((dx * dx + dz * dz > 16 * 16 || turned || retarget || ((int) Math.floor(camX) >> 4) != lastSelChunkX
                        || ((int) Math.floor(camZ) >> 4) != lastSelChunkZ)
                        && (System.nanoTime() - lastSelectNs >= 80_000_000L || dx * dx + dz * dz > 48 * 48))
                || frame % 600 == 0;
        if (selectDue) {
            lastSelectNs = System.nanoTime();
            lastSelChunkX = (int) Math.floor(camX) >> 4;
            lastSelChunkZ = (int) Math.floor(camZ) >> 4;
            coverageReset = coverageReset || zoomed || rd != lastSelRd || Double.isNaN(lastSelX)
                    || dx * dx + dz * dz > 32 * 32;
            lastPixelScale = pixelScale;
            lastViewX = viewX;
            lastViewZ = viewZ;
            lastSelTarget = zoomTarget;
            select(camX, camZ, rd);
            lastSelX = camX;
            lastSelZ = camZ;
            lastSelRd = rd;
        }
        long nowNs = System.nanoTime();
        if (zoomedView) {
            zoomHoldUntil = nowMs + ZOOM_HOLD_MS;
        }
        if ((swapDirty && nowNs - lastSwapNs >= (zoomedView ? 8_000_000L : 33_000_000L)) || nowNs - lastSwapNs >= 500_000_000L) {
            swapDirty = false;
            lastSwapNs = nowNs;
            swap();
            if (!Double.isNaN(lastSelX) && nowNs - lastCoverageNs >= 250_000_000L) {
                lastCoverageNs = nowNs;
                updateCoverage(rd);
            }
        }
        if (frame % 120 == 0) {
            reconcile();
        }
        if (frame % 600 == 0) {
            thermal = NativeBridge.nGetThermalState();
        }
        if (frame % 30 == 0) {
            tunePool();
        }
        float fr = fogReach;
        if (fr <= 0.0f) {
            fr = coverage <= 0.0f ? rd * 16.0f : coverage;
            fogShrinkFrames = 0;
        } else if (coverage < fr * 0.97f) {
            if (++fogShrinkFrames > 180) {
                fr = Math.max(coverage, fr - Math.max(1.0f, fr * 0.004f));
            }
        } else if (coverage <= fr) {
            fogShrinkFrames = 0;
        } else {
            fogShrinkFrames = 0;
            fr = Math.min(coverage, fr + Math.max(2.0f, fr * 0.01f));
        }
        fogReach = fr;
        if (zoomedView || coverage < farRadius || nowNs - lastRequestNs >= REQUEST_INTERVAL_NS) {
            lastRequestNs = nowNs;
            request(camX, camZ);
        }
        upload();
        if (frame % 600 == 300) {
            diagnose(camX, camZ);
        }
        long now = System.currentTimeMillis();
        if (now - lastFlush > 15000) {
            lastFlush = now;
            FarStore st = store;
            if (st != null && flushing.compareAndSet(false, true)) {
                flusher.execute(() -> {
                    try {
                        st.flush();
                    } catch (RuntimeException e) {
                        MetalLogger.warn("far flush failed: %s", e.toString());
                    } finally {
                        flushing.set(false);
                    }
                });
            }
        }
    }

    private void tunePool() {
        ThreadPoolExecutor p = pool;
        if (p == null || boostThreads <= baseThreads) {
            return;
        }
        com.pebbles_boon.metalrender.render.MetalWorldRenderer wr = com.pebbles_boon.metalrender.render.MetalWorldRenderer
                .getInstance();
        ChunkMesher mesher = wr != null ? wr.getChunkMesher() : null;
        boolean nearBusy = mesher != null && mesher.getPendingCount() >= 16;
        boolean loading = (coverage < farRadius * 0.99f && !nearBusy && thermal < 1) || zoomedView;
        if (loading && !poolBoosted) {
            p.setMaximumPoolSize(boostThreads);
            p.setCorePoolSize(boostThreads);
            poolBoosted = true;
        } else if (!loading && poolBoosted && (nearBusy || inflight.size() < baseThreads)
                && System.currentTimeMillis() >= zoomHoldUntil) {
            p.setCorePoolSize(baseThreads);
            p.setMaximumPoolSize(baseThreads);
            poolBoosted = false;
        }
    }

    private void liveAdd(long k) {
        // READ AGENTS.MD BEFORE EDITING THIS FILE - it saves you a lot of tokens!
        if (!live.add(k)) {
            return;
        }
        for (int lv = FarKeys.level(k) + 1; lv <= FarKeys.MAX_LEVEL; lv++) {
            long a = FarKeys.ancestorAt(k, lv);
            LongOpenHashSet l = liveUnder.get(a);
            if (l == null) {
                l = new LongOpenHashSet(4);
                liveUnder.put(a, l);
            }
            l.add(k);
        }
    }

    private void liveRemove(long k) {
        if (!live.remove(k)) {
            return;
        }
        for (int lv = FarKeys.level(k) + 1; lv <= FarKeys.MAX_LEVEL; lv++) {
            long a = FarKeys.ancestorAt(k, lv);
            LongOpenHashSet l = liveUnder.get(a);
            if (l != null) {
                l.remove(k);
                if (l.isEmpty()) {
                    liveUnder.remove(a);
                }
            }
        }
    }

    private String lastDiag = "";

    private void diagnose(double cx, double cz) {
        int[] want = new int[FarKeys.MAX_LEVEL + 1];
        int[] shown = new int[FarKeys.MAX_LEVEL + 1];
        LongOpenHashSet liveAnc = new LongOpenHashSet();
        double reach = 0.0;
        var lit = live.iterator();
        while (lit.hasNext()) {
            long k = lit.nextLong();
            reach = Math.max(reach, farthestCorner(k, cx, cz));
            for (int lv = FarKeys.level(k) + 1; lv <= FarKeys.MAX_LEVEL; lv++) {
                if (!liveAnc.add(FarKeys.ancestorAt(k, lv))) {
                    break;
                }
            }
        }
        int stuckBuilt = 0;
        int stuckUploaded = 0;
        int stuckInflight = 0;
        int stuckNone = 0;
        double wantedArea = 0.0;
        double coveredArea = 0.0;
        double wantedReach = 0.0;
        var dit = desired.iterator();
        while (dit.hasNext()) {
            long k = dit.nextLong();
            int lv = FarKeys.level(k);
            double area = (double) FarKeys.size(lv) * FarKeys.size(lv);
            want[lv]++;
            wantedArea += area;
            wantedReach = Math.max(wantedReach, tileDistance(k, cx, cz));
            if (live.contains(k) || liveAnc.contains(k) || liveAncestor(k)) {
                shown[lv]++;
                coveredArea += area;
            } else if (built.contains(k)) {
                stuckBuilt++;
            } else if (uploaded.contains(k)) {
                stuckUploaded++;
            } else if (inflight.contains(k)) {
                stuckInflight++;
            } else {
                stuckNone++;
            }
        }
        StringBuilder sb = new StringBuilder();
        for (int lv = 0; lv <= FarKeys.MAX_LEVEL; lv++) {
            if (want[lv] > 0) {
                sb.append(String.format(" L%d=%d/%d", lv, shown[lv], want[lv]));
            }
        }
        String text = String.format(
                "far coverage: radius %.0f (scale %.2f), %.1f%% of wanted area shown, nearest edge of farthest wanted tile %.0f, farthest shown corner %.0f, missing: built %d uploaded %d inflight %d idle %d,%s",
                farRadius, radiusScale, wantedArea > 0.0 ? coveredArea * 100.0 / wantedArea : 100.0, wantedReach,
                reach, stuckBuilt, stuckUploaded, stuckInflight, stuckNone, sb);
        long[] fs = stats();
        text += String.format(" | far gpu: live %d drawn %d, %.2fM quads drawn of %.2fM live, cull %d us", fs[0], fs[8],
                fs[9] / 1.0e6, fs[2] / 1.0e6, fs[10]);
        text += String.format(" | live quads by level M: L0 %.2f L1 %.2f L2 %.2f L3 %.2f L4 %.2f L5 %.2f L6 %.2f",
                fs[12] / 1.0e6, fs[13] / 1.0e6, fs[14] / 1.0e6, fs[15] / 1.0e6, fs[16] / 1.0e6, fs[17] / 1.0e6,
                fs[18] / 1.0e6);
        if (!text.equals(lastDiag)) {
            lastDiag = text;
            MetalLogger.info("%s", text);
        }
    }

    private void reconcile() {
        int n = NativeBridge.nFarLiveKeys(liveScratch);
        LongOpenHashSet nativeLive = new LongOpenHashSet(n * 2);
        int blank = 0;
        int fading = 0;
        for (int i = 0; i < n; i++) {
            long key = liveScratch[i * 2];
            long meta = liveScratch[i * 2 + 1];
            if ((meta >>> 40) != 0L) {
                fading++;
                continue;
            }
            if ((meta & 0xFFFFFFFFL) == 0L) {
                blank++;
                continue;
            }
            nativeLive.add(key);
        }
        LongArrayList lost = new LongArrayList();
        var it = live.iterator();
        while (it.hasNext()) {
            long k = it.nextLong();
            if (!nativeLive.contains(k)) {
                lost.add(k);
            }
        }
        if (lost.isEmpty() && blank == 0) {
            return;
        }
        MetalLogger.info("far desync: java live %d, native drawable %d, native blank %d, lost %d, fading %d",
                live.size(),
                nativeLive.size(), blank, lost.size(), fading);
        for (long k : lost) {
            liveRemove(k);
            built.remove(k);
            uploaded.remove(k);
            inflight.remove(k);
            uncoveredSince.remove(k);
        }
        if (!lost.isEmpty()) {
            swapDirty = true;
        }
    }

    private void drainChanged() {
        long now = System.currentTimeMillis();
        Long k;
        int guard = 0;
        while ((k = changed.poll()) != null && guard++ < 20000) {
            long key = k;
            if (desired.contains(key) || live.contains(key)) {
                if (!refreshAt.containsKey(key)) {
                    refreshAt.put(key, now + Math.min(20000L, 800L << FarKeys.level(key)));
                }
            }
        }
        guard = 0;
        while ((k = seeded.poll()) != null && guard++ < 20000) {
            long key = k;
            if (missingMask.get(key) != 0 && (desired.contains(key) || live.contains(key))
                    && !refreshAt.containsKey(key)) {
                refreshAt.put(key, now + 1500);
            }
        }
    }

    private void drainFinished() {
        Long k;
        while ((k = finished.poll()) != null) {
            inflight.remove((long) k);
        }
    }

    // select
    private void select(double cx, double cz, int rd) {
        selRd = rd;
        var zc = MetalRenderClient.getConfig();
        zoomK = zc != null && zc.farZoomSaver ? 1.0 : 2.0;
        zoomCap = zc != null && zc.farZoomSaver ? ZOOM_CAP : ZOOM_CAP_FULL;
        LongOpenHashSet next = selNext;
        next.clear();
        ahead.clear();
        underCache.clear();
        int top = FarKeys.MAX_LEVEL;
        int s = FarKeys.size(top);
        float r = farRadius;
        int tx0 = (int) Math.floor((cx - r) / s);
        int tx1 = (int) Math.floor((cx + r) / s);
        int tz0 = (int) Math.floor((cz - r) / s);
        int tz1 = (int) Math.floor((cz + r) / s);
        for (int tz = tz0; tz <= tz1; tz++) {
            for (int tx = tx0; tx <= tx1; tx++) {
                visit(FarKeys.key(top, tx, tz), cx, cz, r, next);
            }
        }
        desired.clear();
        desired.addAll(next);
        desiredOrder.clear();
        swapDirty = true;
        rootsDirty = true;
        desiredAnc.clear();
        var dit = desired.iterator();
        while (dit.hasNext()) {
            long k = dit.nextLong();
            for (int lv = FarKeys.level(k) + 1; lv <= FarKeys.MAX_LEVEL; lv++) {
                if (!desiredAnc.add(FarKeys.ancestorAt(k, lv))) {
                    break;
                }
            }
        }
        scaffold.removeIf(k -> !desiredAnc.contains(k));
        orderDirty = true;
        uncoveredSince.keySet().removeIf(k -> !desired.contains(k));
        long[] keys = next.toLongArray();
        long[] order = new long[keys.length];
        for (int i = 0; i < keys.length; i++) {
            order[i] = ((long) Float.floatToIntBits(priority(keys[i], cx, cz)) << 32) | i;
        }
        java.util.Arrays.sort(order);
        desiredOrder.ensureCapacity(keys.length);
        for (long o : order) {
            desiredOrder.add(keys[(int) o]);
        }
        requestCursor = 0;
        LongArrayList stale = new LongArrayList();
        var bit = built.iterator();
        while (bit.hasNext()) {
            long k = bit.nextLong();
            if (!desired.contains(k) && !live.contains(k) && !scaffold.contains(k) && !ahead.contains(k)) {
                stale.add(k);
                bit.remove();
            }
        }
        var uit = uploaded.iterator();
        while (uit.hasNext()) {
            long k = uit.nextLong();
            if (!desired.contains(k) && !live.contains(k) && !scaffold.contains(k) && !ahead.contains(k)) {
                stale.add(k);
                uit.remove();
            }
        }
        if (!stale.isEmpty()) {
            long[] h = stale.toLongArray();
            NativeBridge.nFarCommit(new long[0], 0, h, h.length);
        }
    }

    private float priority(long key, double cx, double cz) {
        int sz = FarKeys.size(FarKeys.level(key));
        double d = (tileDistance(key, cx, cz) + sz * 0.25) / (1.0 + 0.3 * FarKeys.level(key));
        double mx = FarKeys.originX(key) + sz * 0.5 - cx;
        double mz = FarKeys.originZ(key) + sz * 0.5 - cz;
        double ml = Math.sqrt(mx * mx + mz * mz);
        long t = zoomTarget;
        double hd = t == NO_TARGET ? d : Math.hypot(mx + cx - (int) (t >> 32), mz + cz - (int) t);
        if (zoomedView
                && (inTarget(key) || (FarKeys.level(key) < FarKeys.MAX_LEVEL && inTarget(FarKeys.parent(key))))) {
            return (float) (hd * 1e-6);
        }
        if (zoomedView && FarKeys.level(key) <= 1 && inSpot(key, cx, cz)) {
            return (float) ((hd + sz) * 0.0005);
        }
        if (!live.contains(key) && liveUnder.containsKey(key)) {
            return (float) (d * 0.05);
        }
        if (ml > sz) {
            if (aimed(mx, mz, ml, sz)) {
                d = zoomedView ? d * 0.02 : d * 0.5;
            } else {
                d = d * 3.0 + 256.0;
            }
        }
        return (float) d;
    }

    private boolean inTarget(long key) {
        long t = zoomTarget;
        if (t == NO_TARGET) {
            return false;
        }
        double r = zoomReach;
        int hx = (int) (t >> 32);
        int hz = (int) t;
        int x0 = FarKeys.originX(key);
        int z0 = FarKeys.originZ(key);
        int s = FarKeys.size(FarKeys.level(key));
        return x0 < hx + r && x0 + s > hx - r && z0 < hz + r && z0 + s > hz - r;
    }

    private long findTarget(Minecraft mc, double camX, double camY, double camZ) {
        FarStore s = store;
        var ent = mc.getCameraEntity();
        if (s == null || ent == null) {
            return NO_TARGET;
        }
        var look = mc.gameRenderer.mainCamera().forwardVector();
        double prev = 0.0;
        double t = 2.0;
        double limit = Math.max(64.0, farRadius);
        while (t < limit) {
            double x = camX + look.x() * t;
            double z = camZ + look.z() * t;
            if (camY + look.y() * t <= surfaceAt(s, (int) Math.floor(x), (int) Math.floor(z))) {
                double lo = prev;
                double hi = t;
                for (int i = 0; i < 8; i++) {
                    double m = (lo + hi) * 0.5;
                    if (camY + look.y() * m <= surfaceAt(s, (int) Math.floor(camX + look.x() * m),
                            (int) Math.floor(camZ + look.z() * m))) {
                        hi = m;
                    } else {
                        lo = m;
                    }
                }
                int hx = (int) Math.floor(camX + look.x() * hi) & ~15;
                int hz = (int) Math.floor(camZ + look.z() * hi) & ~15;
                zoomDist = hi;
                zoomReach = Math.max(24.0, Math.min(256.0, hi * viewSin / Math.max(0.05, viewCos)));
                return ((long) hx << 32) | (hz & 0xFFFFFFFFL);
            }
            prev = t;
            t += Math.max(2.0, t * 0.005);
        }
        return NO_TARGET;
    }

    private int surfaceAt(FarStore s, int x, int z) {
        for (int lv = 0; lv <= FarKeys.MAX_LEVEL; lv++) {
            FarTileData td = s.peek(FarKeys.containing(lv, x, z));
            if (td == null) {
                continue;
            }
            int idx = ((z - FarKeys.originZ(td.key)) >> lv) * FarTileData.N + ((x - FarKeys.originX(td.key)) >> lv);
            if (td.kind(idx) == FarTileData.MISSING) {
                continue;
            }
            int[] col = td.column(idx);
            int top = Integer.MIN_VALUE;
            for (int k = 0; k + 2 < col.length; k += 3) {
                top = Math.max(top, FarTileData.y0(col[k]) + FarTileData.len(col[k]));
            }
            return top == Integer.MIN_VALUE ? Integer.MIN_VALUE : top * FarKeys.vunit(lv) + minY;
        }
        return Integer.MIN_VALUE;
    }

    private boolean inSpot(long key, double cx, double cz) {
        int sz = FarKeys.size(FarKeys.level(key));
        double mx = FarKeys.originX(key) + sz * 0.5 - cx;
        double mz = FarKeys.originZ(key) + sz * 0.5 - cz;
        double along = mx * viewX + mz * viewZ;
        double ml = Math.sqrt(mx * mx + mz * mz);
        double depth = zoomTarget == NO_TARGET ? farRadius : zoomDist + 2.0 * zoomReach;
        if (along < -sz || along - sz * 0.71 > depth) {
            return false;
        }
        return ml <= sz || aimed(mx, mz, ml, sz);
    }

    private boolean aimed(double mx, double mz, double ml, int sz) {
        double reach = sz * 0.75;
        double hyp = Math.sqrt(ml * ml + reach * reach);
        double cr = ml / hyp;
        double sr = reach / hyp;
        if (viewCos <= -cr) {
            return true;
        }
        return (mx * viewX + mz * viewZ) / ml >= viewCos * cr - viewSin * sr;
    }

    private static double tileDistance(long key, double cx, double cz) {
        int s = FarKeys.size(FarKeys.level(key));
        double x0 = FarKeys.originX(key);
        double z0 = FarKeys.originZ(key);
        double nx = Math.max(x0, Math.min(cx, x0 + s));
        double nz = Math.max(z0, Math.min(cz, z0 + s));
        double ddx = nx - cx;
        double ddz = nz - cz;
        return Math.sqrt(ddx * ddx + ddz * ddz);
    }

    private static double farthestCorner(long key, double cx, double cz) {
        int sz = FarKeys.size(FarKeys.level(key));
        double x0 = FarKeys.originX(key) - cx;
        double z0 = FarKeys.originZ(key) - cz;
        double fx = Math.max(Math.abs(x0), Math.abs(x0 + sz));
        double fz = Math.max(Math.abs(z0), Math.abs(z0 + sz));
        return Math.sqrt(fx * fx + fz * fz);
    }

    private boolean underNear(long key) {
        int sz = FarKeys.size(FarKeys.level(key));
        int c0x = FarKeys.originX(key) >> 4;
        int c0z = FarKeys.originZ(key) >> 4;
        int n = Math.max(1, sz >> 4);
        if (n > 8) {
            return false;
        }
        for (int z = 0; z < n; z++) {
            for (int x = 0; x < n; x++) {
                if (!nearMask.owns(c0x + x, c0z + z)) {
                    return false;
                }
            }
        }
        return true;
    }

    private static int buildOpts(MetalRenderConfig cfg) {
        return (cfg.farCompactQuads ? 1 : 0) | (cfg.farWaterPlane ? 2 : 0) | (cfg.farBiomeBlend ? 8 : 0);
    }

    private double roughFactor(long key) {
        if (!roughLod) {
            return 1.0;
        }
        int lv = FarKeys.level(key);
        for (int l = lv; l <= FarKeys.MAX_LEVEL; l++) {
            long k = l == lv ? key : FarKeys.ancestorAt(key, l);
            if (roughness.containsKey(k)) {
                int r = roughness.get(k);
                if (r <= 2) {
                    return 0.6;
                }
                if (r >= 48) {
                    return 1.35;
                }
                return 1.0;
            }
        }
        return 1.0;
    }

    private void visit(long key, double cx, double cz, float r, LongOpenHashSet out) {
        double d = tileDistance(key, cx, cz);
        if (d > r) {
            return;
        }
        if (FarKeys.level(key) <= 2 && selRd > 4 && farthestCorner(key, cx, cz) < (selRd - 3) * 16.0
                && underNear(key) && !live.contains(key)) {
            return;
        }
        int lv = FarKeys.level(key);
        if (lv > 0 && zoomedView && inTarget(key)) {
            for (int i = 0; i < 4; i++) {
                visit(FarKeys.child(key, i), cx, cz, r, out);
            }
            return;
        }
        if (lv > 0) {
            double scale = Math.min((double) quality, 2.0 * basePixelScale);
            if (zoomedView && inSpot(key, cx, cz)) {
                scale = Math.max(scale, Math.min(zoomK * pixelScale, zoomCap));
            }
            boolean wasSplit = !desired.contains(key);
            double t = scale * LADDER[lv] * (wasSplit ? 1.08 : 0.92) * roughFactor(key);
            double dm = lv > 1 ? Math.max(0.0, d - Math.max(0, selRd - 1) * 16.0) : d;
            if (dm < t) {
                for (int i = 0; i < 4; i++) {
                    visit(FarKeys.child(key, i), cx, cz, r, out);
                }
                return;
            }
            if (dm < t * 1.3) {
                for (int i = 0; i < 4; i++) {
                    long c = FarKeys.child(key, i);
                    if (!underNear(c)) {
                        ahead.add(c);
                    }
                }
            }
        }
        out.add(key);
    }

    private final LongOpenHashSet swapHandled = new LongOpenHashSet();
    private final LongArrayList swapLive = new LongArrayList();
    private final LongOpenHashSet selNext = new LongOpenHashSet();
    private final LongOpenHashSet ahead = new LongOpenHashSet();
    private volatile int thermal;
    private final it.unimi.dsi.fastutil.longs.Long2ObjectOpenHashMap<LongArrayList> underCache = new it.unimi.dsi.fastutil.longs.Long2ObjectOpenHashMap<>();

    private void swap() {
        LongArrayList show = new LongArrayList();
        LongArrayList hide = new LongArrayList();
        LongOpenHashSet handled = swapHandled;
        handled.clear();
        LongArrayList liveList = swapLive;
        liveList.clear();
        liveList.addAll(live);
        for (int li = 0; li < liveList.size(); li++) {
            long v = liveList.getLong(li);
            if (desired.contains(v) || handled.contains(v)) {
                continue;
            }
            long ancestor = -1;
            for (int lv = FarKeys.level(v) + 1; lv <= FarKeys.MAX_LEVEL; lv++) {
                long a = FarKeys.ancestorAt(v, lv);
                if (desired.contains(a)) {
                    ancestor = a;
                    break;
                }
            }
            if (ancestor != -1) {
                if (!zoomedView && System.currentTimeMillis() < zoomHoldUntil) {
                    continue;
                }
                if (built.contains(ancestor) || live.contains(ancestor)) {
                    if (!live.contains(ancestor) && !handled.contains(ancestor)) {
                        show.add(ancestor);
                        handled.add(ancestor);
                    }
                    LongOpenHashSet under = liveUnder.get(ancestor);
                    if (under != null) {
                        var uit = under.iterator();
                        while (uit.hasNext()) {
                            long o = uit.nextLong();
                            if (!handled.contains(o)) {
                                hide.add(o);
                                handled.add(o);
                            }
                        }
                    }
                }
                continue;
            }
            if (!desiredAnc.contains(v)) {
                hide.add(v);
                handled.add(v);
                continue;
            }
            LongArrayList targets = underCache.get(v);
            if (targets == null) {
                targets = new LongArrayList();
                collectDesiredUnder(v, targets);
                underCache.put(v, targets);
            }
            boolean ready = !targets.isEmpty();
            for (int i = 0; i < targets.size() && ready; i++) {
                long c = targets.getLong(i);
                ready = built.contains(c) || live.contains(c);
            }
            if (ready) {
                for (int i = 0; i < targets.size(); i++) {
                    long c = targets.getLong(i);
                    if (!live.contains(c) && !handled.contains(c)) {
                        show.add(c);
                        handled.add(c);
                    }
                }
                hide.add(v);
                handled.add(v);
            }
        }
        if (rootsDirty) {
            LongOpenHashSet fresh = new LongOpenHashSet();
            var dit = desired.iterator();
            while (dit.hasNext()) {
                long d = dit.nextLong();
                fresh.add(FarKeys.ancestorAt(d, Math.min(5, FarKeys.level(d) + 2)));
            }
            fresh.removeIf(r -> {
                for (int lv = FarKeys.level(r) + 1; lv <= FarKeys.MAX_LEVEL; lv++) {
                    if (fresh.contains(FarKeys.ancestorAt(r, lv))) {
                        return true;
                    }
                }
                return false;
            });
            rootKeys = fresh;
            orderDirty = true;
            rootsDirty = false;
        }
        LongOpenHashSet roots = rootKeys;
        var rit = roots.iterator();
        while (rit.hasNext()) {
            long r = rit.nextLong();
            if (live.contains(r) || liveUnder.containsKey(r) || handled.contains(r) || liveAncestor(r)) {
                continue;
            }
            if (built.contains(r)) {
                show.add(r);
                handled.add(r);
            } else if (!desired.contains(r)) {
                scaffold.add(r);
                orderDirty = true;
            }
        }
        var it = built.iterator();
        while (it.hasNext()) {
            long b = it.nextLong();
            if (handled.contains(b) || live.contains(b) || !desired.contains(b) || !roots.contains(b)) {
                continue;
            }
            if (liveUnder.containsKey(b) || liveAncestor(b)) {
                continue;
            }
            show.add(b);
            handled.add(b);
        }
        long nowMs = System.currentTimeMillis();
        if (inflight.isEmpty() && uploaded.isEmpty() && uploadQueue.isEmpty()) {
            if (idleSince == 0L) {
                idleSince = nowMs;
            }
        } else {
            idleSince = 0L;
        }
        boolean quiet = idleSince != 0L && nowMs - idleSince > 3000L;
        boolean heal = nowMs - lastHealMs >= 500L;
        if (heal) {
            lastHealMs = nowMs;
        }
        var cit = desired.iterator();
        while (heal && cit.hasNext()) {
            long k = cit.nextLong();
            if (live.contains(k) || liveUnder.containsKey(k) || liveAncestor(k) || handled.contains(k)) {
                uncoveredSince.remove(k);
                continue;
            }
            long since = uncoveredSince.get(k);
            if (since == 0L) {
                uncoveredSince.put(k, nowMs);
                continue;
            }
            long age = nowMs - since;
            if (!(age > 45000L || (quiet && age > 4000L))) {
                continue;
            }
            if (built.contains(k)) {
                show.add(k);
                handled.add(k);
            } else if (age > 60000L && (inflight.remove(k) | uploaded.remove(k))) {
                uncoveredSince.put(k, nowMs);
            } else if (inflight.size() < 48 && !inflight.contains(k) && !uploaded.contains(k)) {
                submitBuild(k, 0.0);
            }
        }
        if (show.isEmpty() && hide.isEmpty()) {
            return;
        }
        long[] s = show.toLongArray();
        long[] h = hide.toLongArray();
        long[] failed = NativeBridge.nFarCommit(s, s.length, h, h.length);
        if (failed != null && failed.length > 0) {
            var bad = new LongOpenHashSet(failed);
            for (long k : s) {
                if (bad.contains(k)) {
                    built.remove(k);
                    uploaded.remove(k);
                    inflight.remove(k);
                    uncoveredSince.remove(k);
                } else {
                    liveAdd(k);
                    built.remove(k);
                    scaffold.remove(k);
                }
            }
            swapDirty = true;
            return;
        }
        for (long k : s) {
            liveAdd(k);
            built.remove(k);
            scaffold.remove(k);
        }
        for (long k : h) {
            liveRemove(k);
            built.remove(k);
            uploaded.remove(k);
            missingMask.remove(k);
        }
    }

    private void pace() {
        float f = frameMsAvg;
        if (thermal >= 2 && !zoomedView) {
            try {
                Thread.sleep(2);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
        if (f > 10.0f && coverage >= farRadius && !zoomedView) {
            try {
                Thread.sleep(Math.min(4, (int) ((f - 10.0f) * 0.5f) + 1));
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
    }

    private boolean liveAncestor(long key) {
        for (int lv = FarKeys.level(key) + 1; lv <= FarKeys.MAX_LEVEL; lv++) {
            if (live.contains(FarKeys.ancestorAt(key, lv))) {
                return true;
            }
        }
        return false;
    }

    private void collectDesiredUnder(long key, LongArrayList out) {
        if (FarKeys.level(key) == 0) {
            return;
        }
        for (int i = 0; i < 4; i++) {
            long c = FarKeys.child(key, i);
            if (desired.contains(c)) {
                out.add(c);
            } else if (Double.isNaN(lastSelX) || tileDistance(c, lastSelX, lastSelZ) <= farRadius) {
                collectDesiredUnder(c, out);
            }
        }
    }

    private void request(double cx, double cz) {
        ThreadPoolExecutor p = pool;
        if (p == null) {
            return;
        }
        int cap = p.getMaximumPoolSize() * MAX_INFLIGHT_PER_THREAD;
        com.pebbles_boon.metalrender.render.MetalWorldRenderer wr = com.pebbles_boon.metalrender.render.MetalWorldRenderer
                .getInstance();
        ChunkMesher mesher = wr != null ? wr.getChunkMesher() : null;
        int backlog = mesher != null ? mesher.getPendingCount() : 0;
        if (backlog > 64) {
            cap = Math.max(2, cap / 3);
        } else if (backlog > 16) {
            cap = Math.max(2, cap * 2 / 3);
        }
        int refreshCap = Math.max(1, cap / 3);
        int refreshing = 0;
        long now = System.currentTimeMillis();
        if (!refreshAt.isEmpty()) {
            var it = refreshAt.long2LongEntrySet().fastIterator();
            while (it.hasNext() && inflight.size() < cap && refreshing < refreshCap) {
                var e = it.next();
                if (e.getLongValue() > now) {
                    continue;
                }
                long key = e.getLongKey();
                if (inflight.contains(key)) {
                    continue;
                }
                it.remove();
                if (desired.contains(key) || live.contains(key)) {
                    submitBuild(key, tileDistance(key, cx, cz) + 256.0);
                    refreshing++;
                }
            }
        }
        if (inflight.size() >= cap) {
            return;
        }
        LongArrayList sc = requestScaffold;
        LongArrayList rc = requestRoots;
        if (orderDirty || now - orderAtMs > 250L) {
            orderDirty = false;
            orderAtMs = now;
            sc.clear();
            rc.clear();
            for (long key : scaffold) {
                if (!live.contains(key) && !built.contains(key) && !inflight.contains(key)
                        && !uploaded.contains(key)) {
                    (rootKeys.contains(key) ? rc : sc).add(key);
                }
            }
            for (long key : rootKeys) {
                if (desired.contains(key) && !live.contains(key) && !built.contains(key) && !inflight.contains(key)
                        && !uploaded.contains(key)) {
                    rc.add(key);
                }
            }
            cachedOrder = sortedByPrio(sc, cx, cz);
            cachedRorder = sortedByPrio(rc, cx, cz);
        }
        long[] order = cachedOrder;
        long[] rorder = cachedRorder;
        int si = 0;
        int ri = 0;
        int scanned = 0;
        long nextKey = 0;
        float nextPri = Float.MAX_VALUE;
        boolean hasNext = false;
        if (zoomedView && zoomTarget != NO_TARGET) {
            for (int i = 0; i < desiredOrder.size(); i++) {
                long key = desiredOrder.getLong(i);
                if (priority(key, cx, cz) > 0.001f) {
                    break;
                }
                if (!live.contains(key) && !built.contains(key) && !inflight.contains(key) && !uploaded.contains(key)) {
                    submitBuild(key, 0.0);
                }
            }
        }
        while (inflight.size() < cap) {
            while (!hasNext && requestCursor < desiredOrder.size() && scanned < 1024) {
                long key = desiredOrder.getLong(requestCursor++);
                scanned++;
                if (live.contains(key) || built.contains(key) || inflight.contains(key) || uploaded.contains(key)
                        || rootKeys.contains(key)) {
                    continue;
                }
                nextKey = key;
                nextPri = priority(key, cx, cz);
                hasNext = true;
            }
            if (ri < rorder.length) {
                long key = rc.getLong((int) rorder[ri++]);
                if (!stillWanted(key)) {
                    continue;
                }
                submitBuild(key, Float.intBitsToFloat((int) (rorder[ri - 1] >>> 32)) * 0.05);
                continue;
            }
            while (si < order.length && !stillWanted(sc.getLong((int) order[si]))) {
                si++;
            }
            float sp = si < order.length ? Float.intBitsToFloat((int) (order[si] >>> 32)) : Float.MAX_VALUE;
            if (si < order.length && (!hasNext || sp <= nextPri)) {
                submitBuild(sc.getLong((int) order[si]), sp);
                si++;
            } else if (hasNext) {
                submitBuild(nextKey, nextPri);
                hasNext = false;
            } else if (ri >= rorder.length) {
                break;
            }
        }
        if (inflight.size() < cap / 2 && !ahead.isEmpty() && coverage >= farRadius && thermal == 0) {
            var ait = ahead.iterator();
            while (ait.hasNext() && inflight.size() < cap / 2) {
                long key = ait.nextLong();
                if (stillWanted(key) && !desired.contains(key)) {
                    submitBuild(key, tileDistance(key, cx, cz) + 512.0);
                }
            }
        }
        if (hasNext) {
            requestCursor--;
        }
        if (requestCursor >= desiredOrder.size() && frame % 20 == 0) {
            requestCursor = 0;
        }
    }

    private boolean orderDirty = true;
    private long orderAtMs;
    private long[] cachedOrder = new long[0];
    private long[] cachedRorder = new long[0];

    private boolean stillWanted(long key) {
        return !live.contains(key) && !built.contains(key) && !inflight.contains(key) && !uploaded.contains(key);
    }

    private long[] sortedByPrio(LongArrayList keys, double cx, double cz) {
        long[] order = new long[keys.size()];
        for (int i = 0; i < order.length; i++) {
            order[i] = ((long) Float.floatToIntBits(priority(keys.getLong(i), cx, cz)) << 32) | i;
        }
        java.util.Arrays.sort(order);
        return order;
    }

    private static void seedTile(FarTileData tile, FarSeedSource sd, FarLooks lk, FarStore st) {
        synchronized (tile) {
            if (tile.hasMissing()) {
                SeedColumns.fill(tile, sd, lk);
                st.markDirty(tile);
            }
        }
    }

    private void submitBuild(long key, double priority) {
        ThreadPoolExecutor p = pool;
        FarStore st = store;
        FarLooks lk = looks;
        FarSeedSource sd = seed;
        if (p == null || st == null || lk == null) {
            return;
        }
        inflight.add(key);
        int gen = generation;
        int my = minY;
        p.execute(new Job(priority) {
            @Override
            public void run() {
                try {
                    if (gen != generation) {
                        return;
                    }
                    pace();
                    FarTileData tile = st.get(key, true);
                    if (sd != null) {
                        seedTile(tile, sd, lk, st);
                        seeded.add(FarKeys.neighbor(key, -1, 0));
                        seeded.add(FarKeys.neighbor(key, 1, 0));
                        seeded.add(FarKeys.neighbor(key, 0, -1));
                        seeded.add(FarKeys.neighbor(key, 0, 1));
                        for (int i = 0; i < 4; i++) {
                            int ddx = i == 0 ? -1 : i == 1 ? 1 : 0;
                            int ddz = i == 2 ? -1 : i == 3 ? 1 : 0;
                            seedTile(st.get(FarKeys.neighbor(key, ddx, ddz), true), sd, lk, st);
                        }
                    }
                    FarTileData[] n = { st.get(FarKeys.neighbor(key, -1, 0), false),
                            st.get(FarKeys.neighbor(key, 1, 0), false), st.get(FarKeys.neighbor(key, 0, -1), false),
                            st.get(FarKeys.neighbor(key, 0, 1), false) };
                    FarTileBuilder.Blob blob = FarTileBuilder.build(tile, n, lk, my, optCompact, optPlane);
                    results.add(new Built(key, tile.version, blob, gen));
                } catch (Throwable t) {
                    MetalLogger.warn("far build failed: %s", t.toString());
                    finished.add(key);
                }
            }
        });
    }

    private void upload() {
        Built b;
        while ((b = results.poll()) != null) {
            if (b.generation() != generation) {
                continue;
            }
            uploadQueue.add(b);
        }
        if (uploadQueue.isEmpty()) {
            return;
        }
        long bytes = 0;
        int count = 0;
        int write = 0;
        long deadline = System.nanoTime() + (zoomedView || coverage < farRadius * 0.99f ? 5_000_000L : 1_500_000L);
        for (int i = 0; i < uploadQueue.size(); i++) {
            Built q = uploadQueue.get(i);
            boolean wanted = desired.contains(q.key()) || live.contains(q.key()) || scaffold.contains(q.key())
                    || ahead.contains(q.key());
            if (!wanted) {
                inflight.remove(q.key());
                FarTileBuilder.give(q.blob().blob);
                FarTileBuilder.give(q.blob().tints);
                continue;
            }
            if (count >= UPLOADS_PER_FRAME || bytes >= UPLOAD_BYTES_PER_FRAME
                    || (count > 0 && System.nanoTime() > deadline)) {
                uploadQueue.set(write++, q);
                continue;
            }
            FarTileBuilder.Blob blob = q.blob();
            int lv = FarKeys.level(q.key());
            int r = NativeBridge.nFarUploadTile(q.key(), lv, FarKeys.originX(q.key()), FarKeys.originZ(q.key()), minY,
                    blob.yLo, blob.yHi, blob.blob, blob.blobUints, blob.tints, blob.tintCount, blob.quadBound,
                    blob.flags, blob.lookPal, blob.plane);
            if (roughness.size() > 262144) {
                roughness.clear();
            }
            roughness.put(q.key(), blob.roughness);
            if (r == -1) {
                long[] st = new long[20];
                NativeBridge.nFarStats(st);
                boolean quadsFull = st[4] > 0 && st[3] * 10 > st[4] * 9;
                if (!relieve() && quadsFull) {
                    radiusScale = Math.max(0.3f, radiusScale * 0.92f);
                    lastSelX = Double.NaN;
                    MetalLogger.warn("far terrain GPU budget full, shrinking reach to %.0f%%", radiusScale * 100);
                }
                uploadQueue.set(write++, q);
                break;
            }
            inflight.remove(q.key());
            FarTileBuilder.give(blob.blob);
            FarTileBuilder.give(blob.tints);
            if (r >= 0) {
                if (!live.contains(q.key())) {
                    uploaded.add(q.key());
                }
                missingMask.put(q.key(), blob.missingNeighbors);
            }
            bytes += (long) blob.blobUints * 4;
            count++;
        }
        for (int i = uploadQueue.size() - 1; i >= write; i--) {
            uploadQueue.remove(i);
        }
    }

    private boolean relieve() {
        LongArrayList drop = new LongArrayList();
        var it = live.iterator();
        while (it.hasNext()) {
            long k = it.nextLong();
            if (!desired.contains(k)) {
                boolean covered = false;
                for (int lv = FarKeys.level(k) + 1; lv <= FarKeys.MAX_LEVEL && !covered; lv++) {
                    covered = live.contains(FarKeys.ancestorAt(k, lv));
                }
                if (covered) {
                    drop.add(k);
                }
            }
        }
        if (drop.isEmpty()) {
            return false;
        }
        long[] h = drop.toLongArray();
        NativeBridge.nFarCommit(new long[0], 0, h, h.length);
        for (long k : h) {
            liveRemove(k);
            uploaded.remove(k);
        }
        return true;
    }

    public long[] stats() {
        if (!nativeReady) {
            return stats;
        }
        NativeBridge.nFarStats(stats);
        return stats;
    }

    public String describe() {
        if (!active()) {
            return "far: off";
        }
        long[] s = stats();
        FarStore st = store;
        return String.format("far: %d tiles (%d pending), %d drawn, %.1fM quads, gpu %d/%d MB, ram %d MB, disk %d MB",
                s[0], s[1], s[8], s[9] / 1.0e6, s[3] >> 20, s[4] >> 20, st != null ? st.memoryBytes() >> 20 : 0,
                st != null ? st.diskBytes() >> 20 : 0);
    }

    public List<String> debugLines() {
        List<String> out = new ArrayList<>();
        out.add(describe());
        return out;
    }
}
