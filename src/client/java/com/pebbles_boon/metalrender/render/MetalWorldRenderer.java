package com.pebbles_boon.metalrender.render;

import com.mojang.renderpearl.api.commands.CommandEncoder;
import com.mojang.renderpearl.api.commands.RenderPass;
import com.mojang.blaze3d.systems.RenderSystem;
import com.pebbles_boon.metalrender.MetalRenderClient;
import com.pebbles_boon.metalrender.backend.MetalRenderer;
import com.pebbles_boon.metalrender.config.MetalRenderConfig;
import com.pebbles_boon.metalrender.culling.CullingOrcreator;
import com.pebbles_boon.metalrender.culling.FrustumCuller;
import com.pebbles_boon.metalrender.entity.MetalEntityRenderer;
import com.pebbles_boon.metalrender.nativebridge.MetalHardwareChecker;
import com.pebbles_boon.metalrender.nativebridge.NativeBridge;
import com.pebbles_boon.metalrender.nativebridge.NativeMemory;
import com.pebbles_boon.metalrender.particle.MetalParticleRenderer;
import com.pebbles_boon.metalrender.performance.AdaptiveResolutionController;
import com.pebbles_boon.metalrender.render.chunk.CustomChunkMesher;
import com.pebbles_boon.metalrender.render.far.FarTerrainManager;
import com.pebbles_boon.metalrender.render.lod.LodPolicy;
import com.pebbles_boon.metalrender.sodium.backend.MeshShaderBackend;
import com.pebbles_boon.metalrender.performance.BuildBudgetEstimator;
import com.pebbles_boon.metalrender.performance.PerformanceController;
import com.pebbles_boon.metalrender.performance.MetalRenderProfiler;
import com.pebbles_boon.metalrender.sort.TranslucencySorter;
import com.pebbles_boon.metalrender.util.MetalLogger;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import net.minecraft.client.Camera;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.core.SectionPos;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.phys.BlockHitResult;
import net.minecraft.world.phys.HitResult;
import net.minecraft.world.phys.shapes.CollisionContext;
import net.minecraft.world.phys.shapes.VoxelShape;
import org.joml.Matrix4f;
import org.joml.Vector3f;

public class MetalWorldRenderer {
    private static final boolean CAVE_CULLING = MetalRenderConfig.getBool("metalrender.caveCulling", true);
    private final Object caveLock = new Object();
    private volatile it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap sectionConnectivity = new it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap();
    private volatile Thread caveWorker;
    private volatile CaveRequest caveRequest;
    private volatile CaveRequest caveHandledRequest;
    private volatile CaveResult caveResult;
    private CaveResult uploadedCaveResult;
    private volatile double caveLastWalkMs;
    private volatile long caveWalkCount;
    private volatile long caveWalkReuseCount;
    private boolean caveNativeActive;

    private record CaveRequest(int x, int y, int z, int radius, int minY, int maxY, long generation) {}
    private record CaveResult(CaveRequest request, long[] keys, double millis) {}

    private void startCaveWorker() {
        if (!CAVE_CULLING || caveWorker != null) return;
        caveResult = null;
        caveRequest = null;
        caveWalkCount = 0;
        caveWalkReuseCount = 0;
        Thread worker = new Thread(this::runCaveWorker, "MetalRender-CaveCull");
        worker.setDaemon(true);
        caveWorker = worker;
        worker.start();
    }

    private void runCaveWorker() {
        Thread worker = Thread.currentThread();
        CaveResult lastComputed = null;
        long lastStart = 0;
        long masksGeneration = Long.MIN_VALUE;
        it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap masks = null;
        try {
            while (!worker.isInterrupted()) {
                CaveRequest request;
                synchronized (caveLock) {
                    while (true) {
                        if (caveWorker != worker) return;
                        long remaining = 100_000_000L - (System.nanoTime() - lastStart);
                        if (caveRequest != null && caveRequest != caveHandledRequest && remaining <= 0) break;
                        caveLock.wait(caveRequest != null && caveRequest != caveHandledRequest ? Math.max(1, (remaining + 999999) / 1000000) : 0);
                    }
                    request = caveRequest;
                    caveHandledRequest = request;
                }
                lastStart = System.nanoTime();
                try {
                    boolean connectivityChanged = false;
                    if (masksGeneration != request.generation) {
                        var snapshot = chunkMesher.getConnectivityMeshSnapshot();
                        var dirty = chunkMesher.getConnectivityDirtySnapshot();
                        var freshMasks = new it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap(snapshot.length);
                        for (int i = 0; i < snapshot.length; i++) {
                            if ((i & 255) == 0 && worker.isInterrupted()) return;
                            var mesh = snapshot[i];
                            long key = packChunkKey(mesh.chunkX, mesh.chunkY, mesh.chunkZ);
                            freshMasks.put(key, dirty.contains(key) ? (1L << 36) - 1 : mesh.visibilityMask);
                        }
                        if (caveWorker != worker || chunkMesher.getConnectivityGeneration() != request.generation) continue;
                        connectivityChanged = masks == null || !masks.equals(freshMasks);
                        if (connectivityChanged) masks = freshMasks;
                        masksGeneration = request.generation;
                        synchronized (caveLock) {
                            if (caveWorker != worker) return;
                            sectionConnectivity = freshMasks;
                        }
                    }
                    if (!connectivityChanged && lastComputed != null
                            && lastComputed.request.x == request.x && lastComputed.request.y == request.y && lastComputed.request.z == request.z
                            && lastComputed.request.radius == request.radius && lastComputed.request.minY == request.minY && lastComputed.request.maxY == request.maxY) {
                        caveWalkReuseCount++;
                        if (caveWorker == worker && caveRequest == request) caveResult = new CaveResult(request, lastComputed.keys, lastComputed.millis);
                        continue;
                    }
                    long[] visible = cullingOrcreator.computeVisibleLoadedSections(request.x, request.y, request.z,
                            request.radius, request.minY, request.maxY, masks);
                    CaveResult result = new CaveResult(request, visible, (System.nanoTime() - lastStart) / 1_000_000.0);
                    caveWalkCount++;
                    lastComputed = result;
                    if (caveWorker == worker) {
                        caveLastWalkMs = result.millis;
                        if (caveRequest == request) caveResult = result;
                    }
                } catch (RuntimeException e) {
                    caveResult = null;
                    MetalLogger.warn("cave visibility failed: %s", e.toString());
                }
            }
        } catch (InterruptedException e) {
            worker.interrupt();
        }
    }

    private void stopCaveWorker() {
        Thread worker;
        synchronized (caveLock) {
            worker = caveWorker;
            caveWorker = null;
            caveRequest = null;
            caveHandledRequest = null;
            caveResult = null;
            caveLock.notifyAll();
        }
        if (worker != null) {
            worker.interrupt();
            try {
                worker.join(1000);
            } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
            }
        }
        sectionConnectivity = new it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap();
        uploadedCaveResult = null;
        caveLastWalkMs = 0;
        caveNativeActive = false;
        if (NativeBridge.isLibLoaded()) NativeBridge.nSetVisibleSections(null, 0);
        MetalRenderProfiler.getInstance().setCaveVisibility(0, 0);
    }

    private void updateCaveVisibility(double cameraX, double cameraY, double cameraZ) {
        var mc = Minecraft.getInstance();
        if (!CAVE_CULLING || caveWorker == null || mc.level == null || !NativeBridge.isLibLoaded()) return;
        int x = (int) Math.floor(cameraX / 16), y = (int) Math.floor(cameraY / 16), z = (int) Math.floor(cameraZ / 16);
        int radius = mc.options.renderDistance().get(), minY = mc.level.getMinSectionY(), maxY = mc.level.getMaxSectionY();
        long generation = chunkMesher.getConnectivityGeneration();
        synchronized (caveLock) {
            if (caveRequest == null || caveRequest.x != x || caveRequest.y != y
                    || caveRequest.z != z || caveRequest.radius != radius || caveRequest.minY != minY || caveRequest.maxY != maxY
                    || caveRequest.generation != generation) {
                boolean pending = caveRequest != null && caveRequest != caveHandledRequest;
                caveRequest = new CaveRequest(x, y, z, radius, minY, maxY, generation);
                if (!pending) caveLock.notifyAll();
            }
        }
        CaveResult result = caveResult;
        boolean fresh = result != null && result.request == caveRequest && result.request.generation == chunkMesher.getConnectivityGeneration();
        if (fresh) {
            if (uploadedCaveResult != result || (!caveNativeActive && result.keys.length > 0)) {
                NativeBridge.nSetVisibleSections(result.keys, result.keys.length);
                uploadedCaveResult = result;
                caveNativeActive = result.keys.length > 0;
            }
        } else if (caveNativeActive) {
            NativeBridge.nSetVisibleSections(null, 0);
            caveNativeActive = false;
            uploadedCaveResult = null;
        }
        MetalRenderProfiler.getInstance().setCaveVisibility(fresh && caveNativeActive ? result.keys.length : chunkMesher.getMeshCount(),
                caveLastWalkMs);
        MetalRenderProfiler.getInstance().setCaveWorkCounts(caveWalkCount, caveWalkReuseCount);
    }

    private int lastPruneChunkX = Integer.MIN_VALUE;
    private int lastPruneChunkZ = Integer.MIN_VALUE;
    private static final boolean CIRCULAR_DISTANCE = MetalRenderConfig.getBool("metalrender.circularDistance", true);
    private static final int DEFAULT_MAX_MESHES = 65536;
    private static final int PINNED_RENDER_DISTANCE = 32;
    private static final int PINNED_MAX_MESHES = 131072;
    private static final long CHUNK_BUILD_BUDGET_NS = 4_500_000L;
    private static final int MIN_CHUNK_BUILDS_PER_FRAME = 10;
    private static final int CHUNK_BACKLOG_PRESSURE_THRESHOLD = 384;
    private static final int CHUNK_BACKLOG_HEAVY_THRESHOLD = 1024;
    private static final int CHUNK_SCAN_PRESSURE_THRESHOLD = 4096;
    private static final int CHUNK_SCAN_SATURATED_THRESHOLD = 12288;
    private static final long CHUNK_BACKLOG_BUILD_BURST_NS = 8_000_000L;
    private static final int MIN_CHUNK_BACKLOG_BUILDS_PER_FRAME = 24;
    private static final long CHUNK_HEAVY_BACKLOG_BUILD_BURST_NS = 12_000_000L;
    private static final int MIN_CHUNK_HEAVY_BACKLOG_BUILDS_PER_FRAME = 40;
    private static final long CHUNK_SATURATED_BUILD_BUDGET_NS = 1_500_000L;
    private static final int MIN_CHUNK_SATURATED_BUILDS_PER_FRAME = 4;
    private static final long CHUNK_TURN_BUILD_BURST_NS = 3_500_000L;
    private static final int MIN_CHUNK_TURN_BUILDS_PER_FRAME = 12;
    private static final int BASE_HIGH_PRIORITY_SUBMISSIONS_PER_PASS = 12;
    private static final int BACKLOG_HIGH_PRIORITY_SUBMISSIONS_PER_PASS = 24;
    private static final int HEAVY_BACKLOG_HIGH_PRIORITY_SUBMISSIONS_PER_PASS = 32;
    private static final int TURN_HIGH_PRIORITY_SUBMISSIONS_PER_PASS = 24;
    private static final int SATURATED_HIGH_PRIORITY_SUBMISSIONS_PER_PASS = 4;
    private static final int PRIORITIZED_BUILD_STREAK_LIMIT = 2;
    private static final int RESERVED_PRIORITY_IN_FLIGHT_SLOTS = 32;
    private static final int FPS_PRIORITY_NORMAL_BACKGROUND_SUBMISSIONS_PER_PASS = 192;
    private static final int HIGH_PRIORITY_LOADED_VERTICAL_RANGE = 3;
    private static final int MID_DISTANCE_SCAN_VERTICAL_RANGE = 8;
    private static final int FAR_DISTANCE_SCAN_VERTICAL_RANGE = 5;
    private static final int EXTREME_DISTANCE_SCAN_VERTICAL_RANGE = 3;
    private static final int SURFACE_SECTION_EXTRA_DEPTH = 2;
    private static final int TURN_PRIORITY_LOADED_CHUNK_RANGE = 24;
    private static final float BUILD_SORT_REORDER_DOT_THRESHOLD = 0.9848f;
    private static final int TURN_PRIORITY_SCAN_FRAMES = 6;
    private static final int TURN_PRIORITY_FORWARD_SCAN_DEPTH = 6;
    private static final float TURN_PRIORITY_SCAN_COS_THRESHOLD = 0.45f;
    private static final int IMMEDIATE_LOADED_CHUNK_BUILD_RANGE = 8;
    private static final int IMPORTANT_REBUILD_CHUNK_RANGE = 2;
    private static final int LOD_REFRESH_FRAME_INTERVAL = 2;
    private static final int MAX_LOD_REFRESH_SUBMITS_PER_PASS = 32;
    private static final int MAX_LOD_SCAN_PER_PASS = 2048;
    private static final int LOD_REFRESH_PENDING_LIMIT = 64;
    private static final int LOD_REFRESH_IN_FLIGHT_LIMIT = 48;
    private static final int MAX_LOD_DEMOTIONS_PER_PASS = 12;
    private static final int LOD_RING_MARGIN = 2;
    private static final int LOD_RING_COLLECT_CAP = 128;
    private static final int LOD_RING_UPGRADES_PER_FRAME = 24;
    private static final int LOD_RING_DEMOTIONS_PER_FRAME = 6;
    private static final int LOD_RING_SLICE_SIZE = 4096;
    private static final int LOD_FAST_LANE_PER_FRAME = 12;
    private static final int LOD_FAST_LANE_CHUNK_RANGE = 8;
    private static final int LOD_RECENCY_PULL_INTERVAL = 30;
    private static final int MAX_LOD_RECENCY_DEMOTIONS_PER_PASS = 8;
    private static final int LOD_RECENCY_SCRATCH_SIZE = 32768;
    private static final int INTERACTIVE_PRIORITY_CHUNK_RANGE = 6;
    private static final int INTERACTIVE_PRIORITY_SUBMISSIONS_PER_PASS = 8;
    private static final int MAX_INTERACTIVE_PRIORITY_QUEUE_DEPTH = 16;
    private static final int LOADING_BACKGROUND_SUBMISSIONS_PER_PASS = 128;
    private static final int TURN_PRIORITY_BACKGROUND_SUBMISSIONS_PER_PASS = 24;
    private static final int NORMAL_BACKGROUND_SUBMISSIONS_PER_PASS = 128;
    private static final int ACTIVE_CLOSE_RANGE_RESCAN_INTERVAL = 3;
    private static final int IDLE_CLOSE_RANGE_RESCAN_INTERVAL = 8;
    private static final int HOT_LOAD_REBUILD_RANGE = 12;
    private static final int NORMAL_FRONTIER_RING_SCAN_SPAN = 6;

    private static final int PRESSURED_CLOSE_SCAN_RANGE = 6;
    private static final int SATURATED_CLOSE_SCAN_RANGE = 4;
    private static final long FULL_RENDERDIST_RESCAN_INTERVAL_NS = 3_000_000_000L;
    private static final int TEXTURE_SYNC_PRESSURE_THRESHOLD = 64;
    private static final int PRESSURED_LIGHTMAP_SYNC_FRAME_INTERVAL = 8;
    private static final double TEXTURE_BACKOFF_TRIP_MESH_MS = 6.0;
    private static final double TEXTURE_BACKOFF_HARD_TRIP_MESH_MS = 12.0;
    private static final double TEXTURE_BACKOFF_RECOVERY_MESH_MS = 4.0;
    private static final int TEXTURE_BACKOFF_TRIP_CONSEC = 2;
    private static final int TEXTURE_BACKOFF_RECOVER_CONSEC = 5;
    private static final int BACKED_OFF_LIGHTMAP_SYNC_FRAME_INTERVAL = 32;
    private static volatile java.lang.reflect.Field skyLightFactorField;
    private static volatile java.lang.reflect.Method skyLightProbeGetValueMethod;
    private static volatile boolean skyLightLookupFailed;
    private static MetalWorldRenderer instance;
    private final FrustumCuller frustumCuller;
    private final MetalEntityRenderer entityRenderer;
    private final MetalParticleRenderer particleRenderer;
    private final MetalCloudRenderer cloudRenderer;
    private final MetalWeatherRenderer weatherRenderer;
    private final CustomChunkMesher chunkMesher;
    private final MetalTextureManager textureManager;
    private final IOSurfaceBlitter ioSurfaceBlitter;
    private long externalIndexBuffer;
    private final Matrix4f projectionMatrix;
    private final Matrix4f modelViewMatrix;
    private boolean worldLoaded;
    private boolean renderingActive;
    private boolean texturesReady;
    private int frameCount;
    private int maxMeshes = DEFAULT_MAX_MESHES;
    private int lastDrawnChunkCount;
    private volatile double lastScanMs;
    private volatile double lastLodMs;
    private volatile double lastPrepareCullMs;
    private volatile double lastDrawPrepMs;
    private volatile double lastAtlasMs;
    private volatile double lastLightmapMs;
    private volatile double lastNativeDrawPrepMs;
    private volatile double lastJavaRenderMs;
    private long lastDiagLogMs;
    private long outlineBufferHandle;
    private long jBuildAcc;
    private int jProfCount = 0;
    private long lastJavaProfileLogMs;
    private boolean gpuDrivenEnabled;
    private MeshShaderBackend meshShaderBackend;
    private ByteBuffer subChunkUploadBuffer;
    private ByteBuffer chunkUniformsBuffer;
    private int subChunkUploadCapacity = 4096;
    private long argumentBufferHandle;
    private it.unimi.dsi.fastutil.longs.Long2BooleanOpenHashMap readinessCache;
    private it.unimi.dsi.fastutil.longs.Long2BooleanOpenHashMap lightReadinessCache;
    private static final long LIGHT_GRACE_NANOS = 1_500_000_000L;
    private long lastLightWaitLogMs;
    private final it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap delayedBlockRebuildFrames = new it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap();
    private final int[] cameraFacingCullStats = new int[3];
    private int lastCullMeshGen = -1;
    private float lastCullCamX;
    private float lastCullCamY;
    private float lastCullCamZ;
    private int lastCullCount = 0;
    private final float[] lastCullFrustum = new float[24];
    private final CullingOrcreator cullingOrcreator = new CullingOrcreator();
    private final Matrix4f asyncProjScratch = new Matrix4f();
    private final Matrix4f asyncMVScratch = new Matrix4f();
    private final Vector3f asyncCamScratch = new Vector3f();
    private final Matrix4f vpScratch = new Matrix4f();
    private final Matrix4f metalProjScratch = new Matrix4f();
    private final Vector3f camDirScratch = new Vector3f();
    private final Vector3f camFwdScratch = new Vector3f();
    private float lastFogAppliedR = Float.NaN;
    private float lastFogAppliedG = Float.NaN;
    private float lastFogAppliedB = Float.NaN;
    private float lastFogAppliedEnvStart = Float.NaN;
    private float lastFogAppliedEnvEnd = Float.NaN;
    private float lastFogAppliedRenderStart = Float.NaN;
    private float lastFogAppliedRenderEnd = Float.NaN;
    private float lastSkyApplied = Float.NaN;
    private long lastAtlasApplied;
    private long lastLightmapApplied;
    private long lastPipelineApplied;
    private boolean lastFaceCullApplied = true;
    private int lastRenderDistApplied = Integer.MIN_VALUE;
    private java.nio.ByteBuffer outlineDirectBuf;
    private double lastOutlineBx;
    private double lastOutlineBy;
    private double lastOutlineBz;
    private int lastOutlineDrawCount = -1;
    private long lastOutlineUploadPos = Long.MIN_VALUE;
    private int lodRingRunFrame = -1000;
    private final java.util.ArrayList<LodCandidate> lodUpgradeScratch = new java.util.ArrayList<>(64);
    private final java.util.ArrayList<LodCandidate> lodDemotionScratch = new java.util.ArrayList<>(16);
    private long outlineCachePos = Long.MIN_VALUE;
    private int outlineCacheCount;
    private int outlineCacheDataLen;
    private float[] outlineLocalVerts = new float[72 * 3];
    private int outlineLocalCount;
    private BlockState outlineCacheState;
    private final TranslucencySorter translucencySorter = new TranslucencySorter();
    private final float[] gpuFrustumPlanes = new float[24];
    private double frameCameraX;
    private double frameCameraY;
    private double frameCameraZ;
    private float[] outlineVerts = new float[72 * 3];
    private byte[] outlineDataBuf = new byte[72 * 3 * 4];
    private final java.util.ArrayList<float[]> outlineEdges = new java.util.ArrayList<>(32);
    private int screenshotBlitCooldownFrames;
    private boolean loggedChunkLoadDropNotReady;
    private boolean loggedBlockUpdateDropNotReady;
    private boolean loggedWorldLoadWithoutRenderer;
    private long lastQueuePressureLogMs;

    public MetalWorldRenderer() {
        this.frustumCuller = new FrustumCuller();
        this.entityRenderer = new MetalEntityRenderer();
        this.particleRenderer = new MetalParticleRenderer();
        this.cloudRenderer = new MetalCloudRenderer();
        this.weatherRenderer = new MetalWeatherRenderer();
        this.chunkMesher = new CustomChunkMesher();
        this.readinessCache = new it.unimi.dsi.fastutil.longs.Long2BooleanOpenHashMap();
        this.lightReadinessCache = new it.unimi.dsi.fastutil.longs.Long2BooleanOpenHashMap();
        this.delayedBlockRebuildFrames.defaultReturnValue(Integer.MIN_VALUE);
        MetalRenderer renderer = MetalRenderClient.getRenderer();
        long device = renderer != null ? renderer.getBackend().getDeviceHandle() : 0;
        this.textureManager = new MetalTextureManager(device);
        try {
            CustomChunkMesher.configureArena(Minecraft.getInstance().options.renderDistance().get());
        } catch (RuntimeException ignored) {
        }
        this.ioSurfaceBlitter = MetalRenderClient.isBackendMode() ? null : new IOSurfaceBlitter();
        this.projectionMatrix = new Matrix4f();
        this.modelViewMatrix = new Matrix4f();
        instance = this;
    }

    public static MetalWorldRenderer getInstance() {
        return instance;
    }

    public void onWorldLoad() {
        if (worldLoaded && renderingActive) {
            return;
        }
        instance = this;
        lodPolicy.clear();
        lastAtlasApplied = 0;
        lastLightmapApplied = 0;
        lastPipelineApplied = 0;
        lastRenderDistApplied = Integer.MIN_VALUE;
        lastSkyApplied = Float.NaN;
        lastFogAppliedR = Float.NaN;
        lastOutlineUploadPos = Long.MIN_VALUE;
        lastOutlineDrawCount = -1;
        scanDirty = true;
        worldLoaded = true;
        MetalRenderConfig gpuConfig = MetalRenderClient.getConfig();
        boolean clusterEnabled = gpuConfig != null && gpuConfig.enableClusterFrustumCulling;
        boolean sortEnabled = gpuConfig != null && gpuConfig.enableGpuTranslucencySort;
        cullingOrcreator.setActive(clusterEnabled);
        cullingOrcreator.setCpuFallbackEnabled(true);
        translucencySorter.setActive(sortEnabled);
        MetalLogger.info("orchestrators: cluster=%s sort=%s",
                clusterEnabled, sortEnabled);
        MetalRenderer renderer = MetalRenderClient.getRenderer();
        if (renderer != null && renderer.isAvailable()) {
            Minecraft mc = Minecraft.getInstance();
            int w = mc.getWindow().getWidth();
            int h = mc.getWindow().getHeight();
            if (w > 0 && h > 0) {
                renderer.resize(w, h);
            }
            chunkMesher.initialize(renderer.getBackend().getDeviceHandle());
            entityRenderer.setup(renderer.getBackend().getDeviceHandle(), 0);
            particleRenderer.setup(renderer.getBackend().getDeviceHandle());
            cloudRenderer.setup(renderer.getBackend().getDeviceHandle());
            weatherRenderer.setup(renderer.getBackend().getDeviceHandle());
            renderingActive = true;
            startCaveWorker();
            entityRenderer.setActive(true);
            particleRenderer.setActive(true);
            cloudRenderer.setActive(true);
            weatherRenderer.setActive(true);
            texturesReady = false;
            long handle = renderer.getBackend().getDeviceHandle();
            meshShaderBackend = new MeshShaderBackend();
            meshShaderBackend.initialize();
            boolean meshShadersSupported = MetalHardwareChecker.supportsMeshShaders();
            if (handle != 0) {
                subChunkUploadBuffer = ByteBuffer.allocateDirect(subChunkUploadCapacity * 48)
                        .order(ByteOrder.nativeOrder());
                chunkUniformsBuffer = ByteBuffer.allocateDirect(subChunkUploadCapacity * 16)
                        .order(ByteOrder.nativeOrder());
                if (argumentBufferHandle == 0 && meshShaderBackend != null &&
                        meshShaderBackend.areMeshShadersAvailable()) {
                    argumentBufferHandle = NativeBridge.nCreateBuffer(handle,
                            subChunkUploadCapacity * 16,
                            NativeMemory.STORAGE_MODE_SHARED);
                    if (argumentBufferHandle != 0) {
                        MetalLogger.info("mesh arg buf: h=%d sz=%d",
                                argumentBufferHandle, subChunkUploadCapacity * 16);
                    }
                }
            }
            applyFeatureConfig(MetalRenderClient.getConfig());
            boolean meshShadersActive = NativeBridge.isLibLoaded() && NativeBridge.nAreMeshShadersActive();
            MetalLogger.info("gpu pipeline weady (mesh=%s on=%s)",
                    meshShadersActive ? "on" : (meshShadersSupported ? "avail" : "no"),
                    gpuDrivenEnabled ? "yes" : "no");
            MetalLogger.info("world wendew on (" + w + "x" + h + ")");
        } else if (!loggedWorldLoadWithoutRenderer) {
            loggedWorldLoadWithoutRenderer = true;
            MetalLogger.warn(
                    "world load before wendewer weady; capture deferred");
        }
    }

    public void onWorldUnload() {
        com.pebbles_boon.metalrender.render.far.FarTerrainManager.get().onWorldUnload();
        stopCaveWorker();
        worldLoaded = false;
        renderingActive = false;
        texturesReady = false;
        try {
            entityRenderer.shutdown();
        } catch (Throwable ignored) {
        }
        try {
            particleRenderer.shutdown();
        } catch (Throwable ignored) {
        }
        try {
            cloudRenderer.shutdown();
        } catch (Throwable ignored) {
        }
        try {
            weatherRenderer.shutdown();
        } catch (Throwable ignored) {
        }
        try {
            textureManager.destroy();
        } catch (Throwable ignored) {
        }
        try {
            if (ioSurfaceBlitter != null) {
                ioSurfaceBlitter.destroy();
            }
        } catch (Throwable ignored) {
        }
        try {
            chunkMesher.clear();
        } catch (Throwable ignored) {
        }
        vanillaAOTracked = false;
        lodRingPlayerCX = Integer.MIN_VALUE;
        lodRingPlayerCZ = Integer.MIN_VALUE;
        lodRingMeshGen = Integer.MIN_VALUE;
        lodRingThermalBias = Integer.MIN_VALUE;
        lodRingPlayerX = Double.NaN;
        lodRingPlayerZ = Double.NaN;
        lodRefreshPlayerX = Double.NaN;
        lodRefreshPlayerZ = Double.NaN;
        lodRingCursor = 0;
        lodRingBacklog = false;
        lodRingBoostKeys.clear();
        lodRefreshCursor = 0;
        lodRefreshPlayerCX = Integer.MIN_VALUE;
        lodRefreshPlayerCZ = Integer.MIN_VALUE;
        lodRefreshThermalBias = Integer.MIN_VALUE;
        lodRefreshMeshGen = Integer.MIN_VALUE;
        lastResizeW = -1;
        lastResizeH = -1;
        lastAppliedScale = -1.0f;
        loggedChunkLoadDropNotReady = false;
        loggedBlockUpdateDropNotReady = false;
        loggedWorldLoadWithoutRenderer = false;
        delayedBlockRebuildFrames.clear();
        urgentEditSet.clear();
        lightUpdates.clear();
        frameCount = 0;
        lastDrawnChunkCount = 0;
        if (meshShaderBackend != null) {
            try {
                meshShaderBackend.shutdown();
            } catch (Throwable ignored) {
            }
            meshShaderBackend = null;
        }
        gpuDrivenEnabled = false;
        if (instance == this) {
            instance = null;
        }
        subChunkUploadBuffer = null;
        chunkUniformsBuffer = null;
        if (argumentBufferHandle != 0) {
            try {
                NativeBridge.nDestroyBuffer(argumentBufferHandle);
            } catch (Throwable ignored) {
            }
            argumentBufferHandle = 0;
        }
        if (outlineBufferHandle != 0) {
            try {
                NativeBridge.nDestroyBuffer(outlineBufferHandle);
            } catch (Throwable ignored) {
            }
            outlineBufferHandle = 0;
        }
        try {
            NativeBridge.nFlushDeferredDeletions();
        } catch (Throwable ignored) {
        }
        try {
            com.pebbles_boon.metalrender.nativebridge.ResidencySetManager.shutdown();
        } catch (Throwable ignored) {
        }
        try {
            cullingOrcreator.shutdown();
        } catch (Throwable ignored) {
        }
        try {
            translucencySorter.shutdown();
        } catch (Throwable ignored) {
        }
    }

    public static final boolean BACKEND_TERRAIN = MetalRenderConfig.getBool("metalrender.backendTerrain", true);

    public static boolean legacyTerrainEnabled() {
        return !MetalRenderClient.isBackendMode() || BACKEND_TERRAIN;
    }

    public boolean captureActive() {
        return !MetalRenderClient.isBackendMode() && metalActive();
    }

    public boolean metalActive() {
        return legacyTerrainEnabled() && worldLoaded && renderingActive &&
                MetalRenderClient.isMetalAvailable() &&
                MetalRenderClient.getConfig().enableMetalRendering;
    }

    private static int currentInFlightBudget() {
        try {
            BuildBudgetEstimator estimator = PerformanceController.getBudgetEstimator();
            if (estimator != null) {
                return estimator.recommendedInFlight();
            }
        } catch (Exception ignored) {
        }
        return 256;
    }

    public void prepareMeshes() {
        MetalRenderer renderer = MetalRenderClient.getRenderer();
        if (renderer == null || !renderer.isAvailable())
            return;
        Minecraft mc = Minecraft.getInstance();
        maxMeshes = shouldPinLoadedMeshes(mc) ? PINNED_MAX_MESHES : DEFAULT_MAX_MESHES;
        try {
            boolean vanillaAO = true;
            if (mc != null && mc.options != null && mc.options.ambientOcclusion() != null) {
                Object v = mc.options.ambientOcclusion().get();
                if (v instanceof Boolean b) {
                    vanillaAO = b;
                }
            }
            if (vanillaAOTracked && vanillaAO != lastVanillaAO) {
                chunkMesher.markAllDirty();
                MetalLogger.info("vanilla AO toggled (%s); rebuilding meshes to match",
                        vanillaAO ? "on" : "off");
            }
            lastVanillaAO = vanillaAO;
            vanillaAOTracked = true;
        } catch (Exception ignored) {
        }
        if (mc.player != null) chunkMesher.updateBuildRange(mc.player.chunkPosition().x(), mc.player.chunkPosition().z(), mc.options.renderDistance().get());
        int w = mc.getWindow().getWidth();
        int h = mc.getWindow().getHeight();
        int refreshRate = (int) Math.round(mc.getWindow().findBestMonitor().currentMode().getRefreshRate());
        double budgetMs = refreshRate > 0 ? 1000.0 / refreshRate : 16.666;
        if (!mc.options.enableVsync().get()) {
            int fpsLimit = mc.options.framerateLimit().get();
            if (fpsLimit > 0 && fpsLimit < 250) {
                budgetMs = Math.min(budgetMs, 1000.0 / fpsLimit);
            }
        }
        AdaptiveResolutionController.getInstance().setFrameBudgetMs(budgetMs);
        float scale = MetalRenderConfig.resolutionScale();
        if (w != lastResizeW || h != lastResizeH || scale != lastAppliedScale) {
            lastResizeW = w;
            lastResizeH = h;
            lastAppliedScale = scale;
            renderer.resize(w, h);
        }
        if (!texturesReady && frameCount > 2) {
            textureManager.loadBlockAtlas();
            textureManager.loadLightmap();
            texturesReady = textureManager.isBlockAtlasLoaded() &&
                    textureManager.isLightmapLoaded();
        } else if (texturesReady && textureManager.isUsingFallbackBlockAtlas() &&
                frameCount % 120 == 0) {
            textureManager.loadBlockAtlas();
        } else if (texturesReady && !textureManager.isUsingFallbackBlockAtlas()) {
            boolean textureSyncPressure = pendingBuildSet.size() >= TEXTURE_SYNC_PRESSURE_THRESHOLD ||
                    chunkMesher.getPendingCount() >= TEXTURE_SYNC_PRESSURE_THRESHOLD;
            updateTextureBackoffState();
            textureManager.setAtlasBackoffActive(textureBackoffActive);
            textureManager.updateBlockAtlas();
            int lightmapInterval;
            if (textureBackoffActive) {
                lightmapInterval = BACKED_OFF_LIGHTMAP_SYNC_FRAME_INTERVAL;
            } else if (textureSyncPressure) {
                lightmapInterval = PRESSURED_LIGHTMAP_SYNC_FRAME_INTERVAL;
            } else {
                lightmapInterval = 1;
            }
            if (frameCount % lightmapInterval == 0) {
                textureManager.updateLightmap();
            }
        }
        long now = System.currentTimeMillis();
        long diagInterval = chunkMesher.getMeshCount() < 2000 ? 1000 : 5000;
        if (MetalRenderConfig.isDeepDebugActive() &&
                now - lastDiagLogMs > diagInterval) {
            lastDiagLogMs = now;
            MetalLogger.info(
                    "diag: texReady=" + texturesReady +
                            " fb=" + textureManager.isUsingFallbackBlockAtlas() +
                            " m=" + chunkMesher.getMeshCount());
        }
        if (MetalRenderClient.getConfig().enableMetalRendering) {
            long buildStart = System.nanoTime();
            long lodStart = System.nanoTime();
            refreshLodRing(mc);
            if (frameCount % LOD_REFRESH_FRAME_INTERVAL == 0 && lodStart - lastLodTierNs >= LOD_TIER_MIN_INTERVAL_NS) {
                lastLodTierNs = lodStart;
                refreshLodTiers(mc);
                updateLodRecencyEviction(mc);
            }
            long lodNs = System.nanoTime() - lodStart;
            lastLodMs = lodNs / 1_000_000.0;
            MetalRenderProfiler.getInstance().recordLodTime(lodNs);

            if (mc.player != null && (frameCount % 120 == 60 || (CIRCULAR_DISTANCE
                    && (mc.player.chunkPosition().x() != lastPruneChunkX || mc.player.chunkPosition().z() != lastPruneChunkZ)))) {
                try {
                    org.joml.Vector3f pruneCam = new org.joml.Vector3f(
                            (float) mc.player.getX(), (float) mc.player.getY(), (float) mc.player.getZ());
                    pruneFarMeshes(mc, pruneCam);
                    lastPruneChunkX = mc.player.chunkPosition().x();
                    lastPruneChunkZ = mc.player.chunkPosition().z();
                } catch (Exception ignored) {
                }
            }
            long drawPrepStart = System.nanoTime();
            releaseDelayedBlockRebuilds();
            buildPendingChunkMeshes(mc);
            long drawPrepNs = System.nanoTime() - drawPrepStart;
            lastDrawPrepMs = drawPrepNs / 1_000_000.0;
            MetalRenderProfiler.getInstance().recordDrawPrepTime(drawPrepNs);
            if ((frameCount % 240) == 0) {
                try {
                    chunkMesher.pruneStaleLatencyMaps(System.nanoTime(), 30_000_000_000L);
                } catch (Exception ignored) {
                }
            }
            if (MetalRenderConfig.isDeepDebugActive()) {
                jBuildAcc += System.nanoTime() - buildStart;
                jProfCount++;
            }
            if (jProfCount > 0 && now - lastJavaProfileLogMs >= 5000) {
                lastJavaProfileLogMs = now;
                double buildMs = jBuildAcc / 1e6 / jProfCount;
                MetalLogger.info(
                        "java_profile: build=%.2f (avg/%d) p=%d q=%d m=%d "
                                + "build=%d/%d inst=%d/%d int=%d/%d vis=%.2f/%d blk=%.2f/%d t=%d/%d",
                        buildMs, jProfCount,
                        pendingBuildSet.size(), chunkMesher.getPendingCount(),
                        chunkMesher.getMeshCount(), chunkMesher.getBuilderActiveCount(),
                        chunkMesher.getBuilderQueueDepth(),
                        chunkMesher.getInstantActiveCount(),
                        chunkMesher.getInstantQueueDepth(),
                        chunkMesher.getInteractiveActiveCount(),
                        chunkMesher.getInteractiveQueueDepth(),
                        chunkMesher.getAverageVisibleSectionLatencyMs(),
                        chunkMesher.getVisibleSectionLatencySamples(),
                        chunkMesher.getAverageBlockUpdateLatencyMs(),
                        chunkMesher.getBlockUpdateLatencySamples(),
                        chunkMesher.getTrackedVisibleSectionCount(),
                        chunkMesher.getTrackedBlockUpdateCount());
                jBuildAcc = 0;
                jProfCount = 0;
            }
        }
    }

    public void beginFrame(Camera camera, float tickDelta, Matrix4f projection,
            Matrix4f modelView, double cameraX, double cameraY, double cameraZ) {
        long javaRenderStart = System.nanoTime();
        MetalRenderer renderer = MetalRenderClient.getRenderer();
        if (renderer == null || !renderer.isAvailable())
            return;
        frameCameraX = cameraX;
        frameCameraY = cameraY;
        frameCameraZ = cameraZ;
        if (chunkMesher != null) {
            chunkMesher.flushMeshRegistrations();
        }
        updateCaveVisibility(cameraX, cameraY, cameraZ);
        projectionMatrix.set(projection);
        modelViewMatrix.set(modelView);
        Vector3f camPos = asyncCamScratch.set((float) cameraX, (float) cameraY,
                (float) cameraZ);

        long cullStart = System.nanoTime();
        frustumCuller.update(projectionMatrix, modelViewMatrix, camPos);
        long cullNs = System.nanoTime() - cullStart;
        MetalRenderProfiler.getInstance().recordCullTime(cullNs);
        lastPrepareCullMs = cullNs / 1_000_000.0;

        boolean frustumStable = !cullingOrcreator.isActive();
        if (cullingOrcreator.isActive()) {
            vpScratch.set(projectionMatrix).mul(modelViewMatrix);
            extractFrustumPlanes(vpScratch, gpuFrustumPlanes);
            int chunkRadius = Minecraft.getInstance().options.renderDistance().get();
            int clusterMinY = -64;
            int clusterMaxY = 320;
            try {
                var clusterLevel = Minecraft.getInstance().level;
                if (clusterLevel != null) {
                    clusterMinY = clusterLevel.getMinSectionY() * 16;
                    clusterMaxY = clusterLevel.getMaxSectionY() * 16 + 16;
                }
            } catch (Exception ignored) {
            }
            cullingOrcreator.rebuildFromFrustumCpu(frustumCuller, chunkRadius,
                    camPos.x, camPos.y, camPos.z, clusterMinY, clusterMaxY);
            cullingOrcreator.uploadToGpu(gpuFrustumPlanes);
            frustumStable = true;
            for (int i = 0; i < 24; i++) {
                if (Float.floatToRawIntBits(gpuFrustumPlanes[i]) != Float.floatToRawIntBits(lastCullFrustum[i])) {
                    frustumStable = false;
                    break;
                }
            }
        }
        lastDrawnChunkCount = 0;
        boolean external = MetalRenderClient.isBackendMode();
        metalProjScratch.set(projectionMatrix);
        if (external) {
            metalProjScratch.m01(-metalProjScratch.m01());
            metalProjScratch.m11(-metalProjScratch.m11());
            metalProjScratch.m21(-metalProjScratch.m21());
            metalProjScratch.m31(-metalProjScratch.m31());
        } else {
            metalProjScratch.m02(0.5f * metalProjScratch.m02() + 0.5f * metalProjScratch.m03());
            metalProjScratch.m12(0.5f * metalProjScratch.m12() + 0.5f * metalProjScratch.m13());
            metalProjScratch.m22(0.5f * metalProjScratch.m22() + 0.5f * metalProjScratch.m23());
            metalProjScratch.m32(0.5f * metalProjScratch.m32() + 0.5f * metalProjScratch.m33());
        }
        renderer.setProjectionMatrix(metalProjScratch);
        renderer.setModelViewMatrix(modelViewMatrix);
        renderer.setCameraPosition(cameraX, cameraY, cameraZ);
        camDirScratch.set(0.0f, 0.0f, 1.0f);
        camera.rotation().transform(camDirScratch);
        float invLen = 1.0f / Math.max(1e-6f, camDirScratch.length());
        camDirScratch.mul(invLen);
        if (NativeBridge.isLibLoaded()) {
            NativeBridge.nSetCameraDirection(renderer.getHandle(), camDirScratch.x,
                    camDirScratch.y, camDirScratch.z);
            MetalRenderConfig config = MetalRenderClient.getConfig();
            boolean wantFaceCull = config != null && config.enableCameraFacingCulling;
            if (wantFaceCull != lastFaceCullApplied) {
                NativeBridge.nSetCameraFacingCulling(wantFaceCull);
                lastFaceCullApplied = wantFaceCull;
            }
        }
        if (NativeBridge.isLibLoaded()) {
            int wantRenderDistBlocks = Minecraft.getInstance().options.getEffectiveRenderDistance() * 16;
            if (wantRenderDistBlocks != lastRenderDistApplied) {
                NativeBridge.nSetRenderDistance(wantRenderDistBlocks);
                lastRenderDistApplied = wantRenderDistBlocks;
            }
        }
        if (texturesReady) {
            long blockAtlas = textureManager.getBlockAtlasTexture();
            if (blockAtlas != 0 && blockAtlas != lastAtlasApplied) {
                renderer.bindTexture(blockAtlas, 0);
                lastAtlasApplied = blockAtlas;
            }
            long lightmap = textureManager.getLightmapTexture();
            if (lightmap != 0 && lightmap != lastLightmapApplied) {
                renderer.bindTexture(lightmap, 1);
                lastLightmapApplied = lightmap;
            }
        }
        NativeBridge.nSetReuseTerrainFrame(false);
        try {
            net.minecraft.client.Minecraft fmc = net.minecraft.client.Minecraft.getInstance();
            net.minecraft.world.entity.Entity fce = fmc.getCameraEntity();
            net.minecraft.world.phys.Vec3 look = fce != null ? fce.getViewVector(1.0f) : null;
            com.pebbles_boon.metalrender.render.far.FarTerrainManager.get().setView(projectionMatrix.m11(),
                    projectionMatrix.m00(), fmc.getWindow().getHeight(), look != null ? (float) look.x : 0.0f,
                    look != null ? (float) look.z : 1.0f);
            com.pebbles_boon.metalrender.render.far.FarTerrainManager.get().frame(cameraX, cameraY, cameraZ);
        } catch (Throwable t) {
            MetalLogger.warn("far terrain frame failed: %s", t.toString());
        }
        externalIndexBuffer = 0;
        long frameCtx = external ? 1L : renderer.frameCtx();
        if (frameCtx != 0) {
            if (MetalRenderClient.getConfig().enableMetalRendering) {
                long inhousePipeline = external ? 0 : renderer.getBackend().getInhousePipelineHandle();
                if (inhousePipeline != 0) {
                    NativeBridge.nSetPipelineState(frameCtx, inhousePipeline);
                    lastPipelineApplied = inhousePipeline;
                }
                float skyFactor = resolveSkyLightFactor(camera, tickDelta);
                if (Float.floatToRawIntBits(skyFactor) != Float.floatToRawIntBits(lastSkyApplied)) {
                    NativeBridge.nSetSkyBrightness(frameCtx, skyFactor);
                    lastSkyApplied = skyFactor;
                }

                try {
                    if (fogR != lastFogAppliedR || fogG != lastFogAppliedG || fogB != lastFogAppliedB
                            || fogEnvStart != lastFogAppliedEnvStart || fogEnvEnd != lastFogAppliedEnvEnd
                            || fogRenderStart != lastFogAppliedRenderStart || fogRenderEnd != lastFogAppliedRenderEnd) {
                        NativeBridge.nSetFog(fogR, fogG, fogB,
                                fogEnvStart, fogEnvEnd, fogRenderStart, fogRenderEnd);
                        lastFogAppliedR = fogR;
                        lastFogAppliedG = fogG;
                        lastFogAppliedB = fogB;
                        lastFogAppliedEnvStart = fogEnvStart;
                        lastFogAppliedEnvEnd = fogEnvEnd;
                        lastFogAppliedRenderStart = fogRenderStart;
                        lastFogAppliedRenderEnd = fogRenderEnd;
                    }
                } catch (Exception ignored) {
                }
                if (argumentBufferHandle == 0 && meshShaderBackend != null &&
                        meshShaderBackend.areMeshShadersAvailable() &&
                        NativeBridge.isLibLoaded()) {
                    long handle0 = renderer.getBackend().getDeviceHandle();
                    if (handle0 != 0) {
                        argumentBufferHandle = NativeBridge.nCreateBuffer(handle0,
                                subChunkUploadCapacity * 16,
                                NativeMemory.STORAGE_MODE_SHARED);
                    }
                }
                long ibHandle = chunkMesher.getGlobalIndexBuffer();
                if (external) {
                    externalIndexBuffer = ibHandle;
                    if (CustomChunkMesher.tiersActive()) {
                        NativeBridge.nTerrainPrepare();
                    }
                } else if (ibHandle != 0) {
                    long drawPrepStart = System.nanoTime();
                    int drawn = NativeBridge.nDrawAllVisibleChunks(frameCtx, ibHandle);
                    long nativeNs = System.nanoTime() - drawPrepStart;
                    lastNativeDrawPrepMs = nativeNs / 1_000_000.0;
                    MetalRenderProfiler.getInstance().recordNativeDrawPrepTime(nativeNs);
                    lastDrawnChunkCount = drawn;
                    MetalRenderProfiler.getInstance().incrementChunksDrawn(drawn);
                    if (frameCount < 10 || frameCount % 1000 == 0) {
                        MetalLogger.debug("frame %d: drew %d chunks",
                                frameCount, lastDrawnChunkCount);
                    }
                } else {
                    lastDrawnChunkCount = 0;
                }
            }
        }
        long javaRenderNs = System.nanoTime() - javaRenderStart;
        lastJavaRenderMs = javaRenderNs / 1_000_000.0;
        MetalRenderProfiler.getInstance().recordJavaRenderTime(javaRenderNs);
    }

    private static void extractFrustumPlanes(Matrix4f vp, float[] out) {
        out[0] = vp.m30() + vp.m00();
        out[1] = vp.m31() + vp.m01();
        out[2] = vp.m32() + vp.m02();
        out[3] = vp.m33() + vp.m03();
        normalizePlane(out, 0);
        out[4] = vp.m30() - vp.m00();
        out[5] = vp.m31() - vp.m01();
        out[6] = vp.m32() - vp.m02();
        out[7] = vp.m33() - vp.m03();
        normalizePlane(out, 4);
        out[8] = vp.m30() + vp.m10();
        out[9] = vp.m31() + vp.m11();
        out[10] = vp.m32() + vp.m12();
        out[11] = vp.m33() + vp.m13();
        normalizePlane(out, 8);
        out[12] = vp.m30() - vp.m10();
        out[13] = vp.m31() - vp.m11();
        out[14] = vp.m32() - vp.m12();
        out[15] = vp.m33() - vp.m13();
        normalizePlane(out, 12);
        out[16] = vp.m30() + vp.m20();
        out[17] = vp.m31() + vp.m21();
        out[18] = vp.m32() + vp.m22();
        out[19] = vp.m33() + vp.m23();
        normalizePlane(out, 16);
        out[20] = vp.m30() - vp.m20();
        out[21] = vp.m31() - vp.m21();
        out[22] = vp.m32() - vp.m22();
        out[23] = vp.m33() - vp.m23();
        normalizePlane(out, 20);
    }

    private static float resolveSkyLightFactor(Camera camera, float tickDelta) {
        if (camera == null || skyLightLookupFailed) {
            return 1.0f;
        }
        Object attributeProbe = camera.attributeProbe();
        if (attributeProbe == null) {
            return 1.0f;
        }
        try {
            java.lang.reflect.Field factorField = skyLightFactorField;
            java.lang.reflect.Method getValueMethod = skyLightProbeGetValueMethod;
            if (factorField == null || getValueMethod == null) {
                Class<?> attributesClass = Class.forName(
                        "net.minecraft.world.attribute.EnvironmentAttributes");
                factorField = attributesClass.getField("SKY_LIGHT_FACTOR");
                getValueMethod = attributeProbe.getClass().getMethod(
                        "getValue", factorField.getType(), float.class);
                skyLightFactorField = factorField;
                skyLightProbeGetValueMethod = getValueMethod;
            }
            Object value = getValueMethod.invoke(attributeProbe,
                    factorField.get(null), tickDelta);
            if (value instanceof Number number) {
                return number.floatValue();
            }
        } catch (ReflectiveOperationException | RuntimeException ignored) {
            skyLightLookupFailed = true;
        }
        return 1.0f;
    }

    private static void normalizePlane(float[] planes, int offset) {
        float a = planes[offset], b = planes[offset + 1], c = planes[offset + 2];
        float len = (float) Math.sqrt(a * a + b * b + c * c);
        if (len > 0.0f) {
            float invLen = 1.0f / len;
            planes[offset] *= invLen;
            planes[offset + 1] *= invLen;
            planes[offset + 2] *= invLen;
            planes[offset + 3] *= invLen;
        }
    }

    public void endFrame(java.util.List<net.minecraft.client.renderer.state.level.BlockBreakingRenderState> breakingStates,
            java.util.List<net.minecraft.client.renderer.blockentity.state.BlockEntityRenderState> blockEntityStates) {
        MetalRenderer renderer = MetalRenderClient.getRenderer();
        if (renderer == null || !renderer.isAvailable())
            return;
        long frameCtx = renderer.frameCtx();
        if (frameCtx != 0) {
            boolean inWater = false;
            Minecraft mc = Minecraft.getInstance();
            net.minecraft.client.Camera camera = null;
            float tickDelta = 0.0f;
            if (mc != null) {
                if (mc.getCameraEntity() != null) {
                    inWater = mc.getCameraEntity().isUnderWater();
                }
                try {
                    camera = mc.gameRenderer.mainCamera();
                    tickDelta = mc.getDeltaTracker().getGameTimeDeltaPartialTick(true);
                } catch (Exception ignored) {
                }
            }
            entityRenderer.renderCapturedEntities(frameCtx, inWater, breakingStates, blockEntityStates);
            if (camera != null) {
                try {
                    cloudRenderer.render(frameCtx, camera, tickDelta);
                } catch (Exception ignored) {
                }
                try {
                    weatherRenderer.render(frameCtx, camera, tickDelta);
                } catch (Exception ignored) {
                }
            }
            NativeBridge.nDrawDeferredWaterPass(frameCtx);
            NativeBridge.nDrawOITPass(frameCtx);
            particleRenderer.render(frameCtx);
            renderBlockOutline(frameCtx);
        }
        renderer.endFrame();
        frameCount++;
    }

    private static boolean levelLoading() {
        Minecraft mc = Minecraft.getInstance();
        return mc == null || mc.player == null;
    }

    public void renderTerrainOpaque(com.mojang.renderpearl.api.commands.RenderPass existing) {
        long ib = externalIndexBuffer;
        if (ib == 0 || !metalActive() || levelLoading()) {
            return;
        }
        final com.pebbles_boon.metalrender.api.ShaderHost host = activeHost();
        if (host != null) {
            host.beforeTerrainOpaque();
        }
        drawInBackendPass("metalrender_terrain", existing, (encoder, width, height) -> {
            long drawPrepStart = System.nanoTime();
            long pso = host != null ? host.terrainPipelineOverride(com.pebbles_boon.metalrender.api.ShaderHost.PASS_OPAQUE) : 0L;
            if (host != null) {
                host.onTerrainEncoder(encoder, com.pebbles_boon.metalrender.api.ShaderHost.PASS_OPAQUE, width, height);
            }
            int drawn = pso != 0L ? NativeBridge.nTerrainExternalDrawEx(encoder, ib, width, height, pso)
                    : NativeBridge.nTerrainExternalDraw(encoder, ib, width, height);
            long nativeNs = System.nanoTime() - drawPrepStart;
            lastNativeDrawPrepMs = nativeNs / 1_000_000.0;
            MetalRenderProfiler.getInstance().recordNativeDrawPrepTime(nativeNs);
            lastDrawnChunkCount = drawn;
            MetalRenderProfiler.getInstance().incrementChunksDrawn(drawn);
            if (frameCount < 10 || frameCount % 1000 == 0) {
                MetalLogger.debug("frame %d: drew %d chunks (backend)", frameCount, drawn);
            }
        });
        if (FarTerrainManager.get().isRunning()) {
            drawInBackendPass("metalrender_far_terrain", existing, NativeBridge::nFarExternalDraw);
        }
        if (host != null) {
            host.afterTerrainOpaque();
        }
    }

    private static com.pebbles_boon.metalrender.api.ShaderHost activeHost() {
        com.pebbles_boon.metalrender.api.ShaderHost h = com.pebbles_boon.metalrender.api.MetalRenderApi.getShaderHost();
        return h != null && h.isActive() ? h : null;
    }

    public int renderShadowTerrain(com.pebbles_boon.metalrender.api.ShadowContext ctx, long nativeEncoder) {
        com.pebbles_boon.metalrender.api.ShaderHost host = activeHost();
        if (host == null || ctx == null || nativeEncoder == 0 || !metalActive() || levelLoading()) {
            return 0;
        }
        long pso = host.terrainPipelineOverride(com.pebbles_boon.metalrender.api.ShaderHost.PASS_OPAQUE);
        return NativeBridge.nTerrainShadowDraw(nativeEncoder, ctx.lightView(), ctx.lightProjection(), pso);
    }

    public void renderTerrainTranslucent(com.mojang.renderpearl.api.commands.RenderPass existing) {
        if (externalIndexBuffer == 0 || !metalActive() || levelLoading()) {
            return;
        }
        final com.pebbles_boon.metalrender.api.ShaderHost host = activeHost();
        if (host == null) {
            drawInBackendPass("metalrender_water", existing, NativeBridge::nWaterExternalDraw);
            return;
        }
        host.beforeTerrainTranslucent();
        long pso = host.terrainPipelineOverride(com.pebbles_boon.metalrender.api.ShaderHost.PASS_TRANSLUCENT);
        drawInBackendPass("metalrender_water", existing, (encoder, width, height) -> {
            host.onTerrainEncoder(encoder, com.pebbles_boon.metalrender.api.ShaderHost.PASS_TRANSLUCENT, width, height);
            if (pso != 0L) {
                NativeBridge.nWaterExternalDrawEx(encoder, width, height, pso);
            } else {
                NativeBridge.nWaterExternalDraw(encoder, width, height);
            }
        });
        host.afterTerrainTranslucent();
    }

    public void endFrameExternal() {
        externalIndexBuffer = 0;
        if (NativeBridge.isLibLoaded()) {
            NativeBridge.nExternalFrameEnd();
        }
        frameCount++;
    }

    private interface ExternalDraw {
        void draw(long encoder, int width, int height);
    }

    private void drawInBackendPass(String label, com.mojang.renderpearl.api.commands.RenderPass existing,
            ExternalDraw draw) {
        if (existing != null) {
            runBackendDraw(existing, label, draw);
            return;
        }
        Minecraft mc = Minecraft.getInstance();
        com.mojang.blaze3d.pipeline.RenderTarget target = mc != null ? mc.gameRenderer.mainRenderTarget() : null;
        if (target == null || target.getColorTextureView() == null) {
            return;
        }
        try (com.mojang.renderpearl.api.commands.RenderPass pass = RenderSystem.getDevice().createCommandEncoder()
                .createRenderPass(() -> label, PassLayouts.of("metalrender_draw", target), target.getColorTextureView(), java.util.Optional.empty(),
                        target.getDepthTextureView(), java.util.OptionalDouble.empty())) {
            runBackendDraw(pass, label, draw);
        }
    }

    private void runBackendDraw(com.mojang.renderpearl.api.commands.RenderPass pass, String label,
            ExternalDraw draw) {
        Object backend = ((com.pebbles_boon.metalrender.sodium.mixins.accessor.RenderPassAccessor) (Object) pass)
                .metalrender$getBackend();
        if (!(backend instanceof com.pebbles_boon.metalrender.backend.metal.MetalRenderPassBackend metalPass)) {
            return;
        }
        boolean nearTerrain = "metalrender_terrain".equals(label);
        long encoder = metalPass.nativeRenderEncoder(nearTerrain);
        if (encoder == 0) {
            return;
        }
        draw.draw(encoder, metalPass.targetWidth(), metalPass.targetHeight());
        if (nearTerrain && CustomChunkMesher.tiersActive()) {
            metalPass.finishTerrainDepthCapture();
        } else {
            metalPass.restoreNativeState();
        }
    }

    public MetalCloudRenderer getCloudRenderer() {
        return cloudRenderer;
    }

    public MetalWeatherRenderer getWeatherRenderer() {
        return weatherRenderer;
    }

    private void renderBlockOutline(long frameCtx) {
        try {
            Minecraft mc = Minecraft.getInstance();
            if (mc == null || mc.level == null || mc.hitResult == null ||
                    mc.hitResult.getType() != HitResult.Type.BLOCK) {
                return;
            }
            BlockHitResult hit = (BlockHitResult) mc.hitResult;
            BlockPos pos = hit.getBlockPos();
            long posKey = pos.asLong();
            float bx = (float) (pos.getX() - frameCameraX);
            float by = (float) (pos.getY() - frameCameraY);
            float bz = (float) (pos.getZ() - frameCameraZ);
            int lineVertexCount;
            int drawVertexCount;
            int scalarCount;
            if (posKey == outlineCachePos && outlineLocalCount > 0
                    && mc.level.getBlockState(pos) == outlineCacheState) {
                lineVertexCount = outlineLocalCount;
                drawVertexCount = outlineCacheCount;
                scalarCount = lineVertexCount * 3;
                if (outlineVerts.length < scalarCount) {
                    outlineVerts = new float[Math.max(scalarCount, outlineVerts.length * 2)];
                }
                float[] local = outlineLocalVerts;
                float[] out = outlineVerts;
                int vi = 0;
                for (int i = 0; i < scalarCount; i += 3) {
                    out[vi++] = local[i] + bx;
                    out[vi++] = local[i + 1] + by;
                    out[vi++] = local[i + 2] + bz;
                }
            } else {
                BlockState state = mc.level.getBlockState(pos);
                if (state.isAir() || !mc.level.getWorldBorder().isWithinBounds(pos)) {
                    return;
                }

                CollisionContext context = mc.getCameraEntity() != null
                        ? CollisionContext.of(mc.getCameraEntity())
                        : CollisionContext.empty();
                VoxelShape shape = state.getShape(mc.level, pos, context);
                if (shape.isEmpty()) {
                    return;
                }

                outlineEdges.clear();
                shape.forAllEdges((x0, y0, z0, x1, y1, z1) -> outlineEdges.add(new float[] {
                        (float) x0, (float) y0, (float) z0,
                        (float) x1, (float) y1, (float) z1
                }));
                if (outlineEdges.isEmpty()) {
                    return;
                }

                lineVertexCount = outlineEdges.size() * 2;
                drawVertexCount = outlineEdges.size() * 6;
                scalarCount = lineVertexCount * 3;
                if (outlineLocalVerts.length < scalarCount) {
                    outlineLocalVerts = new float[Math.max(scalarCount, outlineLocalVerts.length * 2)];
                }
                int li = 0;
                for (float[] edge : outlineEdges) {
                    outlineLocalVerts[li++] = edge[0];
                    outlineLocalVerts[li++] = edge[1];
                    outlineLocalVerts[li++] = edge[2];
                    outlineLocalVerts[li++] = edge[3];
                    outlineLocalVerts[li++] = edge[4];
                    outlineLocalVerts[li++] = edge[5];
                }
                outlineLocalCount = lineVertexCount;
                outlineCachePos = posKey;
                outlineCacheCount = drawVertexCount;
                outlineCacheState = state;
                if (outlineVerts.length < scalarCount) {
                    outlineVerts = new float[Math.max(scalarCount, outlineVerts.length * 2)];
                }
                float[] local = outlineLocalVerts;
                float[] out = outlineVerts;
                int vi = 0;
                for (int i = 0; i < scalarCount; i += 3) {
                    out[vi++] = local[i] + bx;
                    out[vi++] = local[i + 1] + by;
                    out[vi++] = local[i + 2] + bz;
                }
            }

            int dataLen = scalarCount * Float.BYTES;
            if (outlineDirectBuf == null || outlineDirectBuf.capacity() < dataLen) {
                outlineDirectBuf = java.nio.ByteBuffer.allocateDirect(Math.max(dataLen, 4096))
                        .order(java.nio.ByteOrder.nativeOrder());
            }
            outlineDirectBuf.clear();
            outlineDirectBuf.limit(dataLen);
            java.nio.FloatBuffer fb = outlineDirectBuf.asFloatBuffer();
            fb.put(outlineVerts, 0, scalarCount);
            outlineDirectBuf.position(0);
            MetalRenderer renderer = MetalRenderClient.getRenderer();
            if (renderer == null) {
                return;
            }
            long device = renderer.getBackend().getDeviceHandle();
            if (outlineBufferHandle == 0 || dataLen > outlineBufferSize) {
                if (outlineBufferHandle != 0) {
                    NativeBridge.nDestroyBuffer(outlineBufferHandle);
                }
                outlineBufferHandle = NativeBridge.nCreateBuffer(
                        device, dataLen, NativeMemory.STORAGE_MODE_SHARED);
                outlineBufferSize = dataLen;
            }
            NativeBridge.nUploadBufferDataDirect(outlineBufferHandle, outlineDirectBuf, 0, dataLen);
            NativeBridge.nSetDebugColor(frameCtx, 0.0f, 0.0f, 0.0f, 0.4f);
            NativeBridge.nDrawTriangleBuffer(frameCtx, outlineBufferHandle, drawVertexCount);
        } catch (Exception e) {
            MetalLogger.error("[blockoutline] eww: %s", e.getMessage());
        }
    }

    private int outlineBufferSize = 0;

    private final it.unimi.dsi.fastutil.longs.LongOpenHashSet pendingBuildSet = new it.unimi.dsi.fastutil.longs.LongOpenHashSet();
    private final it.unimi.dsi.fastutil.longs.LongArrayList sortedBuildList = new it.unimi.dsi.fastutil.longs.LongArrayList();
    private final it.unimi.dsi.fastutil.longs.LongOpenHashSet urgentEditSet = new it.unimi.dsi.fastutil.longs.LongOpenHashSet();
    private final java.util.Set<Long> lightUpdates = java.util.concurrent.ConcurrentHashMap.newKeySet();
    private static final int URGENT_EDIT_MAX_PER_FRAME = 32;
    private long[] sortKeyScratch = new long[1024];
    private final it.unimi.dsi.fastutil.longs.LongArrayList sortReorderScratch = new it.unimi.dsi.fastutil.longs.LongArrayList();
    private boolean sortedListDirty = true;
    private int lastSortedSize = 0;
    private int consecutiveHighMeshMsFrames = 0;
    private int consecutiveCoolMeshMsFrames = 0;
    private boolean textureBackoffActive = false;
    private int framesSinceLastSort = 0;
    private float cachedForwardX = 0, cachedForwardZ = 1;
    private int lastScanPlayerCX = Integer.MIN_VALUE, lastScanPlayerCZ = Integer.MIN_VALUE;
    private int lastSortedPlayerCX = Integer.MIN_VALUE, lastSortedPlayerCZ = Integer.MIN_VALUE;
    private int lastScanRenderDist = -1;
    private int turnPriorityFrames = 0;
    private int remainingPrioritizedBuilds = PRIORITIZED_BUILD_STREAK_LIMIT;
    private int cachedThermalState = 0;
    private int lodRefreshCursor = 0;
    private int lodRefreshPlayerCX = Integer.MIN_VALUE;
    private int lodRefreshPlayerCZ = Integer.MIN_VALUE;
    private int lodRefreshThermalBias = Integer.MIN_VALUE;
    private int lodRefreshMeshGen = Integer.MIN_VALUE;
    private int lodRingPlayerCX = Integer.MIN_VALUE;
    private int lodRingPlayerCZ = Integer.MIN_VALUE;
    private int lodRingMeshGen = Integer.MIN_VALUE;
    private int lodRingThermalBias = Integer.MIN_VALUE;
    private double lodRingPlayerX = Double.NaN;
    private double lodRingPlayerZ = Double.NaN;
    private double lodRefreshPlayerX = Double.NaN;
    private double lodRefreshPlayerZ = Double.NaN;
    private int lodRingCursor;
    private boolean lodRingBacklog = false;
    private final it.unimi.dsi.fastutil.longs.LongOpenHashSet lodRingBoostKeys = new it.unimi.dsi.fastutil.longs.LongOpenHashSet();
    private final it.unimi.dsi.fastutil.longs.LongArrayList pruneScratch = new it.unimi.dsi.fastutil.longs.LongArrayList(
            256);
    private final LodPolicy lodPolicy = new LodPolicy();

    private boolean scanDirty = true;

    private int lastResizeW = -1;
    private int lastResizeH = -1;
    private float lastAppliedScale = -1.0f;
    private boolean lastVanillaAO = true;
    private boolean vanillaAOTracked = false;

    private float fogR = 0.0f;
    private float fogG = 0.0f;
    private float fogB = 0.0f;
    private float fogEnvStart = com.pebbles_boon.metalrender.render.fog.VanillaFog.NO_FOG_DIST;
    private float fogEnvEnd = com.pebbles_boon.metalrender.render.fog.VanillaFog.NO_FOG_DIST;
    private float fogRenderStart = com.pebbles_boon.metalrender.render.fog.VanillaFog.NO_FOG_DIST;
    private float fogRenderEnd = com.pebbles_boon.metalrender.render.fog.VanillaFog.NO_FOG_DIST;

    public void setFogState(com.pebbles_boon.metalrender.render.fog.VanillaFog.FogState fog) {
        if (fog == null || !fog.isFinite()) {
            return;
        }
        fogR = fog.r();
        fogG = fog.g();
        fogB = fog.b();
        fogEnvStart = fog.envStart();
        fogEnvEnd = fog.envEnd();
        fogRenderStart = fog.renderStart();
        fogRenderEnd = fog.renderEnd();
    }

    public String describeFogState() {
        return String.format(java.util.Locale.ROOT,
                "metal fog rgb=(%.3f,%.3f,%.3f) env=[%.1f,%.1f] render=[%.1f,%.1f]",
                fogR, fogG, fogB, fogEnvStart, fogEnvEnd, fogRenderStart, fogRenderEnd);
    }

    private final long[] lodRecencyKeys = new long[LOD_RECENCY_SCRATCH_SIZE];
    private final int[] lodRecencyFrames = new int[LOD_RECENCY_SCRATCH_SIZE];
    private final it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap lodRecencyAgeMap = new it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap(
            LOD_RECENCY_SCRATCH_SIZE);
    private boolean lodRecencyNativeEnabled;
    private int lodRecencyPullCounter;
    private int lodDiagScanCounter;

    private static final class LodCandidate {
        final long key;
        final float impact;
        final int chunkX, chunkY, chunkZ;
        final int targetTier;

        LodCandidate(long key, float impact, int chunkX, int chunkY, int chunkZ,
                int targetTier) {
            this.key = key;
            this.impact = impact;
            this.chunkX = chunkX;
            this.chunkY = chunkY;
            this.chunkZ = chunkZ;
            this.targetTier = targetTier;
        }
    }

    private static final class PendingBuildCandidate {
        final long key;
        final int index;
        final int chunkX;
        final int chunkY;
        final int chunkZ;
        final int chunkDist;

        PendingBuildCandidate(long key, int index, int chunkX, int chunkY,
                int chunkZ, int chunkDist) {
            this.key = key;
            this.index = index;
            this.chunkX = chunkX;
            this.chunkY = chunkY;
            this.chunkZ = chunkZ;
            this.chunkDist = chunkDist;
        }
    }

    private final it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap gpuLodWishes =
            new it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap();
    private final int[] gpuLodRequestBuf = new int[4 * 512];

    private static boolean gpuLodWishesMissing;

    private void refreshGpuLodWishes() {
        if (gpuLodWishesMissing) {
            return;
        }
        try {
            NativeBridge.nArenaSetLodRings(CustomChunkMesher.lodNearRing(), CustomChunkMesher.lodMidRing());
            int n = NativeBridge.nArenaPollLodRequests(gpuLodRequestBuf);
            if (n <= 0) {
                return;
            }
            gpuLodWishes.clear();
            for (int i = 0; i < n; i++) {
                int b = i * 4;
                gpuLodWishes.put(packChunkKey(gpuLodRequestBuf[b], gpuLodRequestBuf[b + 1], gpuLodRequestBuf[b + 2]),
                        gpuLodRequestBuf[b + 3]);
            }
        } catch (UnsatisfiedLinkError missing) {
            gpuLodWishesMissing = true;
        } catch (Throwable ignored) {
        }
    }

    private int gpuLodWish(int cx, int cy, int cz, int fallback) {
        if (gpuLodWishes.isEmpty()) {
            return fallback;
        }
        return gpuLodWishes.getOrDefault(packChunkKey(cx, cy, cz), fallback);
    }

    private static boolean gpuSeenAgeMissing;

    private static boolean gpuSeenRecently(int cx, int cy, int cz) {
        if (gpuSeenAgeMissing) {
            return true;
        }
        int age;
        try {
            age = NativeBridge.nArenaSeenAge(cx, cy, cz);
        } catch (UnsatisfiedLinkError missing) {
            gpuSeenAgeMissing = true;
            return true;
        } catch (Throwable t) {
            return true;
        }
        return age < 0 || age <= 8;
    }

    private static long packChunkKey(int cx, int cy, int cz) {
        return ((long) (cx & 0x3FFFFF) << 42) | ((long) (cy & 0xFFFFF) << 22) |
                (cz & 0x3FFFFF);
    }

    private static int unpackChunkX(long key) {
        int chunkX = (int) ((key >> 42) & 0x3FFFFF);
        if ((chunkX & 0x200000) != 0) {
            chunkX |= ~0x3FFFFF;
        }
        return chunkX;
    }

    private static int unpackChunkY(long key) {
        int chunkY = (int) ((key >> 22) & 0xFFFFF);
        if ((chunkY & 0x80000) != 0) {
            chunkY |= ~0xFFFFF;
        }
        return chunkY;
    }

    private static int unpackChunkZ(long key) {
        int chunkZ = (int) (key & 0x3FFFFF);
        if ((chunkZ & 0x200000) != 0) {
            chunkZ |= ~0x3FFFFF;
        }
        return chunkZ;
    }

    private void buildPendingChunkMeshes(Minecraft mc) {
        if (mc.player == null || mc.level == null) {
            return;
        }
        if (mc.gui.overlay() != null) {
            return;
        }
        if (mc.player != null) {
            float yaw = mc.player.getYRot();
            float nextForwardX = (float) -Math.sin(Math.toRadians(yaw));
            float nextForwardZ = (float) Math.cos(Math.toRadians(yaw));
            float turnDot = cachedForwardX * nextForwardX + cachedForwardZ * nextForwardZ;
            cachedForwardX = nextForwardX;
            cachedForwardZ = nextForwardZ;
            if (turnDot < BUILD_SORT_REORDER_DOT_THRESHOLD) {
                if (turnPriorityFrames == 0) {
                    if (!pendingBuildSet.isEmpty()) {
                        sortedListDirty = true;
                    }
                    turnPriorityFrames = TURN_PRIORITY_SCAN_FRAMES;
                    scanFrontierRing = HOT_LOAD_REBUILD_RANGE + 1;
                    scanFrameCounter = 0;
                }
            }
        }
        long scanGateNs = System.nanoTime();
        boolean scanDue = scanGateNs - lastScanCallNs >= SCAN_MIN_INTERVAL_NS
                || scanDirty
                || mc.player == null
                || mc.player.chunkPosition().x() != lastScanPlayerCX
                || mc.player.chunkPosition().z() != lastScanPlayerCZ;
        if (scanDue && (pendingBuildSet.size() < CHUNK_SCAN_SATURATED_THRESHOLD ||
                (frameCount & 1) == 0)) {
            long scanStart = scanGateNs;
            lastScanCallNs = scanGateNs;
            scanNowNs = scanGateNs;
            scanForPendingChunks(mc);
            long scanNs = System.nanoTime() - scanStart;
            lastScanMs = scanNs / 1_000_000.0;
            MetalRenderProfiler.getInstance().recordScanTime(scanNs);
        }
        if (mc.player != null) {
            drainLightSectionRebuilds();
            int playerChunkX = mc.player.chunkPosition().x();
            int playerChunkZ = mc.player.chunkPosition().z();
            int playerSectionY = mc.player.getBlockY() >> 4;
            boolean turnBurstActive = turnPriorityFrames > 0;
            int mesherPending = chunkMesher.getPendingCount();
            int visibleBacklog = pendingBuildSet.size() + mesherPending;
            boolean fpsPriorityMode = MetalRenderClient.getConfig() != null &&
                    MetalRenderClient.getConfig().prioritizeFpsOverTps;
            long buildBudget = turnBurstActive ? CHUNK_TURN_BUILD_BURST_NS : CHUNK_BUILD_BUDGET_NS;
            int minBuilds = turnBurstActive ? MIN_CHUNK_TURN_BUILDS_PER_FRAME
                    : MIN_CHUNK_BUILDS_PER_FRAME;
            int highPrioritySubmissions = turnBurstActive ? TURN_HIGH_PRIORITY_SUBMISSIONS_PER_PASS
                    : BASE_HIGH_PRIORITY_SUBMISSIONS_PER_PASS;
            if (mesherPending >= CHUNK_SCAN_SATURATED_THRESHOLD) {
                buildBudget = Math.min(buildBudget, CHUNK_SATURATED_BUILD_BUDGET_NS);
                minBuilds = Math.min(minBuilds, MIN_CHUNK_SATURATED_BUILDS_PER_FRAME);
                highPrioritySubmissions = Math.min(highPrioritySubmissions,
                        SATURATED_HIGH_PRIORITY_SUBMISSIONS_PER_PASS);
            } else if (visibleBacklog >= CHUNK_BACKLOG_HEAVY_THRESHOLD) {
                buildBudget = Math.max(buildBudget, CHUNK_HEAVY_BACKLOG_BUILD_BURST_NS);
                minBuilds = Math.max(minBuilds, MIN_CHUNK_HEAVY_BACKLOG_BUILDS_PER_FRAME);
                highPrioritySubmissions = Math.max(highPrioritySubmissions,
                        HEAVY_BACKLOG_HIGH_PRIORITY_SUBMISSIONS_PER_PASS);
            } else if (visibleBacklog >= CHUNK_BACKLOG_PRESSURE_THRESHOLD) {
                buildBudget = Math.max(buildBudget, CHUNK_BACKLOG_BUILD_BURST_NS);
                minBuilds = Math.max(minBuilds, MIN_CHUNK_BACKLOG_BUILDS_PER_FRAME);
                highPrioritySubmissions = Math.max(highPrioritySubmissions,
                        BACKLOG_HIGH_PRIORITY_SUBMISSIONS_PER_PASS);
            }
            if (fpsPriorityMode) {
                buildBudget = Math.max(buildBudget, CHUNK_BACKLOG_BUILD_BURST_NS);
                minBuilds = Math.max(
                        minBuilds, MIN_CHUNK_BACKLOG_BUILDS_PER_FRAME);
                highPrioritySubmissions = Math.max(
                        highPrioritySubmissions,
                        BACKLOG_HIGH_PRIORITY_SUBMISSIONS_PER_PASS);
            }
            drainUrgentBlockEdits();
            buildFromPendingSet(playerChunkX, playerSectionY, playerChunkZ,
                    buildBudget, minBuilds, highPrioritySubmissions);

            if (turnPriorityFrames > 0) {
                turnPriorityFrames--;
            }
        }
    }

    private int scanFrameCounter = 0;
    private int scanFrontierRing = 0;
    private long lastFullRescanNs = 0L;

    private static final long SCAN_MIN_INTERVAL_NS = 16_000_000L;
    private long lastScanCallNs;
    private long scanNowNs;

    private void scanForPendingChunks(Minecraft mc) {
        ClientLevel world = mc.level;
        if (world == null)
            return;
        if (mc.player == null)
            return;
        int renderDist = mc.options.renderDistance().get();
        int mesherPending = chunkMesher.getPendingCount();
        int visibleBacklog = pendingBuildSet.size() + mesherPending;
        boolean scanPressured = visibleBacklog >= CHUNK_SCAN_PRESSURE_THRESHOLD;
        boolean scanSaturated = visibleBacklog >= CHUNK_SCAN_SATURATED_THRESHOLD;
        int closeRange = Math.min(HOT_LOAD_REBUILD_RANGE, renderDist);
        if (scanSaturated) {
            closeRange = Math.min(closeRange, SATURATED_CLOSE_SCAN_RANGE);
        } else if (scanPressured) {
            closeRange = Math.min(closeRange, PRESSURED_CLOSE_SCAN_RANGE);
        }
        int playerChunkX = mc.player.chunkPosition().x();
        int playerChunkZ = mc.player.chunkPosition().z();
        int playerSectionY = mc.player.getBlockY() >> 4;
        if (scanSaturated) {
            if ((frameCount % 10) == 0) {
                int keep = Math.max(closeRange,
                        scanFrontierRing + NORMAL_FRONTIER_RING_SCAN_SPAN);
                trimPendingBuildSet(playerChunkX, playerChunkZ, keep);
                visibleBacklog = pendingBuildSet.size() + mesherPending;
                scanPressured = visibleBacklog >= CHUNK_SCAN_PRESSURE_THRESHOLD;
                scanSaturated = visibleBacklog >= CHUNK_SCAN_SATURATED_THRESHOLD;
            }
        }
        boolean playerMovedChunk = (playerChunkX != lastScanPlayerCX || playerChunkZ != lastScanPlayerCZ);
        boolean renderDistChanged = (renderDist != lastScanRenderDist);
        if (playerMovedChunk || renderDistChanged) {
            lastScanPlayerCX = playerChunkX;
            lastScanPlayerCZ = playerChunkZ;
            lastScanRenderDist = renderDist;
            sortedListDirty = true;
            if (renderDistChanged) {
                pendingBuildSet.clear();
                scanRingsInRange(world, playerChunkX, playerChunkZ, playerSectionY, 0,
                        closeRange);
                scanFrontierRing = closeRange + 1;
                scanFrameCounter = 0;
            } else {
                scanRingsInRange(world, playerChunkX, playerChunkZ, playerSectionY, 0,
                        closeRange);
                scanFrontierRing = closeRange + 1;
            }
        }
        long nowNs = System.nanoTime();
        boolean fullRescanDue = lastFullRescanNs == 0L ||
                nowNs - lastFullRescanNs >= FULL_RENDERDIST_RESCAN_INTERVAL_NS;
        scanFrameCounter++;
        if (fullRescanDue) {
            scanRingsInRange(world, playerChunkX, playerChunkZ, playerSectionY, 0,
                    closeRange);
            lastFullRescanNs = nowNs;
            scanFrameCounter = 0;
            scanFrontierRing = closeRange + 1;
            scanDirty = false;
        } else {
            boolean queuePressure = !pendingBuildSet.isEmpty() || chunkMesher.getPendingCount() > 0;
            boolean needScan = scanDirty || playerMovedChunk || queuePressure;
            boolean idleFrontierDue = !needScan && (scanFrameCounter % 8 == 0)
                    && scanFrontierRing <= renderDist;
            if (!needScan && !idleFrontierDue) {
                if (turnPriorityFrames > 0 && !scanPressured) {
                    scanForwardSector(world, playerChunkX, playerChunkZ, playerSectionY,
                            renderDist);
                }
                return;
            }
            int closeRangeRescanInterval = queuePressure
                    ? ACTIVE_CLOSE_RANGE_RESCAN_INTERVAL
                    : IDLE_CLOSE_RANGE_RESCAN_INTERVAL;
            if (needScan && !playerMovedChunk &&
                    scanFrameCounter % closeRangeRescanInterval == 0) {
                scanRingsInRange(world, playerChunkX, playerChunkZ, playerSectionY, 0,
                        closeRange);
            }
            int frontierStart = Math.max(closeRange + 1, scanFrontierRing);
            int frontierSpan = NORMAL_FRONTIER_RING_SCAN_SPAN;
            if (scanSaturated) {
                frontierSpan = 1;
            } else if (scanPressured) {
                frontierSpan = Math.min(frontierSpan, 2);
            }
            int frontierEnd = Math.min(frontierStart + frontierSpan - 1, renderDist);
            if (frontierStart <= renderDist) {
                scanRingsInRange(world, playerChunkX, playerChunkZ, playerSectionY,
                        frontierStart, frontierEnd);
                scanFrontierRing = frontierEnd + 1;
                if (scanFrontierRing > renderDist) {
                    scanFrontierRing = closeRange + 1;
                }
            }
            scanDirty = false;
        }
        if (turnPriorityFrames > 0 && !scanPressured) {
            scanForwardSector(world, playerChunkX, playerChunkZ, playerSectionY,
                    renderDist);
        }
    }

    private void scanRingsInRange(ClientLevel world, int playerChunkX,
            int playerChunkZ, int playerSectionY,
            int startRing, int endRing) {
        for (int ring = startRing; ring <= endRing; ring++) {
            for (int dx = -ring; dx <= ring; dx++) {
                for (int dz = -ring; dz <= ring; dz++) {
                    if (ring > 0 && Math.abs(dx) < ring && Math.abs(dz) < ring)
                        continue;
                    int cx = playerChunkX + dx;
                    int cz = playerChunkZ + dz;
                    if (CIRCULAR_DISTANCE && !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                            playerChunkX, playerChunkZ, Minecraft.getInstance().options.renderDistance().get(), cx, cz)) continue;
                    queueChunkSectionsIfMissing(world, cx, cz, playerSectionY,
                            Math.max(Math.abs(dx), Math.abs(dz)));
                }
            }
        }
    }

    private void scanForwardSector(ClientLevel world, int playerChunkX,
            int playerChunkZ, int playerSectionY,
            int renderDist) {
        int startRing = Math.min(HOT_LOAD_REBUILD_RANGE, renderDist) + 1;
        scanForwardSector(world, playerChunkX, playerChunkZ, playerSectionY,
                startRing, renderDist);
    }

    private void scanForwardSector(ClientLevel world, int playerChunkX,
            int playerChunkZ, int playerSectionY,
            int startRing, int endRing) {
        float minForwardDotSq = TURN_PRIORITY_SCAN_COS_THRESHOLD * TURN_PRIORITY_SCAN_COS_THRESHOLD;
        for (int ring = startRing; ring <= endRing; ring++) {
            for (int dx = -ring; dx <= ring; dx++) {
                for (int dz = -ring; dz <= ring; dz++) {
                    if (ring > 0 && Math.abs(dx) < ring && Math.abs(dz) < ring) {
                        continue;
                    }
                    if (dx == 0 && dz == 0) {
                        continue;
                    }
                    if (CIRCULAR_DISTANCE && !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                            playerChunkX, playerChunkZ, Minecraft.getInstance().options.renderDistance().get(),
                            playerChunkX + dx, playerChunkZ + dz)) continue;
                    float forwardDot = dx * cachedForwardX + dz * cachedForwardZ;
                    if (forwardDot <= 0.0f) {
                        continue;
                    }
                    float distSq = (dx * dx) + (dz * dz);
                    if (forwardDot * forwardDot < distSq * minForwardDotSq) {
                        continue;
                    }
                    queueChunkSectionsIfMissing(world, playerChunkX + dx,
                            playerChunkZ + dz, playerSectionY, ring);
                }
            }
        }
    }

    private long lastTrimLogMs = 0;

    private void trimPendingBuildSet(int playerChunkX, int playerChunkZ,
            int keepRange) {
        if (pendingBuildSet.isEmpty()) {
            return;
        }
        boolean removed = false;
        it.unimi.dsi.fastutil.longs.LongIterator iterator = pendingBuildSet.iterator();
        while (iterator.hasNext()) {
            long key = iterator.nextLong();
            int chunkX = unpackChunkX(key);
            int chunkZ = unpackChunkZ(key);
            int dx = chunkX - playerChunkX;
            int dz = chunkZ - playerChunkZ;
            int chunkDistance = Math.max(Math.abs(dx), Math.abs(dz));
            if (chunkDistance <= keepRange || isInForwardPriorityCone(dx, dz)) {
                continue;
            }
            iterator.remove();
            removed = true;
        }
        if (removed) {
            sortedListDirty = true;
            long now = System.currentTimeMillis();
            if (now - lastTrimLogMs >= 2000) {
                lastTrimLogMs = now;
                MetalLogger.deepInfo(
                        "queue_trim: keep=%d player=[%d,%d] p=%d cp=%d m=%d",
                        keepRange, playerChunkX, playerChunkZ, pendingBuildSet.size(),
                        chunkMesher.getPendingCount(), chunkMesher.getMeshCount());
            }
        }
    }

    private int getScanVerticalRange(int chunkDistance) {
        if (chunkDistance <= HOT_LOAD_REBUILD_RANGE) {
            return Integer.MAX_VALUE;
        }
        if (chunkDistance < 16) {
            return MID_DISTANCE_SCAN_VERTICAL_RANGE;
        }
        if (chunkDistance < 24) {
            return FAR_DISTANCE_SCAN_VERTICAL_RANGE;
        }
        return EXTREME_DISTANCE_SCAN_VERTICAL_RANGE;
    }

    private final it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap scannedChunkStamps = new it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap();

    private void queueChunkSectionsIfMissing(ClientLevel world, int chunkX,
            int chunkZ, int playerSectionY,
            int chunkDistance) {
        var mc = Minecraft.getInstance();
        if (CIRCULAR_DISTANCE && mc.player != null && !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                mc.player.chunkPosition().x(), mc.player.chunkPosition().z(), mc.options.renderDistance().get(), chunkX, chunkZ)) return;
        LevelChunk chunk = world.getChunkSource().getChunkNow(chunkX, chunkZ);
        if (chunk == null) {
            if (MetalRenderConfig.isDeepDebugActive()) {
                MetalLogger.debug("scan_skip: chunk [%d,%d]", chunkX, chunkZ);
            }
            return;
        }
        LevelChunkSection[] sections = chunk.getSections();
        int maxVerticalRange = getScanVerticalRange(chunkDistance);
        long scanKey = ((long) chunkX << 32) ^ (chunkZ & 0xFFFFFFFFL);
        long scanEpoch = (scanNowNs + ((scanKey * 0x9E3779B97F4A7C15L) >>> 34)) >> 30;
        long scanStamp = (scanEpoch + (chunkMesher.getConnectivityGeneration() & 0xFFFFFFFFL)) * 0x9E3779B97F4A7C15L
                + System.identityHashCode(chunk) * 31L + playerSectionY * 1000003L + maxVerticalRange;
        if (scanStamp != 0L && scannedChunkStamps.get(scanKey) == scanStamp)
            return;
        boolean allMeshed = true;
        int highestNonAirSection = Integer.MIN_VALUE;
        if (maxVerticalRange != Integer.MAX_VALUE) {
            for (int sy = sections.length - 1; sy >= 0; sy--) {
                LevelChunkSection section = sections[sy];
                if (section != null && !section.hasOnlyAir()) {
                    highestNonAirSection = chunk.getSectionYFromSectionIndex(sy);
                    break;
                }
            }
        }
        for (int sy = 0; sy < sections.length; sy++) {
            LevelChunkSection section = sections[sy];
            if (section == null || section.hasOnlyAir())
                continue;
            int worldY = chunk.getSectionYFromSectionIndex(sy);
            if (maxVerticalRange != Integer.MAX_VALUE) {
                boolean withinVerticalWindow = Math.abs(worldY - playerSectionY) <= maxVerticalRange;
                boolean withinSurfaceBand = highestNonAirSection != Integer.MIN_VALUE &&
                        worldY >= highestNonAirSection - SURFACE_SECTION_EXTRA_DEPTH;
                if (!withinVerticalWindow && !withinSurfaceBand) {
                    continue;
                }
            }
            long sectionKey = packChunkKey(chunkX, worldY, chunkZ);
            if (pendingBuildSet.contains(sectionKey)) {
                allMeshed = false;
                continue;
            }
            if (!chunkMesher.hasMesh(chunkX, worldY, chunkZ)) {
                allMeshed = false;
                chunkMesher.noteSectionAvailable(chunkX, worldY, chunkZ);
                if (pendingBuildSet.add(sectionKey)) {
                    sortedListDirty = true;
                    if (MetalRenderConfig.isDeepDebugActive()) {
                        MetalLogger.debug(
                                "queue_add: chunk=[%d,%d,%d] dist=%d p=%d",
                                chunkX, worldY, chunkZ, chunkDistance, pendingBuildSet.size());
                    }
                }
            }
        }
        if (allMeshed && scanStamp != 0L) {
            if (scannedChunkStamps.size() > 50000)
                scannedChunkStamps.clear();
            scannedChunkStamps.put(scanKey, scanStamp);
        }
    }

    private int buildFromPendingSet(int playerChunkX, int playerSectionY,
            int playerChunkZ, long budgetNanos,
            int minBuilds, int highPrioritySubmissions) {
        if (pendingBuildSet.isEmpty())
            return 0;
        readinessCache.clear();
        lightReadinessCache.clear();
        int lightSkipped = 0;
        if (sortedListDirty) {
            int currentSize = pendingBuildSet.size();
            int sortInterval = currentSize > 25000 ? 30
                    : (currentSize > 15000 ? 20
                            : (currentSize > 5000 ? 10
                                    : (currentSize > 1000 ? 5 : 3)));
            int playerMovedSinceSort = Math.max(
                    Math.abs(playerChunkX - lastSortedPlayerCX),
                    Math.abs(playerChunkZ - lastSortedPlayerCZ));
            boolean shouldSort = turnPriorityFrames == TURN_PRIORITY_SCAN_FRAMES
                    || currentSize > lastSortedSize + 256
                    || currentSize < lastSortedSize * 3 / 4
                    || framesSinceLastSort >= sortInterval
                    || playerMovedSinceSort > 4
                    || sortedBuildList.isEmpty();
            if (shouldSort) {
                sortedBuildList.clear();
                sortedBuildList.addAll(pendingBuildSet);
                final int pcx = playerChunkX;
                final int pcy = playerSectionY;
                final int pcz = playerChunkZ;
                final float fwdX = cachedForwardX;
                final float fwdZ = cachedForwardZ;
                int n = sortedBuildList.size();
                if (sortKeyScratch.length < n) {
                    sortKeyScratch = new long[Math.max(n * 2, 1024)];
                }
                for (int i = 0; i < n; i++) {
                    long key = sortedBuildList.getLong(i);
                    int cx = unpackChunkX(key);
                    int cy = unpackChunkY(key);
                    int cz = unpackChunkZ(key);
                    float dot = (cx - pcx) * fwdX + (cz - pcz) * fwdZ;
                    int front = dot >= 0 ? 1 : 0;
                    int dist = Math.abs(cx - pcx) + Math.abs(cz - pcz);
                    int vd = Math.abs(cy - pcy);
                    sortKeyScratch[i] = ((long) front << 63) | ((long) dist << 40)
                            | ((long) vd << 32) | (i & 0xFFFFFFFFL);
                }
                java.util.Arrays.sort(sortKeyScratch, 0, n);
                sortReorderScratch.clear();
                for (int i = 0; i < n; i++) {
                    sortReorderScratch.add(sortedBuildList.getLong(
                            (int) (sortKeyScratch[i] & 0xFFFFFFFFL)));
                }
                sortedBuildList.clear();
                sortedBuildList.addAll(sortReorderScratch);
                lastSortedSize = sortedBuildList.size();
                lastSortedPlayerCX = playerChunkX;
                lastSortedPlayerCZ = playerChunkZ;
                framesSinceLastSort = 0;
            } else {
                framesSinceLastSort++;
            }
            sortedListDirty = false;
        }
        Minecraft mc = Minecraft.getInstance();
        ClientLevel world = mc != null ? mc.level : null;
        if (world == null) {
            return 0;
        }
        long deadline = budgetNanos > 0 ? System.nanoTime() + budgetNanos : Long.MAX_VALUE;
        int maxSubmit = pendingBuildSet.size() > 20000 ? 200 : 500;
        int thermalState = 0;
        if ((frameCount & 31) == 0) {
            cachedThermalState = NativeBridge.isLibLoaded() ? NativeBridge.nGetThermalState() : 0;
        }
        thermalState = cachedThermalState;
        if (thermalState >= 2) {
            budgetNanos = Math.min(budgetNanos, 3_000_000L);
            maxSubmit = Math.min(maxSubmit, 100);
        }
        int built = 0;
        int importantSubmitted = 0;
        int backgroundSubmissions = 0;
        boolean fpsPriorityMode = MetalRenderClient.getConfig() != null &&
                MetalRenderClient.getConfig().prioritizeFpsOverTps;
        int maxInFlightBuildTasks = currentInFlightBudget();
        int reserveSlots = fpsPriorityMode ? 0 : RESERVED_PRIORITY_IN_FLIGHT_SLOTS;
        int backgroundInFlightLimit = Math.max(1, maxInFlightBuildTasks - reserveSlots);
        int backgroundSubmissionBudget = turnPriorityFrames > 0
                ? TURN_PRIORITY_BACKGROUND_SUBMISSIONS_PER_PASS
                : NORMAL_BACKGROUND_SUBMISSIONS_PER_PASS;
        if (fpsPriorityMode) {
            backgroundInFlightLimit = maxInFlightBuildTasks;
            backgroundSubmissionBudget = Math.max(
                    backgroundSubmissionBudget,
                    FPS_PRIORITY_NORMAL_BACKGROUND_SUBMISSIONS_PER_PASS);
        }
        int currentMeshCount = chunkMesher.getMeshCount();
        while (!sortedBuildList.isEmpty() && built < maxSubmit) {
            if (budgetNanos > 0 && built >= minBuilds &&
                    System.nanoTime() >= deadline)
                break;
            int currentPending = chunkMesher.getPendingCount();
            if (currentPending >= maxInFlightBuildTasks) {
                break;
            }
            PendingBuildCandidate importantCandidate = null;
            PendingBuildCandidate normalCandidate = null;
            int index = 0;
            final int baseScanLimit = (pendingBuildSet.size() > 10000 && budgetNanos > 3_000_000L) ? 256 : 128;
            int scanLimit = Math.min(baseScanLimit, sortedBuildList.size());
            while (true) {
                while (index < scanLimit) {
                    long key = sortedBuildList.get(index);
                    int cx = unpackChunkX(key);
                    int cy = unpackChunkY(key);
                    int cz = unpackChunkZ(key);
                    if (CIRCULAR_DISTANCE && !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                            playerChunkX, playerChunkZ, mc.options.renderDistance().get(), cx, cz)) {
                        pendingBuildSet.remove(key);
                        sortedBuildList.remove(index);
                        scanLimit = Math.min(baseScanLimit, sortedBuildList.size());
                        continue;
                    }
                    if (chunkMesher.hasMesh(cx, cy, cz)) {
                        pendingBuildSet.remove(key);
                        sortedBuildList.remove(index);
                        scanLimit = Math.min(baseScanLimit, sortedBuildList.size());
                        continue;
                    }
                    if (currentMeshCount >= maxMeshes && chunkMesher.getMesh(cx, cy, cz) == null) {
                        index++;
                        continue;
                    }
                    int dx = cx - playerChunkX;
                    int dz = cz - playerChunkZ;
                    int chunkDist = Math.max(Math.abs(dx), Math.abs(dz));
                    boolean bypassReadiness = chunkDist <= IMPORTANT_REBUILD_CHUNK_RANGE;
                    if (!bypassReadiness && !isSectionBuildReady(world, cx, cy, cz)) {
                        if (MetalRenderConfig.isDeepDebugActive()) {
                            MetalLogger.debug(
                                    "build_defer: chunk=[%d,%d,%d] dist=%d",
                                    cx, cy, cz, chunkDist);
                        }
                        index++;
                        continue;
                    }
                    if (!isSectionLightReady(world, cx, cy, cz)) {
                        lightSkipped++;
                        index++;
                        continue;
                    }
                    PendingBuildCandidate candidate = new PendingBuildCandidate(
                            key, index, cx, cy, cz, chunkDist);
                    boolean ringBoost = lodRingBoostKeys.contains(key);
                    boolean importantBuild = (importantSubmitted < highPrioritySubmissions &&
                            isImportantPendingBuild(dx, dz, chunkDist)) || ringBoost;
                    if (importantBuild) {
                        importantCandidate = candidate;
                    } else if (normalCandidate == null) {
                        normalCandidate = candidate;
                    }
                    if (importantCandidate != null && normalCandidate != null) {
                        break;
                    }
                    index++;
                }
                if (importantCandidate != null || normalCandidate != null) {
                    break;
                }
                if (scanLimit >= sortedBuildList.size()) {
                    break;
                }
                scanLimit = Math.min(scanLimit + 128, sortedBuildList.size());
            }

            if (importantCandidate == null && normalCandidate == null) {
                break;
            }

            final PendingBuildCandidate candidate;
            final boolean highPriority;
            if (importantCandidate == null) {
                candidate = normalCandidate;
                highPriority = false;
                remainingPrioritizedBuilds = PRIORITIZED_BUILD_STREAK_LIMIT;
            } else if (normalCandidate == null) {
                candidate = importantCandidate;
                highPriority = true;
                remainingPrioritizedBuilds = Math.max(0, remainingPrioritizedBuilds - 1);
            } else if (remainingPrioritizedBuilds <= 0) {
                candidate = normalCandidate;
                highPriority = false;
                remainingPrioritizedBuilds = PRIORITIZED_BUILD_STREAK_LIMIT;
            } else if (importantCandidate.index <= normalCandidate.index) {
                candidate = importantCandidate;
                highPriority = true;
                remainingPrioritizedBuilds = Math.max(0, remainingPrioritizedBuilds - 1);
            } else {
                candidate = normalCandidate;
                highPriority = false;
                remainingPrioritizedBuilds = PRIORITIZED_BUILD_STREAK_LIMIT;
            }

            pendingBuildSet.remove(candidate.key);
            sortedBuildList.remove(candidate.index);
            lodRingBoostKeys.remove(candidate.key);

            boolean interactivePriority = highPriority &&
                    candidate.chunkDist <= INTERACTIVE_PRIORITY_CHUNK_RANGE &&
                    turnPriorityFrames > 0 &&
                    chunkMesher.getInteractiveQueueDepth() < MAX_INTERACTIVE_PRIORITY_QUEUE_DEPTH;
            if (!highPriority && !interactivePriority) {
                if (backgroundSubmissions >= backgroundSubmissionBudget) {
                    break;
                }
                if (chunkMesher.getPendingCount() >= backgroundInFlightLimit) {
                    break;
                }
            }
            boolean submitted;
            if (interactivePriority) {
                submitted = chunkMesher.buildMeshFromWorldInteractive(
                        candidate.chunkX, candidate.chunkY, candidate.chunkZ);
            } else {
                submitted = chunkMesher.buildMeshFromWorld(candidate.chunkX, candidate.chunkY,
                        candidate.chunkZ, highPriority);
            }
            if (!submitted) {
                pendingBuildSet.add(candidate.key);
                sortedListDirty = true;
                break;
            }
            if (built < 5 || MetalRenderConfig.isDeepDebugActive()) {
                MetalLogger.debug(
                        "build_queue: chunk=[%d,%d,%d] high=%s int=%s p=%d m=%d",
                        candidate.chunkX, candidate.chunkY, candidate.chunkZ,
                        highPriority, interactivePriority,
                        pendingBuildSet.size(), chunkMesher.getMeshCount());
            }
            if (highPriority) {
                importantSubmitted++;
            } else {
                backgroundSubmissions++;
            }
            built++;
        }
        if (built > 0 && System.currentTimeMillis() - lastQueuePressureLogMs >= 5000) {
            lastQueuePressureLogMs = System.currentTimeMillis();
            MetalLogger.deepInfo(
                    "build_pass: built=%d imp=%d bg=%d p=%d cp=%d m=%d bud=%d",
                    built, importantSubmitted, backgroundSubmissions,
                    pendingBuildSet.size(), chunkMesher.getPendingCount(),
                    chunkMesher.getMeshCount(), budgetNanos);
        }
        if (lightSkipped > 0 && System.currentTimeMillis() - lastLightWaitLogMs >= 5000) {
            lastLightWaitLogMs = System.currentTimeMillis();
            MetalLogger.deepInfo("light_wait: %d sections held for skylight data (p=%d)",
                    lightSkipped, pendingBuildSet.size());
        }
        return built;
    }

    public MetalEntityRenderer getEntityRenderer() {
        return entityRenderer;
    }

    public MetalParticleRenderer getParticleRenderer() {
        return particleRenderer;
    }

    public CustomChunkMesher getChunkMesher() {
        return chunkMesher;
    }

    public int getLastDrawnChunkCount() {
        return lastDrawnChunkCount;
    }

    public double getLastScanMs() {
        return lastScanMs;
    }

    public double getLastLodMs() {
        return lastLodMs;
    }

    public double getLastPrepareCullMs() {
        return lastPrepareCullMs;
    }

    public double getLastDrawPrepMs() {
        return lastDrawPrepMs;
    }

    public double getLastAtlasMs() {
        return textureManager != null ? textureManager.getLastAtlasMs() : lastAtlasMs;
    }

    public double getLastLightmapMs() {
        return textureManager != null ? textureManager.getLastLightmapMs() : lastLightmapMs;
    }

    public double getLastNativeDrawPrepMs() {
        return lastNativeDrawPrepMs;
    }

    public double getLastJavaRenderMs() {
        return lastJavaRenderMs;
    }

    public IOSurfaceBlitter getBlitter() {
        return ioSurfaceBlitter;
    }

    public MetalTextureManager getTextureManager() {
        return textureManager;
    }

    private static final long LOD_TIER_MIN_INTERVAL_NS = 33_000_000L;
    private static final long LOD_RING_MIN_INTERVAL_NS = 8_000_000L;
    private long lastLodTierNs;
    private long lodRingLastRunNs;
    private boolean lodRingIdle;
    private boolean lodRingCycleBusy;

    private void refreshLodRing(Minecraft mc) {
        MetalRenderConfig config = MetalRenderClient.getConfig();
        if (config == null || mc.player == null || !config.enableDistanceLod) {
            return;
        }
        int playerChunkX = mc.player.chunkPosition().x();
        int playerChunkZ = mc.player.chunkPosition().z();
        int thermalBias = config.lodThermalAdaptive
                ? (cachedThermalState >= 3 ? 2 : (cachedThermalState >= 2 ? 1 : 0))
                : 0;
        int meshGen = chunkMesher.getMeshUpdateGeneration();
        double playerX = mc.player.getX();
        double playerZ = mc.player.getZ();
        double lastRX = lodRingPlayerX;
        double lastRZ = lodRingPlayerZ;
        double movedDistSq = Double.NaN;
        if (!Double.isNaN(lastRX) && !Double.isNaN(lastRZ)) {
            double mdx = playerX - lastRX;
            double mdz = playerZ - lastRZ;
            movedDistSq = mdx * mdx + mdz * mdz;
        }
        boolean moved = playerChunkX != lodRingPlayerCX
                || playerChunkZ != lodRingPlayerCZ
                || thermalBias != lodRingThermalBias
                || Double.isNaN(movedDistSq)
                || movedDistSq >= 64.0;
        boolean fpsPriorityMode = config.prioritizeFpsOverTps;
        int maxInFlight = currentInFlightBudget();
        int reserveSlots = fpsPriorityMode ? 0 : RESERVED_PRIORITY_IN_FLIGHT_SLOTS;
        boolean saturated = chunkMesher.getPendingCount() >= maxInFlight - reserveSlots;
        long lodRingNowNs = System.nanoTime();
        if (!moved) {
            if (lodRingNowNs - lodRingLastRunNs < LOD_RING_MIN_INTERVAL_NS) {
                return;
            //NOTE TO FUTURE READERS (human or AI): read AGENTS.md, or git if it is absent. Saves you tokens!
            }
            if (lodRingIdle && meshGen == lodRingMeshGen && (frameCount & 7) != 0) {
                return;
            }
            if (!lodRingBacklog && meshGen == lodRingMeshGen) {
                return;
            }
            if (!lodRingBacklog && frameCount - lodRingRunFrame < 1) {
                return;
            }
        }
        boolean rebuildAllowed = !saturated
                && pendingBuildSet.size() + chunkMesher.getPendingCount() < CHUNK_BACKLOG_PRESSURE_THRESHOLD;
        lodRingRunFrame = frameCount;
        lodRingLastRunNs = lodRingNowNs;
        lodRingPlayerCX = playerChunkX;
        lodRingPlayerCZ = playerChunkZ;
        lodRingMeshGen = meshGen;
        lodRingThermalBias = thermalBias;
        lodRingPlayerX = playerX;
        lodRingPlayerZ = playerZ;
        lodRingBacklog = false;
        lodRingBoostKeys.clear();

        lodPolicy.setEnabled(config.lodVisibilityGate, config.lodViewImpact, config.lodStickyTiers);
        lodPolicy.beginScan();

        float yaw = mc.player.getYRot();
        float fwdX = (float) -Math.sin(Math.toRadians(yaw));
        float fwdZ = (float) Math.cos(Math.toRadians(yaw));

        int radius = Math.max(config.lodMidChunks, config.lodNearChunks) + LOD_RING_MARGIN;
        int upgradeBudget = LOD_RING_UPGRADES_PER_FRAME;
        boolean demotionIdle = pendingBuildSet.size() < LOD_REFRESH_PENDING_LIMIT
                && chunkMesher.getPendingCount() < LOD_REFRESH_IN_FLIGHT_LIMIT;
        int demotionBudget = demotionIdle ? LOD_RING_DEMOTIONS_PER_FRAME : 0;
        if (cachedThermalState >= 2) {
            upgradeBudget = Math.min(upgradeBudget, 1);
            demotionBudget = Math.min(demotionBudget, 1);
        }

        double camX = frameCameraX;
        double camY = frameCameraY;
        double camZ = frameCameraZ;
        boolean haveCam = (frameCount > 0) && (camX != 0.0 || camY != 0.0 || camZ != 0.0);
        if (!haveCam) {
            camX = mc.player.getX();
            camY = mc.player.getY();
            camZ = mc.player.getZ();
            haveCam = true;
        }

        refreshGpuLodWishes();
        java.util.ArrayList<LodCandidate> upgrades = lodUpgradeScratch;
        java.util.ArrayList<LodCandidate> demotions = lodDemotionScratch;
        upgrades.clear();
        demotions.clear();
        int meshCount = chunkMesher.getMeshSnapshotSize();
        if (lodRingCursor < 0 || lodRingCursor >= meshCount) {
            lodRingCursor = 0;
        }
        int sliceStart;
        int slice;
        if (moved) {
            sliceStart = 0;
            slice = meshCount;
        } else {
            sliceStart = lodRingCursor;
            slice = Math.min(meshCount, LOD_RING_SLICE_SIZE);
        }
        for (int n = 0; n < slice; n++) {
            int i = (sliceStart + n) % Math.max(1, meshCount);
            CustomChunkMesher.ChunkMeshData mesh = chunkMesher.getMeshSnapshotAt(i);
            if (mesh == null) {
                continue;
            }
            int dx = mesh.chunkX - playerChunkX;
            int dz = mesh.chunkZ - playerChunkZ;
            if (dx > radius || dx < -radius || dz > radius || dz < -radius) {
                continue;
            }
            int chunkDist = Math.max(Math.abs(dx), Math.abs(dz));
            int targetLod = CustomChunkMesher.lodTierForDistance(chunkDist);
            int prefetchLod = CustomChunkMesher.lodTierForDistance(Math.max(0, chunkDist - 1));
            if (prefetchLod < targetLod) {
                targetLod = prefetchLod;
            }
            targetLod = Math.min(targetLod, gpuLodWish(mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
            if (mesh.lodTier == targetLod) {
                continue;
            }
            long key = packChunkKey(mesh.chunkX, mesh.chunkY, mesh.chunkZ);
            if (pendingBuildSet.contains(key) || chunkMesher.isBuildPending(mesh.chunkX, mesh.chunkY, mesh.chunkZ)) {
                continue;
            }
            float distSq = (float) (dx * dx + dz * dz);
            float viewScore = lodPolicy.computeViewScore(dx, dz, fwdX, fwdZ, distSq);
            if (targetLod == 0) {
                viewScore = 1.0f;
            }
            boolean visible = true;
            if (haveCam) {
                try {
                    float ox = (float) (mesh.chunkX * 16.0 - camX);
                    float oy = (float) (mesh.chunkY * 16.0 - camY);
                    float oz = (float) (mesh.chunkZ * 16.0 - camZ);
                    visible = frustumCuller.testBoundingBox(ox, oy, oz, ox + 16.0f, oy + 16.0f, oz + 16.0f)
                            && gpuSeenRecently(mesh.chunkX, mesh.chunkY, mesh.chunkZ);
                } catch (Exception ignored) {
                    visible = true;
                }
            }
            if (targetLod == 0 && mesh.lodTier > 0) {
                float impactNear;
                try {
                    impactNear = lodPolicy.computeUpgradeImpact(1.0f, distSq, mesh.quadCount);
                } catch (Exception ignored) {
                    impactNear = -distSq;
                }
                if (upgrades.size() >= LOD_RING_COLLECT_CAP) {
                    lodRingBacklog = true;
                    continue;
                }
                upgrades.add(
                        new LodCandidate(key, impactNear + 1.0e6f, mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
                try {
                    lodPolicy.observeAndDecide(key, mesh.lodTier, targetLod, true, 1.0f, demotionIdle);
                } catch (Exception ignored) {
                }
                continue;
            }
            LodPolicy.Decision decision;
            try {
                decision = lodPolicy.observeAndDecide(key, mesh.lodTier, targetLod, visible, viewScore, demotionIdle);
            } catch (Exception ignored) {
                continue;
            }
            if (decision == LodPolicy.Decision.UPGRADE) {
                if (upgrades.size() >= LOD_RING_COLLECT_CAP) {
                    lodRingBacklog = true;
                    continue;
                }
                float impact;
                try {
                    impact = lodPolicy.computeUpgradeImpact(viewScore, distSq, mesh.quadCount);
                } catch (Exception ignored) {
                    impact = -distSq;
                }
                upgrades.add(new LodCandidate(key, impact, mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
            } else if (decision == LodPolicy.Decision.DOWNGRADE) {
                if (demotions.size() >= LOD_RING_COLLECT_CAP) {
                    lodRingBacklog = true;
                    continue;
                }
                float impact = distSq * (1.0f - Math.min(1.0f, Math.max(0.0f, viewScore)));
                demotions.add(new LodCandidate(key, impact, mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
            }
        }
        if (meshCount > 0) {
            lodRingCursor = (sliceStart + slice) % meshCount;
            if (slice < meshCount) {
                lodRingBacklog = true;
            }
            if (!upgrades.isEmpty() || !demotions.isEmpty() || moved) {
                lodRingCycleBusy = true;
            }
            if (sliceStart + slice >= meshCount) {
                lodRingIdle = !lodRingCycleBusy;
                lodRingCycleBusy = false;
            }
        }

        if (!upgrades.isEmpty()) {
            upgrades.sort((a, b) -> Float.compare(b.impact, a.impact));
            int queued = 0;
            int fastLaneLeft = LOD_FAST_LANE_PER_FRAME;
            for (LodCandidate c : upgrades) {
                if (pendingBuildSet.contains(c.key) || chunkMesher.isBuildPending(c.chunkX, c.chunkY, c.chunkZ)) {
                    continue;
                }
                if (chunkMesher.tryTierSwap(c.chunkX, c.chunkY, c.chunkZ, c.targetTier)) {
                    continue;
                }
                boolean nearUpgrade = c.targetTier == 0;
                if (fastLaneLeft > 0
                        && Math.max(Math.abs(c.chunkX - playerChunkX),
                                Math.abs(c.chunkZ - playerChunkZ)) <= LOD_FAST_LANE_CHUNK_RANGE) {
                    chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                    if (chunkMesher.buildMeshFromWorldInteractive(c.chunkX, c.chunkY, c.chunkZ)) {
                        fastLaneLeft--;
                        continue;
                    }
                }
                if (nearUpgrade) {
                    chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                    if (pendingBuildSet.add(c.key)) {
                        sortedListDirty = true;
                        if (lodRingBoostKeys.size() > 65536) {
                            lodRingBoostKeys.clear();
                        }
                        lodRingBoostKeys.add(c.key);
                        queued++;
                    }
                    continue;
                }
                if (!rebuildAllowed || queued >= upgradeBudget) {
                    lodRingBacklog = true;
                    break;
                }
                chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                if (pendingBuildSet.add(c.key)) {
                    sortedListDirty = true;
                    if (lodRingBoostKeys.size() > 65536) {
                        lodRingBoostKeys.clear();
                    }
                    lodRingBoostKeys.add(c.key);
                    queued++;
                }
            }
            if (queued < upgrades.size()) {
                lodRingBacklog = true;
            }
        }
        if (!demotions.isEmpty()) {
            demotions.sort((a, b) -> Float.compare(b.impact, a.impact));
            int queued = 0;
            for (LodCandidate c : demotions) {
                if (pendingBuildSet.contains(c.key) || chunkMesher.isBuildPending(c.chunkX, c.chunkY, c.chunkZ)) {
                    continue;
                }
                if (chunkMesher.tryTierSwap(c.chunkX, c.chunkY, c.chunkZ, c.targetTier)) {
                    continue;
                }
                if (!rebuildAllowed || queued >= demotionBudget) {
                    lodRingBacklog = true;
                    break;
                }
                chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                if (pendingBuildSet.add(c.key)) {
                    sortedListDirty = true;
                    queued++;
                }
            }
            if (queued < demotions.size()) {
                lodRingBacklog = true;
            }
        }
    }

    private void refreshLodTiers(Minecraft mc) {
        MetalRenderConfig config = MetalRenderClient.getConfig();
        if (config == null || mc.player == null) {
            return;
        }
        if (!config.enableDistanceLod) {
            return;
        }
        lodPolicy.setEnabled(config.lodVisibilityGate, config.lodViewImpact, config.lodStickyTiers);
        lodPolicy.beginScan();
        int thermalBias = config.lodThermalAdaptive
                ? (cachedThermalState >= 3 ? 2 : (cachedThermalState >= 2 ? 1 : 0))
                : 0;
        CustomChunkMesher.setLodThermalBias(thermalBias);
        int playerChunkX = mc.player.chunkPosition().x();
        int playerChunkZ = mc.player.chunkPosition().z();
        int tiersMeshGen = chunkMesher.getMeshUpdateGeneration();
        double tierPlayerX = mc.player.getX();
        double tierPlayerZ = mc.player.getZ();
        double lastTX = lodRefreshPlayerX;
        double lastTZ = lodRefreshPlayerZ;
        boolean tierMoved = playerChunkX != lodRefreshPlayerCX || playerChunkZ != lodRefreshPlayerCZ
                || thermalBias != lodRefreshThermalBias || tiersMeshGen != lodRefreshMeshGen;
        if (!tierMoved && !Double.isNaN(lastTX) && !Double.isNaN(lastTZ)) {
            double tdx = tierPlayerX - lastTX;
            double tdz = tierPlayerZ - lastTZ;
            if (tdx * tdx + tdz * tdz >= 64.0) {
                tierMoved = true;
            }
        }
        if (Double.isNaN(lastTX) || Double.isNaN(lastTZ)) {
            tierMoved = true;
        }

        if (!tierMoved) {
            return;
        }
        lodRefreshPlayerCX = playerChunkX;
        lodRefreshPlayerCZ = playerChunkZ;
        lodRefreshThermalBias = thermalBias;
        lodRefreshMeshGen = tiersMeshGen;
        lodRefreshPlayerX = tierPlayerX;
        lodRefreshPlayerZ = tierPlayerZ;

        float yaw = mc.player.getYRot();
        float fwdX = (float) -Math.sin(Math.toRadians(yaw));
        float fwdZ = (float) Math.cos(Math.toRadians(yaw));

        int pending = pendingBuildSet.size();
        int inFlight = chunkMesher.getPendingCount();
        double ewmaMeshMs = 0.0;
        try {
            BuildBudgetEstimator estimator = PerformanceController.getBudgetEstimator();
            if (estimator != null) {
                ewmaMeshMs = estimator.getEwmaMeshMs();
            }
        } catch (Exception ignored) {
        }
        int upgradeBudget = config.lodThroughputBudget
                ? lodPolicy.computeUpgradeBudget(pending, inFlight, ewmaMeshMs)
                : LodPolicy.MAX_UPGRADES_PER_PASS;
        boolean demotionIdle = pending < LOD_REFRESH_PENDING_LIMIT
                && inFlight < LOD_REFRESH_IN_FLIGHT_LIMIT;
        int demotionBudget = demotionIdle ? MAX_LOD_DEMOTIONS_PER_PASS : 0;

        if (config.lodSkeletonFirst) {
            int backlog = pending + inFlight;
            if (backlog >= LodPolicy.SKELETON_BACKLOG_MEDIUM) {
                upgradeBudget = Math.min(upgradeBudget, 2);
                demotionBudget = Math.max(demotionBudget, 4);
            }
            if (backlog >= LodPolicy.SKELETON_BACKLOG_HEAVY) {
                upgradeBudget = Math.min(upgradeBudget, 1);
                demotionBudget = Math.max(demotionBudget, MAX_LOD_DEMOTIONS_PER_PASS);
            }
        }
        if (cachedThermalState >= 2) {
            upgradeBudget = Math.min(upgradeBudget, 1);
            demotionBudget = Math.min(demotionBudget, 1);
        }
        upgradeBudget = Math.min(upgradeBudget, MAX_LOD_REFRESH_SUBMITS_PER_PASS);
        int meshCount = chunkMesher.getMeshSnapshotSize();
        if (meshCount == 0) {
            lodRefreshCursor = 0;
            return;
        }

        refreshGpuLodWishes();
        java.util.ArrayList<LodCandidate> upgrades = lodUpgradeScratch;
        java.util.ArrayList<LodCandidate> demotions = lodDemotionScratch;
        upgrades.clear();
        demotions.clear();

        int inspected = 0;
        int scanLimit = Math.min(meshCount, MAX_LOD_SCAN_PER_PASS);
        double camX = frameCameraX;
        double camY = frameCameraY;
        double camZ = frameCameraZ;
        boolean haveCam = (frameCount > 0) && (camX != 0.0 || camY != 0.0 || camZ != 0.0);
        if (mc.player != null && !haveCam) {
            camX = mc.player.getX();
            camY = mc.player.getY();
            camZ = mc.player.getZ();
            haveCam = true;
        }
        while (inspected < scanLimit) {
            if (lodRefreshCursor >= meshCount) {
                lodRefreshCursor = 0;
            }
            CustomChunkMesher.ChunkMeshData mesh = chunkMesher.getMeshSnapshotAt(lodRefreshCursor++);
            inspected++;
            if (mesh == null) {
                continue;
            }
            int dx = mesh.chunkX - playerChunkX;
            int dz = mesh.chunkZ - playerChunkZ;
            int chunkDist = Math.max(Math.abs(dx), Math.abs(dz));
            int targetLod = CustomChunkMesher.lodTierForDistance(chunkDist);
            int prefetchTier = CustomChunkMesher.lodTierForDistance(Math.max(0, chunkDist - 1));
            if (prefetchTier < targetLod) {
                targetLod = prefetchTier;
            }
            targetLod = Math.min(targetLod, gpuLodWish(mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
            if (mesh.lodTier == targetLod) {
                continue;
            }
            long key = packChunkKey(mesh.chunkX, mesh.chunkY, mesh.chunkZ);
            if (pendingBuildSet.contains(key) || chunkMesher.isBuildPending(mesh.chunkX, mesh.chunkY, mesh.chunkZ)) {
                continue;
            }
            float distSq = (float) (dx * dx + dz * dz);
            float viewScore = lodPolicy.computeViewScore(dx, dz, fwdX, fwdZ, distSq);
            if (targetLod == 0) {
                viewScore = 1.0f;
            }
            boolean visible = true;
            if (haveCam) {
                try {
                    float ox = (float) (mesh.chunkX * 16.0 - camX);
                    float oy = (float) (mesh.chunkY * 16.0 - camY);
                    float oz = (float) (mesh.chunkZ * 16.0 - camZ);
                    visible = frustumCuller.testBoundingBox(ox, oy, oz, ox + 16.0f, oy + 16.0f, oz + 16.0f)
                            && gpuSeenRecently(mesh.chunkX, mesh.chunkY, mesh.chunkZ);
                } catch (Exception ignored) {
                    visible = true;
                }
            }
            if (targetLod == 0 && mesh.lodTier > 0) {
                float impactNear;
                try {
                    impactNear = lodPolicy.computeUpgradeImpact(1.0f, distSq, mesh.quadCount);
                } catch (Exception ignored) {
                    impactNear = -distSq;
                }
                if (upgrades.size() < MAX_LOD_REFRESH_SUBMITS_PER_PASS * 2) {
                    upgrades.add(new LodCandidate(key, impactNear + 1.0e6f, mesh.chunkX, mesh.chunkY, mesh.chunkZ,
                            targetLod));
                }
                try {
                    lodPolicy.observeAndDecide(key, mesh.lodTier, targetLod, true, 1.0f, demotionIdle);
                } catch (Exception ignored) {
                }
                continue;
            }
            LodPolicy.Decision decision;
            try {
                decision = lodPolicy.observeAndDecide(key, mesh.lodTier, targetLod, visible, viewScore, demotionIdle);
            } catch (Exception ignored) {
                continue;
            }
            if (decision == LodPolicy.Decision.UPGRADE) {
                if (upgrades.size() >= MAX_LOD_REFRESH_SUBMITS_PER_PASS * 2) {
                    continue;
                }
                float impact;
                try {
                    impact = lodPolicy.computeUpgradeImpact(viewScore, distSq, mesh.quadCount);
                } catch (Exception ignored) {
                    impact = -distSq;
                }
                upgrades.add(new LodCandidate(key, impact, mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
            } else if (decision == LodPolicy.Decision.DOWNGRADE) {
                if (demotions.size() >= MAX_LOD_DEMOTIONS_PER_PASS * 2) {
                    continue;
                }

                float impact = distSq * (1.0f - Math.min(1.0f, Math.max(0.0f, viewScore)));
                demotions.add(new LodCandidate(key, impact, mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
            }
        }

        if (!upgrades.isEmpty()) {
            upgrades.sort((a, b) -> Float.compare(b.impact, a.impact));
            int queued = 0;
            for (LodCandidate c : upgrades) {
                if (pendingBuildSet.contains(c.key) || chunkMesher.isBuildPending(c.chunkX, c.chunkY, c.chunkZ)) {
                    continue;
                }
                if (chunkMesher.tryTierSwap(c.chunkX, c.chunkY, c.chunkZ, c.targetTier)) {
                    continue;
                }
                if (c.targetTier == 0) {
                    chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                    if (pendingBuildSet.add(c.key)) {
                        sortedListDirty = true;
                        queued++;
                    }
                    continue;
                }
                if (queued >= upgradeBudget) {
                    break;
                }
                chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                if (pendingBuildSet.add(c.key)) {
                    sortedListDirty = true;
                    queued++;
                }
            }
        }
        if (!demotions.isEmpty()) {
            demotions.sort((a, b) -> Float.compare(b.impact, a.impact));
            int queued = 0;
            for (LodCandidate c : demotions) {
                if (pendingBuildSet.contains(c.key) || chunkMesher.isBuildPending(c.chunkX, c.chunkY, c.chunkZ)) {
                    continue;
                }
                if (chunkMesher.tryTierSwap(c.chunkX, c.chunkY, c.chunkZ, c.targetTier)) {
                    continue;
                }
                if (queued >= demotionBudget) {
                    break;
                }
                chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                if (pendingBuildSet.add(c.key)) {
                    sortedListDirty = true;
                    queued++;
                }
            }
        }
    }

    private void updateLodRecencyEviction(Minecraft mc) {
        if (mc == null || mc.player == null) {
            return;
        }
        MetalRenderConfig config = MetalRenderClient.getConfig();
        if (config == null || !config.lodRecencyEviction) {
            if (!lodRecencyAgeMap.isEmpty()) {
                lodRecencyAgeMap.clear();
            }
            return;
        }
        if (++lodRecencyPullCounter < LOD_RECENCY_PULL_INTERVAL) {
            return;
        }
        lodRecencyPullCounter = 0;
        int snapshotSize = chunkMesher.getMeshSnapshotSize();
        if (snapshotSize == 0) {
            return;
        }
        double camX = frameCameraX;
        double camY = frameCameraY;
        double camZ = frameCameraZ;
        boolean haveCam = (frameCount > 0) && (camX != 0.0 || camY != 0.0 || camZ != 0.0);
        if (!haveCam) {
            camX = mc.player.getX();
            camY = mc.player.getY();
            camZ = mc.player.getZ();
            haveCam = true;
        }
        int count = Math.min(snapshotSize, lodRecencyKeys.length);
        int currentFrame = frameCount;
        for (int i = 0; i < count; i++) {
            CustomChunkMesher.ChunkMeshData mesh = chunkMesher.getMeshSnapshotAt(i);
            if (mesh == null) {
                continue;
            }
            long key = packChunkKey(mesh.chunkX, mesh.chunkY, mesh.chunkZ);
            boolean visible = true;
            if (haveCam) {
                try {
                    float ox = (float) (mesh.chunkX * 16.0 - camX);
                    float oy = (float) (mesh.chunkY * 16.0 - camY);
                    float oz = (float) (mesh.chunkZ * 16.0 - camZ);
                    visible = frustumCuller.testBoundingBox(ox, oy, oz, ox + 16.0f, oy + 16.0f, oz + 16.0f);
                } catch (Exception ignored) {
                    visible = true;
                }
            }
            if (visible) {
                lodRecencyAgeMap.put(key, currentFrame);
            } else if (!lodRecencyAgeMap.containsKey(key)) {
                lodRecencyAgeMap.put(key, currentFrame);
            }
        }

        if (lodRecencyAgeMap.size() > LOD_RECENCY_SCRATCH_SIZE * 2) {
            lodRecencyAgeMap.clear();
        }
    }

    private void pruneFarMeshes(Minecraft mc, org.joml.Vector3f camPos) {
        if (mc.player == null)
            return;
        int renderDist = mc.options.renderDistance().get();
        int extraMarginChunks = CIRCULAR_DISTANCE ? 2 : (shouldPinLoadedMeshes(mc) ? 8 : 2);
        float maxDist = (renderDist + extraMarginChunks) * 16.0f;
        float maxDistSq = maxDist * maxDist;
        var iter = chunkMesher.getAllMeshes().iterator();
        pruneScratch.clear();
        while (iter.hasNext()) {
            CustomChunkMesher.ChunkMeshData mesh = iter.next();
            float dx = mesh.chunkX * 16.0f + 8.0f - camPos.x;
            float dz = mesh.chunkZ * 16.0f + 8.0f - camPos.z;
            if (CIRCULAR_DISTANCE ? !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                    mc.player.chunkPosition().x(), mc.player.chunkPosition().z(), renderDist + 2, mesh.chunkX, mesh.chunkZ)
                    : dx * dx + dz * dz > maxDistSq) {
                pruneScratch.add(packChunkKey(mesh.chunkX, mesh.chunkY, mesh.chunkZ));
            }
        }
        for (int i = 0; i < pruneScratch.size(); i++) {
            long prunedKey = pruneScratch.getLong(i);
            chunkMesher.removeMesh(unpackChunkX(prunedKey), unpackChunkY(prunedKey), unpackChunkZ(prunedKey));
            lodRingBoostKeys.remove(prunedKey);
        }
    }

    public static boolean shouldBlitAt(String timingPoint) {
        return "flip_head".equals(timingPoint) || "before_hand".equals(timingPoint);
    }

    private boolean shouldPinLoadedMeshes(Minecraft mc) {
        return mc != null &&
                mc.options.renderDistance().get() >= PINNED_RENDER_DISTANCE;
    }

    public static String getBlitTimingMode() {
        return "flip_head";
    }

    public void forceBlitNow() {
        if (ioSurfaceBlitter == null || shouldSuspendBlitForScreenshot()) {
            return;
        }
        MetalRenderer renderer = MetalRenderClient.getRenderer();
        if (renderer == null || !renderer.isAvailable())
            return;
        long handle = renderer.getHandle();
        if (handle == 0)
            return;
        Minecraft mc = Minecraft.getInstance();
        if (mc != null && mc.gameRenderer.mainRenderTarget() != null) {
            CommandEncoder encoder = RenderSystem.getDevice().createCommandEncoder();
            try (RenderPass pass = encoder.createRenderPass(
                    () -> "metalrender_terrain_blit",
                    PassLayouts.of("metalrender_terrain_blit", mc.gameRenderer.mainRenderTarget().getColorTextureView(), null),
                    mc.gameRenderer.mainRenderTarget().getColorTextureView(),
                    java.util.Optional.empty())) {
                ioSurfaceBlitter.blit(handle);
            }
        } else {
            ioSurfaceBlitter.blit(handle);
        }
    }

    private boolean shouldSuspendBlitForScreenshot() {
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.options == null || mc.options.keyScreenshot == null) {
            return false;
        }
        if (mc.options.keyScreenshot.isDown()) {
            screenshotBlitCooldownFrames = 4;
            return true;
        }
        if (screenshotBlitCooldownFrames > 0) {
            screenshotBlitCooldownFrames--;
            return true;
        }
        return false;
    }

    public boolean isReady() {
        return worldLoaded && renderingActive;
    }

    public void applyFeatureConfig(MetalRenderConfig config) {
        if (config == null) {
            return;
        }
        gpuDrivenEnabled = false;
        cullingOrcreator.setActive(config.enableClusterFrustumCulling);
        cullingOrcreator.setCpuFallbackEnabled(config.enableClusterFrustumCulling);
        translucencySorter.setActive(config.enableGpuTranslucencySort);
        boolean requestArgumentBuffers = config.enableArgumentBuffers || config.enableIndirectCommandBuffers;
        if (NativeBridge.isLibLoaded()) {
            NativeBridge.nSetFeatureFlags(
                    config.enableIndirectCommandBuffers, config.enableMeshShaders,
                    requestArgumentBuffers, config.enableProgrammableBlending);
            NativeBridge.nSetCameraFacingCulling(config.enableCameraFacingCulling);
            NativeBridge.nSetArenaHizCull(MetalRenderConfig.getBool("metalrender.hizCull", config.hizCulling));
            NativeBridge.nSetOldFrustumFailsafe(MetalRenderConfig.getBool("metalrender.oldFrustumFailsafe", false));
            gpuDrivenEnabled = NativeBridge.nIsGPUDrivenActive();
            MetalLogger.info(
                    "runtime_features: mesh=%s gpu=%s arg=%s",
                    NativeBridge.nAreMeshShadersActive(), gpuDrivenEnabled,
                    NativeBridge.nAreArgumentBuffersActive());
        }
    }

    public void onConfigScreenClosed(boolean keepMeshes) {
        if (!worldLoaded || !renderingActive) {
            return;
        }
        if (keepMeshes) {
            chunkMesher.markAllDirty();
        } else {
            chunkMesher.clearAllMeshes();
        }
        vanillaAOTracked = false;
        lodRingPlayerCX = Integer.MIN_VALUE;
        lodRingPlayerCZ = Integer.MIN_VALUE;
        lodRingMeshGen = Integer.MIN_VALUE;
        lodRingThermalBias = Integer.MIN_VALUE;
        lodRingPlayerX = Double.NaN;
        lodRingPlayerZ = Double.NaN;
        lodRefreshPlayerX = Double.NaN;
        lodRefreshPlayerZ = Double.NaN;
        lodRingCursor = 0;
        lodRingBacklog = false;
        lodRingBoostKeys.clear();
        lodRefreshCursor = 0;
        lodRefreshPlayerCX = Integer.MIN_VALUE;
        lodRefreshPlayerCZ = Integer.MIN_VALUE;
        lodRefreshThermalBias = Integer.MIN_VALUE;
        lodRefreshMeshGen = Integer.MIN_VALUE;
        pendingBuildSet.clear();
        sortedBuildList.clear();
        if (!keepMeshes) {
            urgentEditSet.clear();
            lightUpdates.clear();
        }
        sortedListDirty = true;
        scanFrameCounter = 0;
        scanFrontierRing = 0;
        lastScanPlayerCX = Integer.MIN_VALUE;
        lastScanPlayerCZ = Integer.MIN_VALUE;
        lastScanRenderDist = -1;
        Minecraft mc = Minecraft.getInstance();
        if (mc != null && mc.player != null && mc.level != null) {
            int playerChunkX = mc.player.chunkPosition().x();
            int playerChunkZ = mc.player.chunkPosition().z();
            int playerSectionY = mc.player.getBlockY() >> 4;
            int renderDist = mc.options.renderDistance().get();
            scanRingsInRange(mc.level, playerChunkX, playerChunkZ, playerSectionY, 0,
                    renderDist);
        }
    }

    public void onChunkUnloaded(LevelChunk chunk) {
        int chunkX = chunk.getPos().x();
        int chunkZ = chunk.getPos().z();
        for (int i = 0; i < chunk.getSections().length; i++) {
            int sectionY = chunk.getSectionYFromSectionIndex(i);
            long key = packChunkKey(chunkX, sectionY, chunkZ);
            chunkMesher.removeMesh(chunkX, sectionY, chunkZ);
            pendingBuildSet.remove(key);
            urgentEditSet.remove(key);
            delayedBlockRebuildFrames.remove(key);
            lodRingBoostKeys.remove(key);
        }
        sortedListDirty = true;
    }

    public void onChunkLoaded(int chunkX, int chunkZ, LevelChunk chunk) {
        com.pebbles_boon.metalrender.render.far.FarTerrainManager.get().onChunkLoaded(chunk);
        if (!worldLoaded || !renderingActive) {
            if (!loggedChunkLoadDropNotReady) {
                loggedChunkLoadDropNotReady = true;
                MetalLogger.warn(
                        "chunk load drop [%d,%d] (loaded=%s active=%s)",
                        chunkX, chunkZ, worldLoaded, renderingActive);
            }
            return;
        }
        loggedChunkLoadDropNotReady = false;
        boolean highPriorityChunk = shouldPrioritizeLoadedChunk(chunkX, chunkZ);
        Minecraft mc = Minecraft.getInstance();
        int playerChunkX = mc != null && mc.player != null
                ? mc.player.chunkPosition().x()
                : Integer.MIN_VALUE;
        int playerChunkZ = mc != null && mc.player != null
                ? mc.player.chunkPosition().z()
                : Integer.MIN_VALUE;
        int loadedChunkDistance = mc != null && mc.player != null
                ? Math.max(Math.abs(chunkX - playerChunkX),
                        Math.abs(chunkZ - playerChunkZ))
                : Integer.MAX_VALUE;
        boolean immediateBuildChunk = loadedChunkDistance <= IMMEDIATE_LOADED_CHUNK_BUILD_RANGE;
        int playerSectionY = mc != null && mc.player != null
                ? mc.player.getBlockY() >> 4
                : Integer.MIN_VALUE;
        LevelChunkSection[] sections = chunk.getSections();
        int nonAirSections = 0;
        for (int sy = 0; sy < sections.length; sy++) {
            LevelChunkSection section = sections[sy];
            int worldY = chunk.getSectionYFromSectionIndex(sy);
            if (section == null || section.hasOnlyAir()) {
                if (chunkMesher.hasMeshIgnoreDirty(chunkX, worldY, chunkZ)
                        || chunkMesher.isBuildPending(chunkX, worldY, chunkZ)) {
                    chunkMesher.removeMesh(chunkX, worldY, chunkZ);
                }
                continue;
            }
            if (chunkMesher.hasMeshIgnoreDirty(chunkX, worldY, chunkZ)
                    || chunkMesher.isBuildPending(chunkX, worldY, chunkZ)) {
                chunkMesher.contentChanged(chunkX, worldY, chunkZ, "chunk_packet");
            }
            nonAirSections++;
            chunkMesher.noteSectionAvailable(chunkX, worldY, chunkZ);
            boolean highPrioritySection = highPriorityChunk
                    && Math.abs(worldY - playerSectionY) <= HIGH_PRIORITY_LOADED_VERTICAL_RANGE;
            if (highPrioritySection && immediateBuildChunk && mc != null &&
                    mc.level != null &&
                    isSectionBuildReady(mc.level, chunkX, worldY, chunkZ) &&
                    isSectionLightReady(mc.level, chunkX, worldY, chunkZ) &&
                    !chunkMesher.hasMesh(chunkX, worldY, chunkZ)) {
                if (!chunkMesher.buildMeshFromWorld(chunkX, worldY, chunkZ, false, true)) {
                    enqueueSectionBuild(chunkX, worldY, chunkZ);
                }
            } else {
                enqueueSectionBuild(chunkX, worldY, chunkZ);
            }
            refreshLoadedHorizontalNeighbor(chunkX, worldY, chunkZ, chunkX - 1, chunkZ);
            refreshLoadedHorizontalNeighbor(chunkX, worldY, chunkZ, chunkX + 1, chunkZ);
            refreshLoadedNeighborSection(chunkX, worldY - 1, chunkZ);
            refreshLoadedNeighborSection(chunkX, worldY + 1, chunkZ);
            refreshLoadedHorizontalNeighbor(chunkX, worldY, chunkZ, chunkX, chunkZ - 1);
            refreshLoadedHorizontalNeighbor(chunkX, worldY, chunkZ, chunkX, chunkZ + 1);
        }
        if (MetalRenderConfig.isDeepDebugActive()) {
            MetalLogger.debug(
                    "chunk_load: c=[%d,%d] sec=%d air=%d d=%d imm=%s pri=%s p=%d cp=%d",
                    chunkX, chunkZ, sections.length, nonAirSections, loadedChunkDistance,
                    immediateBuildChunk, highPriorityChunk, pendingBuildSet.size(),
                    chunkMesher.getPendingCount());
        }
        requeueNeighboursNowReady(mc, chunkX - 1, chunkZ);
        requeueNeighboursNowReady(mc, chunkX + 1, chunkZ);
        requeueNeighboursNowReady(mc, chunkX, chunkZ - 1);
        requeueNeighboursNowReady(mc, chunkX, chunkZ + 1);
    }

    private void requeueNeighboursNowReady(Minecraft mc, int chunkX, int chunkZ) {
        if (mc == null || mc.level == null || mc.player == null) {
            return;
        }
        LevelChunk chunk = mc.level.getChunkSource().getChunkNow(chunkX, chunkZ);
        if (chunk == null) {
            return;
        }
        LevelChunkSection[] sections = chunk.getSections();
        int queued = 0;
        for (int sy = 0; sy < sections.length; sy++) {
            LevelChunkSection section = sections[sy];
            if (section == null || section.hasOnlyAir()) {
                continue;
            }
            MetalRenderProfiler.getInstance().incrementChunksScanned(1);
            int worldY = chunk.getSectionYFromSectionIndex(sy);
            if (!chunkMesher.hasMesh(chunkX, worldY, chunkZ) &&
                    isSectionBuildReady(mc.level, chunkX, worldY, chunkZ) &&
                    isSectionLightReady(mc.level, chunkX, worldY, chunkZ)) {
                chunkMesher.noteSectionAvailable(chunkX, worldY, chunkZ);
                if (pendingBuildSet.add(packChunkKey(chunkX, worldY, chunkZ))) {
                    sortedListDirty = true;
                    queued++;
                }
            } else if (chunkMesher.hasMeshIgnoreDirty(chunkX, worldY, chunkZ)) {
                chunkMesher.contentChanged(chunkX, worldY, chunkZ, "chunk_load");
                enqueueSectionBuild(chunkX, worldY, chunkZ);
            }
        }
        if (queued > 0 || MetalRenderConfig.isDeepDebugActive()) {
            MetalLogger.debug("requeue_ready: nb=[%d,%d] q=%d p=%d",
                    chunkX, chunkZ, queued, pendingBuildSet.size());
        }
    }

    private boolean shouldPrioritizeLoadedChunk(int chunkX, int chunkZ) {
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.player == null)
            return false;
        int playerChunkX = mc.player.chunkPosition().x();
        int playerChunkZ = mc.player.chunkPosition().z();
        int dx = chunkX - playerChunkX;
        int dz = chunkZ - playerChunkZ;
        int chunkDistance = Math.max(Math.abs(dx), Math.abs(dz));
        if (chunkDistance <= HOT_LOAD_REBUILD_RANGE) {
            return true;
        }
        if (turnPriorityFrames <= 0 ||
                chunkDistance > TURN_PRIORITY_LOADED_CHUNK_RANGE) {
            return false;
        }
        return isInForwardPriorityCone(dx, dz);
    }

    private boolean isInForwardPriorityCone(int dx, int dz) {
        float forwardDot = dx * cachedForwardX + dz * cachedForwardZ;
        if (forwardDot <= 0.0f) {
            return false;
        }
        float distSq = (dx * dx) + (dz * dz);
        float minForwardDotSq = TURN_PRIORITY_SCAN_COS_THRESHOLD * TURN_PRIORITY_SCAN_COS_THRESHOLD;
        return forwardDot * forwardDot >= distSq * minForwardDotSq;
    }

    private boolean isImportantPendingBuild(int dx, int dz, int chunkDist) {
        if (chunkDist <= IMPORTANT_REBUILD_CHUNK_RANGE) {
            return true;
        }
        return turnPriorityFrames > 0 &&
                chunkDist <= TURN_PRIORITY_LOADED_CHUNK_RANGE &&
                isInForwardPriorityCone(dx, dz);
    }

    private boolean isSectionBuildReady(ClientLevel world, int chunkX, int chunkY,
            int chunkZ) {
        long pKey = readinessColumnKey(chunkX, chunkZ);
        if (readinessCache.containsKey(pKey)) {
            return readinessCache.get(pKey);
        }
        var source = world.getChunkSource();
        if (source.getChunkNow(chunkX, chunkZ) == null) {
            readinessCache.put(pKey, false);
            return false;
        }
        readinessCache.put(pKey, true);
        return true;
    }

    private boolean isSectionLightReady(ClientLevel world, int chunkX, int chunkY,
            int chunkZ) {
        long key = packChunkKey(chunkX, chunkY, chunkZ);
        if (lightReadinessCache.containsKey(key)) {
            return lightReadinessCache.get(key);
        }
        boolean ready = isSectionLightReadyUncached(world, chunkX, chunkY, chunkZ);
        lightReadinessCache.put(key, ready);
        return ready;
    }

    private boolean isSectionLightReadyUncached(ClientLevel world, int chunkX,
            int chunkY, int chunkZ) {
        try {
            if (!world.dimensionType().hasSkyLight()) {
                return true;
            }
            var skyListener = world.getChunkSource().getLightEngine()
                    .getLayerListener(LightLayer.SKY);
            if (skyListener == null) {
                return true;
            }
            if (skyListener.getDataLayerData(SectionPos.of(chunkX, chunkY, chunkZ)) != null) {
                return true;
            }
        } catch (Exception ignored) {
            return true;
        }
        long firstSeen = chunkMesher.getSectionAvailableNanos(chunkX, chunkY, chunkZ);
        return firstSeen == 0L || System.nanoTime() - firstSeen >= LIGHT_GRACE_NANOS;
    }

    public void onLightDataApplied(int chunkX, int chunkY, int chunkZ) {
        onLightDataApplied(chunkX, chunkY, chunkZ, false, false, 0L);
    }

    public void queueLightSectionRebuild(int chunkX, int chunkY, int chunkZ) {
        lightUpdates.add(packChunkKey(chunkX, chunkY, chunkZ));
    }

    private void drainLightSectionRebuilds() {
        for (long key : lightUpdates) {
            if (!lightUpdates.remove(key)) continue;
            int cx = unpackChunkX(key), cy = unpackChunkY(key), cz = unpackChunkZ(key);
            if (!chunkMesher.hasMeshIgnoreDirty(cx, cy, cz) && !chunkMesher.isBuildPending(cx, cy, cz)) continue;
            chunkMesher.contentChanged(cx, cy, cz, "light_update");
            queueUrgentEdit(cx, cy, cz);
        }
    }

    public void onLightDataApplied(int chunkX, int chunkY, int chunkZ,
            boolean skyLayer, boolean hasData, long incomingHash) {
        if (!worldLoaded || !renderingActive) {
            return;
        }
        try {
            if (!RenderSystem.isOnRenderThread()) {
                return;
            }
        } catch (Exception ignored) {
            return;
        }
        try {
            if (!chunkMesher.hasMeshIgnoreDirty(chunkX, chunkY, chunkZ)
                    && !chunkMesher.isBuildPending(chunkX, chunkY, chunkZ)) {
                return;
            }
            if (chunkMesher.shouldRebuildForLight(chunkX, chunkY, chunkZ, skyLayer,
                    incomingHash, hasData)) {
                boolean urgent = chunkMesher.hasPendingBlockUpdate(chunkX, chunkY, chunkZ);
                chunkMesher.contentChanged(chunkX, chunkY, chunkZ, "light");
                if (urgent) {
                    queueUrgentEdit(chunkX, chunkY, chunkZ);
                } else {
                    enqueueSectionBuild(chunkX, chunkY, chunkZ);
                }
            }
        } catch (Exception ignored) {
        }
    }

    private static long readinessColumnKey(int chunkX, int chunkZ) {
        return ((long) chunkX << 32) | (chunkZ & 0xFFFFFFFFL);
    }

    private void updateTextureBackoffState() {
        BuildBudgetEstimator estimator = PerformanceController.getBudgetEstimator();
        double meshMs = estimator != null ? estimator.getEwmaMeshMs() : 0.0;
        if (meshMs > TEXTURE_BACKOFF_HARD_TRIP_MESH_MS) {
            textureBackoffActive = true;
            consecutiveHighMeshMsFrames = TEXTURE_BACKOFF_TRIP_CONSEC;
            consecutiveCoolMeshMsFrames = 0;
            return;
        }
        if (meshMs > TEXTURE_BACKOFF_TRIP_MESH_MS) {
            consecutiveHighMeshMsFrames++;
            consecutiveCoolMeshMsFrames = 0;
            if (consecutiveHighMeshMsFrames >= TEXTURE_BACKOFF_TRIP_CONSEC) {
                textureBackoffActive = true;
            }
        } else if (meshMs < TEXTURE_BACKOFF_RECOVERY_MESH_MS) {
            consecutiveCoolMeshMsFrames++;
            consecutiveHighMeshMsFrames = 0;
            if (consecutiveCoolMeshMsFrames >= TEXTURE_BACKOFF_RECOVER_CONSEC) {
                textureBackoffActive = false;
            }
        } else {
            consecutiveHighMeshMsFrames = 0;
            consecutiveCoolMeshMsFrames = 0;
        }
    }

    private void enqueueSectionBuild(int chunkX, int worldY, int chunkZ) {
        var mc = Minecraft.getInstance();
        if (CIRCULAR_DISTANCE && mc.player != null && !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                mc.player.chunkPosition().x(), mc.player.chunkPosition().z(), mc.options.renderDistance().get(), chunkX, chunkZ)) return;
        if (pendingBuildSet.add(packChunkKey(chunkX, worldY, chunkZ))) {
            sortedListDirty = true;
            scanDirty = true;
        }
    }

    private void refreshLoadedNeighborSection(int chunkX, int worldY,
            int chunkZ) {
        if (!chunkMesher.hasMeshIgnoreDirty(chunkX, worldY, chunkZ)) {
            return;
        }

        chunkMesher.contentChanged(chunkX, worldY, chunkZ, "neighbor_vertical");
        enqueueSectionBuild(chunkX, worldY, chunkZ);
    }

    private void refreshLoadedHorizontalNeighbor(int fromChunkX, int worldY, int fromChunkZ,
            int nx, int nz) {
        if (!chunkMesher.hasMeshIgnoreDirty(nx, worldY, nz)) {
            return;
        }
        chunkMesher.contentChanged(nx, worldY, nz, "neighbor_horizontal");
        enqueueSectionBuild(nx, worldY, nz);
    }

    public void scheduleSectionRebuild(int blockX, int blockY, int blockZ) {
        com.pebbles_boon.metalrender.render.far.FarTerrainManager.get().onBlockChanged(blockX, blockZ);
        if (!worldLoaded || !renderingActive) {
            if (!loggedBlockUpdateDropNotReady) {
                loggedBlockUpdateDropNotReady = true;
                MetalLogger.warn(
                        "block rebuild drop [%d,%d,%d]",
                        blockX, blockY, blockZ);
            }
            return;
        }
        loggedBlockUpdateDropNotReady = false;
        int cx = blockX >> 4;
        int cy = blockY >> 4;
        int cz = blockZ >> 4;
        chunkMesher.noteBlockUpdate(cx, cy, cz);
        chunkMesher.contentChanged(cx, cy, cz, "block_update");
        delayBlockSectionRebuild(cx, cy, cz);
        int lx = blockX & 15;
        int ly = blockY & 15;
        int lz = blockZ & 15;
        int neighborX = lx <= 1 ? -1 : lx >= 14 ? 1 : 0;
        int neighborY = ly <= 1 ? -1 : ly >= 14 ? 1 : 0;
        int neighborZ = lz <= 1 ? -1 : lz >= 14 ? 1 : 0;
        for (int dx = Math.min(0, neighborX); dx <= Math.max(0, neighborX); dx++) {
            for (int dy = Math.min(0, neighborY); dy <= Math.max(0, neighborY); dy++) {
                for (int dz = Math.min(0, neighborZ); dz <= Math.max(0, neighborZ); dz++) {
                    if (dx != 0 || dy != 0 || dz != 0) {
                        markDirtyAndQueue(cx + dx, cy + dy, cz + dz);
                    }
                }
            }
        }
        if (MetalRenderConfig.isDeepDebugActive()) {
            MetalLogger.debug(
                    "block_rebuild: b=[%d,%d,%d] s=[%d,%d,%d] p=%d cp=%d m=%d",
                    blockX, blockY, blockZ, cx, cy, cz, pendingBuildSet.size(),
                    chunkMesher.getPendingCount(), chunkMesher.getMeshCount());
        }
    }

    private void markDirtyAndQueue(int chunkX, int sectionY, int chunkZ) {
        chunkMesher.contentChanged(chunkX, sectionY, chunkZ, "dirty_queue");
        queueUrgentEdit(chunkX, sectionY, chunkZ);
    }

    private void queueUrgentEdit(int chunkX, int sectionY, int chunkZ) {
        Minecraft mc = Minecraft.getInstance();
        if (mc.level == null || mc.level.getChunkSource().getChunkNow(chunkX, chunkZ) == null
                || sectionY < mc.level.getMinSectionY() || sectionY > mc.level.getMaxSectionY()
                || !chunkMesher.isInBuildRange(chunkX, chunkZ)) {
            return;
        }
        long key = packChunkKey(chunkX, sectionY, chunkZ);
        urgentEditSet.add(key);
        delayedBlockRebuildFrames.remove(key);
    }

    private void delayBlockSectionRebuild(int chunkX, int sectionY, int chunkZ) {
        queueUrgentEdit(chunkX, sectionY, chunkZ);
    }

    private int drainUrgentBlockEdits() {
        if (urgentEditSet.isEmpty()) {
            return 0;
        }
        Minecraft mc = Minecraft.getInstance();
        long[] keys = urgentEditSet.toLongArray();
        int submitted = 0;
        for (long key : keys) {
            if (submitted >= URGENT_EDIT_MAX_PER_FRAME) {
                break;
            }
            int cx = unpackChunkX(key);
            int cy = unpackChunkY(key);
            int cz = unpackChunkZ(key);
            if (!chunkMesher.isInBuildRange(cx, cz)
                    || mc.level.getChunkSource().getChunkNow(cx, cz) == null) {
                urgentEditSet.remove(key);
                continue;
            }
            if (chunkMesher.isBuildPending(cx, cy, cz)) {
                continue;
            }
            if (chunkMesher.hasMesh(cx, cy, cz)) {
                urgentEditSet.remove(key);
                continue;
            }
            if (!chunkMesher.buildMeshFromWorldInteractive(cx, cy, cz)) {
                continue;
            }
            pendingBuildSet.remove(key);
            sortedBuildList.rem(key);
            delayedBlockRebuildFrames.remove(key);
            submitted++;
        }
        if (submitted > 0) {
            sortedListDirty = true;
        }
        return submitted;
    }

    private void releaseDelayedBlockRebuilds() {
        if (delayedBlockRebuildFrames.isEmpty()) {
            return;
        }
        long[] keys = delayedBlockRebuildFrames.keySet().toLongArray();
        for (long key : keys) {
            if (delayedBlockRebuildFrames.get(key) > frameCount) {
                continue;
            }
            delayedBlockRebuildFrames.remove(key);
            if (pendingBuildSet.add(key)) {
                sortedListDirty = true;
                scanDirty = true;
            }
        }
    }

    public int[] getCameraFacingCullStats() {
        if (NativeBridge.isLibLoaded()) {
            NativeBridge.nGetCameraFacingCullStats(cameraFacingCullStats);
        }
        return cameraFacingCullStats;
    }

}
