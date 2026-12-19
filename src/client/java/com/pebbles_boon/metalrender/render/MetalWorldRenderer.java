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
import com.pebbles_boon.metalrender.render.chunk.ChunkMesher;
import com.pebbles_boon.metalrender.render.far.FarTerrainManager;
import com.pebbles_boon.metalrender.render.lod.LodPolicy;
import com.pebbles_boon.metalrender.backend.MeshShaderBackend;
import com.pebbles_boon.metalrender.performance.BuildBudgetEstimator;
import com.pebbles_boon.metalrender.performance.PerformanceController;
import com.pebbles_boon.metalrender.performance.MetalRenderProfiler;
import com.pebbles_boon.metalrender.sort.TranslucencySorter;
import com.pebbles_boon.metalrender.util.MetalLogger;
import static com.pebbles_boon.metalrender.render.ChunkKeys.*;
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
    final ChunkScan scan = new ChunkScan(this);
    final LodWork lodWork = new LodWork(this);
    private CaveCull caveCull;

    private int lastPruneChunkX = Integer.MIN_VALUE;
    private int lastPruneChunkZ = Integer.MIN_VALUE;
    static final boolean CIRCULAR_DISTANCE = MetalRenderConfig.getBool("metalrender.circularDistance", true);
    private static final int DEFAULT_MAX_MESHES = 65536;
    private static final int PINNED_RENDER_DISTANCE = 32;
    private static final int PINNED_MAX_MESHES = 131072;
    static final int PRIORITIZED_BUILD_STREAK_LIMIT = 2;
    private static final int HIGH_PRIORITY_LOADED_VERTICAL_RANGE = 3;
    private static final int TURN_PRIORITY_LOADED_CHUNK_RANGE = 24;
    private static final int TURN_PRIORITY_FORWARD_SCAN_DEPTH = 6;
    static final float TURN_PRIORITY_SCAN_COS_THRESHOLD = 0.45f;
    private static final int IMMEDIATE_LOADED_CHUNK_BUILD_RANGE = 8;
    static final int IMPORTANT_REBUILD_CHUNK_RANGE = 2;
    private static final int LOD_REFRESH_FRAME_INTERVAL = 2;
    private static final int MAX_LOD_RECENCY_DEMOTIONS_PER_PASS = 8;
    static final int LOD_RECENCY_SCRATCH_SIZE = 32768;
    private static final int INTERACTIVE_PRIORITY_SUBMISSIONS_PER_PASS = 8;
    private static final int LOADING_BACKGROUND_SUBMISSIONS_PER_PASS = 128;
    static final int HOT_LOAD_REBUILD_RANGE = 12;
    private static final int TEXTURE_SYNC_PRESSURE_THRESHOLD = 64;
    private static final int PRESSURED_LIGHTMAP_SYNC_FRAME_INTERVAL = 8;
    private static final double TEXTURE_BACKOFF_TRIP_MESH_MS = 6.0;
    private static final double TEXTURE_BACKOFF_HARD_TRIP_MESH_MS = 12.0;
    private static final double TEXTURE_BACKOFF_RECOVERY_MESH_MS = 4.0;
    private static final int TEXTURE_BACKOFF_TRIP_CONSEC = 2;
    private static final int TEXTURE_BACKOFF_RECOVER_CONSEC = 5;
    private static final int BACKED_OFF_LIGHTMAP_SYNC_FRAME_INTERVAL = 32;
    private static volatile java.lang.reflect.Field skyLitFactorField;
    private static volatile java.lang.reflect.Method skyLitProbeGetValueMethod;
    private static volatile boolean skyLitLookupFailed;
    private static MetalWorldRenderer instance;
    final FrustumCuller frustumCuller;
    private final MetalEntityRenderer entityRenderer;
    private final MetalParticleRenderer particleRenderer;
    private final MetalCloudRenderer cloudRenderer;
    private final MetalWeatherRenderer weatherRenderer;
    final ChunkMesher chunkMesher;
    private final MetalTextureManager textureManager;
    private final IOSurfaceBlitter ioSurfaceBlitter;
    private long externalIndexBuffer;
    private final Matrix4f projectionMatrix;
    private final Matrix4f modelViewMatrix;
    private boolean worldLoaded;
    private boolean renderingActive;
    private boolean texturesReady;
    int frameCount;
    int maxMeshes = DEFAULT_MAX_MESHES;
    private int lastDrawnChkCnt;
    volatile double lastScanMs;
    private volatile double lastLodMs;
    private volatile double lastPrepareCullMs;
    private volatile double lastDrawPrepMs;
    private volatile double lastAtlasMs;
    private volatile double lastLightmapMs;
    private volatile double lastNatDrawPrepMs;
    private volatile double lastJavaRenderMs;
    private long lastDiagLogMs;
    private long outlineBufferHandle;
    private long jBuildAcc;
    private int jProfCount = 0;
    private long lastJavaProfileLogMs;
    private boolean gpuDrivenEnabled;
    private MeshShaderBackend meshShaderBackend;
    private ByteBuffer subChkUpBuf;
    private ByteBuffer chunkUniformsBuf;
    private int subChkUpCapacity = 4096;
    private long argumentBufferHandle;
    it.unimi.dsi.fastutil.longs.Long2BooleanOpenHashMap readinessCache;
    it.unimi.dsi.fastutil.longs.Long2BooleanOpenHashMap lightReadinessCache;
    private static final long LIGHT_GRACE_NANOS = 1_500_000_000L;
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
    private int lastLitmapGen = -1;
    private long lastPipeApplied;
    private boolean lastFaceCullApplied = true;
    private int lastRenderDistApplied = Integer.MIN_VALUE;
    private java.nio.ByteBuffer outlineDirectBuf;
    private double lastOutlineBx;
    private double lastOutlineBy;
    private double lastOutlineBz;
    private int lastOutlineDrawCnt = -1;
    private long lastOutlineUpPos = Long.MIN_VALUE;
    private long outlineCachePos = Long.MIN_VALUE;
    private int outlineCacheCnt;
    private int outlineCacheDataLen;
    private float[] outlineLocalVerts = new float[72 * 3];
    private int outlineLocalCnt;
    private BlockState outlineCacheState;
    private final TranslucencySorter translucencySorter = new TranslucencySorter();
    private final float[] gpuFrustumPlanes = new float[24];
    double frameCameraX;
    double frameCameraY;
    double frameCameraZ;
    private float[] outlineVerts = new float[72 * 3];
    private byte[] outlineDataBuf = new byte[72 * 3 * 4];
    private final java.util.ArrayList<float[]> outlineEdges = new java.util.ArrayList<>(32);
    private int ssDown;
    private boolean warnedChkDrop;
    private boolean warnedBDrop;
    private boolean whoopsNoRend;

    public MetalWorldRenderer() {
        this.frustumCuller = new FrustumCuller();
        this.entityRenderer = new MetalEntityRenderer();
        this.particleRenderer = new MetalParticleRenderer();
        this.cloudRenderer = new MetalCloudRenderer();
        this.weatherRenderer = new MetalWeatherRenderer();
        this.chunkMesher = new ChunkMesher();
        this.caveCull = new CaveCull(chunkMesher, cullingOrcreator);
        this.readinessCache = new it.unimi.dsi.fastutil.longs.Long2BooleanOpenHashMap();
        this.lightReadinessCache = new it.unimi.dsi.fastutil.longs.Long2BooleanOpenHashMap();
        this.delayedBlockRebuildFrames.defaultReturnValue(Integer.MIN_VALUE);
        MetalRenderer renderer = MetalRenderClient.getRenderer();
        long device = renderer != null ? renderer.getBackend().getDeviceHandle() : 0;
        this.textureManager = new MetalTextureManager(device);
        try {
            ChunkMesher.configureArena(Minecraft.getInstance().options.renderDistance().get());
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

    // on world load
    public void onWorldLoad() {
        if (worldLoaded && renderingActive) {
            return;
        }
        instance = this;
        lodPolicy.clear();
        lastAtlasApplied = 0;
        lastLitmapGen = -1;
        lastPipeApplied = 0;
        lastRenderDistApplied = Integer.MIN_VALUE;
        lastSkyApplied = Float.NaN;
        lastFogAppliedR = Float.NaN;
        lastOutlineUpPos = Long.MIN_VALUE;
        lastOutlineDrawCnt = -1;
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
            caveCull.start();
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
                subChkUpBuf = ByteBuffer.allocateDirect(subChkUpCapacity * 48)
                        .order(ByteOrder.nativeOrder());
                chunkUniformsBuf = ByteBuffer.allocateDirect(subChkUpCapacity * 16)
                        .order(ByteOrder.nativeOrder());
                if (argumentBufferHandle == 0 && meshShaderBackend != null &&
                        meshShaderBackend.areMeshShadersAvailable()) {
                    argumentBufferHandle = NativeBridge.nCreateBuffer(handle,
                            subChkUpCapacity * 16,
                            NativeMemory.STORAGE_MODE_SHARED);
                    if (argumentBufferHandle != 0) {
                        MetalLogger.info("mesh arg buf: h=%d sz=%d",
                                argumentBufferHandle, subChkUpCapacity * 16);
                    }
                }
            }
            applyFeatureConfig(MetalRenderClient.getConfig());
            boolean meshShadersActive = NativeBridge.isLibLoaded() && NativeBridge.nAreMeshShadersActive();
            MetalLogger.info("gpu pipeline weady (mesh=%s on=%s)",
                    meshShadersActive ? "on" : (meshShadersSupported ? "avail" : "no"),
                    gpuDrivenEnabled ? "yes" : "no");
            MetalLogger.info("world wendew on (" + w + "x" + h + ")");
        } else if (!whoopsNoRend) {
            whoopsNoRend = true;
            MetalLogger.warn(
                    "world load before wendewer weady; capture deferred");
        }
    }

    // on world unload
    public void onWorldUnload() {
        com.pebbles_boon.metalrender.render.far.FarTerrainManager.get().onWorldUnload();
        caveCull.stop();
        worldLoaded = false;
        renderingActive = false;
        texturesReady = false;
        try {
            entityRenderer.shutdown();
        } catch (Throwable ignored) {
            // ignore
        }
        try {
            particleRenderer.shutdown();
        } catch (Throwable ignored) {
            // ignore
        }
        try {
            cloudRenderer.shutdown();
        } catch (Throwable ignored) {
            // ignore
        }
        try {
            weatherRenderer.shutdown();
        } catch (Throwable ignored) {
            // ignore
        }
        try {
            textureManager.destroy();
        } catch (Throwable ignored) {
            // ignore
        }
        try {
            if (ioSurfaceBlitter != null) {
                ioSurfaceBlitter.destroy();
            }
        } catch (Throwable ignored) {
            // ignore
        }
        try {
            chunkMesher.clear();
        } catch (Throwable ignored) {
            // ignore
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
        warnedChkDrop = false;
        warnedBDrop = false;
        whoopsNoRend = false;
        delayedBlockRebuildFrames.clear();
        urgentEditSet.clear();
        lightUpdates.clear();
        synchronized (darkBuilt) {
            darkBuilt.clear();
        }
        frameCount = 0;
        lastDrawnChkCnt = 0;
        if (meshShaderBackend != null) {
            try {
                meshShaderBackend.shutdown();
            } catch (Throwable ignored) {
                // ignore
            }
            meshShaderBackend = null;
        }
        gpuDrivenEnabled = false;
        if (instance == this) {
            instance = null;
        }
        subChkUpBuf = null;
        chunkUniformsBuf = null;
        if (argumentBufferHandle != 0) {
            try {
                NativeBridge.nDestroyBuffer(argumentBufferHandle);
            } catch (Throwable ignored) {
                // ignore
            }
            argumentBufferHandle = 0;
        }
        if (outlineBufferHandle != 0) {
            try {
                NativeBridge.nDestroyBuffer(outlineBufferHandle);
            } catch (Throwable ignored) {
                // ignore
            }
            outlineBufferHandle = 0;
        }
        try {
            NativeBridge.nFlushDeferredDeletions();
        } catch (Throwable ignored) {
            // ignore
        }
        try {
            com.pebbles_boon.metalrender.nativebridge.ResidencySetManager.shutdown();
        } catch (Throwable ignored) {
            // ignore
        }
        try {
            cullingOrcreator.shutdown();
        } catch (Throwable ignored) {
            // ignore
        }
        try {
            translucencySorter.shutdown();
        } catch (Throwable ignored) {
            // ignore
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

    static int currentInFlightBudget() {
        try {
            BuildBudgetEstimator estimator = PerformanceController.getBudgetEstimator();
            if (estimator != null) {
                return estimator.recommendedInFlight();
            }
        } catch (Exception ignored) {
        }
        return 256;
    }

    // prepare meshes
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
        if (mc.player != null)
            chunkMesher.updateBuildRange(mc.player.chunkPosition().x(), mc.player.chunkPosition().z(),
                    mc.options.renderDistance().get());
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
            updateTexBackoffState();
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
            if (frameCount % lightmapInterval == 0 || textureManager.isLightmapFailing()) {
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
            lodWork.refreshLodRing(mc);
            if (frameCount % LOD_REFRESH_FRAME_INTERVAL == 0 && lodStart - lastLodTierNs >= LOD_TIER_MIN_INTERVAL_NS) {
                lastLodTierNs = lodStart;
                lodWork.refreshLodTiers(mc);
                lodWork.updateLodRecencyEviction(mc);
            }
            long lodNs = System.nanoTime() - lodStart;
            lastLodMs = lodNs / 1_000_000.0;
            MetalRenderProfiler.getInstance().recordLodTime(lodNs);

            if (mc.player != null && (frameCount % 120 == 60 || (CIRCULAR_DISTANCE
                    && (mc.player.chunkPosition().x() != lastPruneChunkX
                            || mc.player.chunkPosition().z() != lastPruneChunkZ)))) {
                try {
                    org.joml.Vector3f pruneCam = new org.joml.Vector3f(
                            (float) mc.player.getX(), (float) mc.player.getY(), (float) mc.player.getZ());
                    lodWork.pruneFarMeshes(mc, pruneCam);
                    lastPruneChunkX = mc.player.chunkPosition().x();
                    lastPruneChunkZ = mc.player.chunkPosition().z();
                } catch (Exception ignored) {
                }
            }
            long drawPrepStart = System.nanoTime();
            letBGo();
            scan.buildPendingChunkMeshes(mc);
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
                        chunkMesher.avgSecMs(),
                        chunkMesher.getVisibleSectionLatencySamples(),
                        chunkMesher.avgBUpdMs(),
                        chunkMesher.getBlockUpdateLatencySamples(),
                        chunkMesher.visSecs(),
                        chunkMesher.getTrackedBlockUpdateCount());
                jBuildAcc = 0;
                jProfCount = 0;
            }
        }
    }

    // begin frame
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
        caveCull.update(cameraX, cameraY, cameraZ);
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
        lastDrawnChkCnt = 0;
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
            int lightmapGeneration = textureManager.getLightmapGeneration();
            if (lightmap != 0 && lightmapGeneration != lastLitmapGen) {
                renderer.bindTexture(lightmap, 1);
                lastLitmapGen = lightmapGeneration;
            }
        }
        NativeBridge.nSetReuseTerrainFrame(false);
        try {
            net.minecraft.client.Minecraft fmc = net.minecraft.client.Minecraft.getInstance();
            org.joml.Vector3fc look = fmc.gameRenderer.mainCamera().forwardVector();
            com.pebbles_boon.metalrender.render.far.FarTerrainManager.get().setView(projectionMatrix.m11(),
                    projectionMatrix.m00(), fmc.getWindow().getHeight(), look.x(), look.z());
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
                    lastPipeApplied = inhousePipeline;
                }
                float skyFactor = resolveSkyLitFactor(camera, tickDelta);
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
                                subChkUpCapacity * 16,
                                NativeMemory.STORAGE_MODE_SHARED);
                    }
                }
                long ibHandle = chunkMesher.getGlobalIndexBuffer();
                if (external) {
                    externalIndexBuffer = ibHandle;
                    if (ChunkMesher.tiersActive()) {
                        NativeBridge.nTerrainPrepare();
                    }
                } else if (ibHandle != 0) {
                    long drawPrepStart = System.nanoTime();
                    int drawn = NativeBridge.nDrawAllVisibleChunks(frameCtx, ibHandle);
                    long nativeNs = System.nanoTime() - drawPrepStart;
                    lastNatDrawPrepMs = nativeNs / 1_000_000.0;
                    MetalRenderProfiler.getInstance().recordNativeDrawPrepTime(nativeNs);
                    lastDrawnChkCnt = drawn;
                    MetalRenderProfiler.getInstance().incrementChunksDrawn(drawn);
                    if (frameCount < 10 || frameCount % 1000 == 0) {
                        MetalLogger.debug("frame %d: drew %d chunks",
                                frameCount, lastDrawnChkCnt);
                    }
                } else {
                    lastDrawnChkCnt = 0;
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

    private static float resolveSkyLitFactor(Camera camera, float tickDelta) {
        if (camera == null || skyLitLookupFailed) {
            return 1.0f;
        }
        Object attributeProbe = camera.attributeProbe();
        if (attributeProbe == null) {
            return 1.0f;
        }
        try {
            java.lang.reflect.Field factorField = skyLitFactorField;
            java.lang.reflect.Method getValueMethod = skyLitProbeGetValueMethod;
            if (factorField == null || getValueMethod == null) {
                Class<?> attributesClass = Class.forName(
                        "net.minecraft.world.attribute.EnvironmentAttributes");
                factorField = attributesClass.getField("SKY_LIGHT_FACTOR");
                getValueMethod = attributeProbe.getClass().getMethod(
                        "getValue", factorField.getType(), float.class);
                skyLitFactorField = factorField;
                skyLitProbeGetValueMethod = getValueMethod;
            }
            Object value = getValueMethod.invoke(attributeProbe,
                    factorField.get(null), tickDelta);
            if (value instanceof Number number) {
                return number.floatValue();
            }
        } catch (ReflectiveOperationException | RuntimeException ignored) {
            skyLitLookupFailed = true;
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

    public void endFrame(
            java.util.List<net.minecraft.client.renderer.state.level.BlockBreakingRenderState> breakingStates,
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
            long pso = host != null
                    ? host.terrainPipelineOverride(com.pebbles_boon.metalrender.api.ShaderHost.PASS_OPAQUE)
                    : 0L;
            if (host != null) {
                host.onTerrainEncoder(encoder, com.pebbles_boon.metalrender.api.ShaderHost.PASS_OPAQUE, width, height);
            }
            int drawn = pso != 0L ? NativeBridge.nTerrainExternalDrawEx(encoder, ib, width, height, pso)
                    : NativeBridge.nTerrainExternalDraw(encoder, ib, width, height);
            long nativeNs = System.nanoTime() - drawPrepStart;
            lastNatDrawPrepMs = nativeNs / 1_000_000.0;
            MetalRenderProfiler.getInstance().recordNativeDrawPrepTime(nativeNs);
            lastDrawnChkCnt = drawn;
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
                .createRenderPass(() -> label, PassLayouts.of("metalrender_draw", target), target.getColorTextureView(),
                        java.util.Optional.empty(),
                        target.getDepthTextureView(), java.util.OptionalDouble.empty())) {
            runBackendDraw(pass, label, draw);
        }
    }

    private void runBackendDraw(com.mojang.renderpearl.api.commands.RenderPass pass, String label,
            ExternalDraw draw) {
        Object backend = ((com.pebbles_boon.metalrender.mixins.accessor.RenderPassAccessor) (Object) pass)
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
        if (nearTerrain && ChunkMesher.tiersActive()) {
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
            if (posKey == outlineCachePos && outlineLocalCnt > 0
                    && mc.level.getBlockState(pos) == outlineCacheState) {
                lineVertexCount = outlineLocalCnt;
                drawVertexCount = outlineCacheCnt;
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
                outlineLocalCnt = lineVertexCount;
                outlineCachePos = posKey;
                outlineCacheCnt = drawVertexCount;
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
            if (outlineBufferHandle == 0 || dataLen > outlineBufSize) {
                if (outlineBufferHandle != 0) {
                    NativeBridge.nDestroyBuffer(outlineBufferHandle);
                }
                outlineBufferHandle = NativeBridge.nCreateBuffer(
                        device, dataLen, NativeMemory.STORAGE_MODE_SHARED);
                outlineBufSize = dataLen;
            }
            NativeBridge.nUploadBufferDataDirect(outlineBufferHandle, outlineDirectBuf, 0, dataLen);
            NativeBridge.nSetDebugColor(frameCtx, 0.0f, 0.0f, 0.0f, 0.4f);
            NativeBridge.nDrawTriangleBuffer(frameCtx, outlineBufferHandle, drawVertexCount);
        } catch (Exception e) {
            MetalLogger.error("[blockoutline] eww: %s", e.getMessage());
        }
    }

    private int outlineBufSize = 0;

    final it.unimi.dsi.fastutil.longs.LongOpenHashSet pendingBuildSet = new it.unimi.dsi.fastutil.longs.LongOpenHashSet();
    final it.unimi.dsi.fastutil.longs.LongArrayList sortedBuildList = new it.unimi.dsi.fastutil.longs.LongArrayList();
    private final it.unimi.dsi.fastutil.longs.LongOpenHashSet urgentEditSet = new it.unimi.dsi.fastutil.longs.LongOpenHashSet();
    private final java.util.Set<Long> lightUpdates = java.util.concurrent.ConcurrentHashMap.newKeySet();
    private static final int URGENT_EDIT_MAX_PER_FRAME = 32;
    boolean sortedListDirty = true;
    private int hotStreak = 0;
    private int coolStreak = 0;
    private boolean textureBackoffActive = false;
    float cachedForwardX = 0, cachedForwardZ = 1;
    int lastScanPlayerCX = Integer.MIN_VALUE, lastScanPlayerCZ = Integer.MIN_VALUE;
    int lastScanRenderDist = -1;
    int turnPriorityFrames = 0;
    int lodRefreshCursor = 0;
    int lodRefreshPlayerCX = Integer.MIN_VALUE;
    int lodRefreshPlayerCZ = Integer.MIN_VALUE;
    int lodRefreshThermalBias = Integer.MIN_VALUE;
    int lodRefreshMeshGen = Integer.MIN_VALUE;
    int lodRingPlayerCX = Integer.MIN_VALUE;
    int lodRingPlayerCZ = Integer.MIN_VALUE;
    int lodRingMeshGen = Integer.MIN_VALUE;
    int lodRingThermalBias = Integer.MIN_VALUE;
    double lodRingPlayerX = Double.NaN;
    double lodRingPlayerZ = Double.NaN;
    double lodRefreshPlayerX = Double.NaN;
    double lodRefreshPlayerZ = Double.NaN;
    int lodRingCursor;
    boolean lodRingBacklog = false;
    final it.unimi.dsi.fastutil.longs.LongOpenHashSet lodRingBoostKeys = new it.unimi.dsi.fastutil.longs.LongOpenHashSet();
    final LodPolicy lodPolicy = new LodPolicy();

    boolean scanDirty = true;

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

    private final int[] lodRecencyFrames = new int[LOD_RECENCY_SCRATCH_SIZE];
    private boolean canLodRecNative;
    private int lodDiagScanCounter;

    int scanFrameCounter = 0;
    int scanFrontierRing = 0;

    public MetalEntityRenderer getEntityRenderer() {
        return entityRenderer;
    }

    public MetalParticleRenderer getParticleRenderer() {
        return particleRenderer;
    }

    public ChunkMesher getChunkMesher() {
        return chunkMesher;
    }

    public int getLastDrawnChunkCount() {
        return lastDrawnChkCnt;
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
        return lastNatDrawPrepMs;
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
    private long lastLodTierNs;

    public static boolean shouldBlitAt(String timingPoint) {
        return "flip_head".equals(timingPoint) || "before_hand".equals(timingPoint);
    }

    boolean shouldPinLoadedMeshes(Minecraft mc) {
        return mc != null &&
                mc.options.renderDistance().get() >= PINNED_RENDER_DISTANCE;
    }

    public static String getBlitTimingMode() {
        return "flip_head";
    }

    public void forceBlitNow() {
        if (ioSurfaceBlitter == null || maybeHoldSs()) {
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
                    PassLayouts.of("metalrender_terrain_blit", mc.gameRenderer.mainRenderTarget().getColorTextureView(),
                            null),
                    mc.gameRenderer.mainRenderTarget().getColorTextureView(),
                    java.util.Optional.empty())) {
                ioSurfaceBlitter.blit(handle);
            }
        } else {
            ioSurfaceBlitter.blit(handle);
        }
    }

    private boolean maybeHoldSs() {
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.options == null || mc.options.keyScreenshot == null) {
            return false;
        }
        if (mc.options.keyScreenshot.isDown()) {
            ssDown = 4;
            return true;
        }
        if (ssDown > 0) {
            ssDown--;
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
            synchronized (darkBuilt) {
                darkBuilt.clear();
            }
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
            scan.scanRingsInRange(mc.level, playerChunkX, playerChunkZ, playerSectionY, 0,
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
            if (!warnedChkDrop) {
                warnedChkDrop = true;
                MetalLogger.warn(
                        "chunk load drop [%d,%d] (loaded=%s active=%s)",
                        chunkX, chunkZ, worldLoaded, renderingActive);
            }
            return;
        }
        warnedChkDrop = false;
        boolean highPriorityChunk = shouldPrioritizeLoadedChk(chunkX, chunkZ);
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
                    enqueueSecBuild(chunkX, worldY, chunkZ);
                }
            } else {
                enqueueSecBuild(chunkX, worldY, chunkZ);
            }
            getSide(chunkX, worldY, chunkZ, chunkX - 1, chunkZ);
            getSide(chunkX, worldY, chunkZ, chunkX + 1, chunkZ);
            refreshLoadedNbSec(chunkX, worldY - 1, chunkZ);
            refreshLoadedNbSec(chunkX, worldY + 1, chunkZ);
            getSide(chunkX, worldY, chunkZ, chunkX, chunkZ - 1);
            getSide(chunkX, worldY, chunkZ, chunkX, chunkZ + 1);
        }
        if (MetalRenderConfig.isDeepDebugActive()) {
            MetalLogger.debug(
                    "chunk_load: c=[%d,%d] sec=%d air=%d d=%d imm=%s pri=%s p=%d cp=%d",
                    chunkX, chunkZ, sections.length, nonAirSections, loadedChunkDistance,
                    immediateBuildChunk, highPriorityChunk, pendingBuildSet.size(),
                    chunkMesher.getPendingCount());
        }
        requeueNbsNowReady(mc, chunkX - 1, chunkZ);
        requeueNbsNowReady(mc, chunkX + 1, chunkZ);
        requeueNbsNowReady(mc, chunkX, chunkZ - 1);
        requeueNbsNowReady(mc, chunkX, chunkZ + 1);
    }

    private void requeueNbsNowReady(Minecraft mc, int chunkX, int chunkZ) {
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
            chunkMesher.noteSectionAvailable(chunkX, worldY, chunkZ);
            if (!chunkMesher.hasMesh(chunkX, worldY, chunkZ) &&
                    isSectionBuildReady(mc.level, chunkX, worldY, chunkZ)) {
                if (pendingBuildSet.add(packChunkKey(chunkX, worldY, chunkZ))) {
                    sortedListDirty = true;
                    queued++;
                }
            } else if (chunkMesher.hasMeshIgnoreDirty(chunkX, worldY, chunkZ)) {
                chunkMesher.contentChanged(chunkX, worldY, chunkZ, "chunk_load");
                enqueueSecBuild(chunkX, worldY, chunkZ);
            }
        }
        if (queued > 0 || MetalRenderConfig.isDeepDebugActive()) {
            MetalLogger.debug("requeue_ready: nb=[%d,%d] q=%d p=%d",
                    chunkX, chunkZ, queued, pendingBuildSet.size());
        }
    }

    private boolean shouldPrioritizeLoadedChk(int chunkX, int chunkZ) {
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

    boolean isInForwardPriorityCone(int dx, int dz) {
        float forwardDot = dx * cachedForwardX + dz * cachedForwardZ;
        if (forwardDot <= 0.0f) {
            return false;
        }
        float distSq = (dx * dx) + (dz * dz);
        float minForwardDotSq = TURN_PRIORITY_SCAN_COS_THRESHOLD * TURN_PRIORITY_SCAN_COS_THRESHOLD;
        return forwardDot * forwardDot >= distSq * minForwardDotSq;
    }

    boolean isImportantPendingBuild(int dx, int dz, int chunkDist) {
        if (chunkDist <= IMPORTANT_REBUILD_CHUNK_RANGE) {
            return true;
        }
        return turnPriorityFrames > 0 &&
                chunkDist <= TURN_PRIORITY_LOADED_CHUNK_RANGE &&
                isInForwardPriorityCone(dx, dz);
    }

    boolean isSectionBuildReady(ClientLevel world, int chunkX, int chunkY,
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

    boolean isSectionLightReady(ClientLevel world, int chunkX, int chunkY,
            int chunkZ) {
        long key = packChunkKey(chunkX, chunkY, chunkZ);
        if (lightReadinessCache.containsKey(key)) {
            return lightReadinessCache.get(key);
        }
        boolean ready = canSecLit(world, chunkX, chunkY, chunkZ);
        lightReadinessCache.put(key, ready);
        return ready;
    }

    private boolean canSecLit(ClientLevel world, int chunkX,
            int chunkY, int chunkZ) {
        try {
            if (!world.dimensionType().hasSkyLight()) {
                return true;
            }
            if (world.getChunkSource().getLightEngine().lightOnInColumn(SectionPos.getZeroNode(chunkX, chunkZ))) {
                return true;
            }
        } catch (Exception ignored) {
            return true;
        }
        long firstSeen = chunkMesher.getSectionAvailableNanos(chunkX, chunkY, chunkZ);
        if (firstSeen == 0L) {
            chunkMesher.noteSectionAvailable(chunkX, chunkY, chunkZ);
            return false;
        }
        if (System.nanoTime() - firstSeen < LIGHT_GRACE_NANOS) {
            return false;
        }
        synchronized (darkBuilt) {
            darkBuilt.add(packChunkKey(chunkX, chunkY, chunkZ));
        }
        return true;
    }

    private final it.unimi.dsi.fastutil.longs.LongOpenHashSet darkBuilt = new it.unimi.dsi.fastutil.longs.LongOpenHashSet();

    private void recheckDarkBuilt(ClientLevel world) {
        if (world == null || (frameCount % 20) != 0) {
            return;
        }
        synchronized (darkBuilt) {
            if (darkBuilt.isEmpty()) {
                return;
            }
            var engine = world.getChunkSource().getLightEngine();
            var it = darkBuilt.iterator();
            int checked = 0;
            while (it.hasNext() && checked++ < 64) {
                long key = it.nextLong();
                int cx = unpackChunkX(key), cy = unpackChunkY(key), cz = unpackChunkZ(key);
                if (!engine.lightOnInColumn(SectionPos.getZeroNode(cx, cz))) {
                    continue;
                }
                it.remove();
                if (chunkMesher.hasMeshIgnoreDirty(cx, cy, cz) || chunkMesher.isBuildPending(cx, cy, cz)) {
                    chunkMesher.contentChanged(cx, cy, cz, "light_late");
                    queueUrgentEdit(cx, cy, cz);
                }
            }
        }
    }

    public void onLightDataApplied(int chunkX, int chunkY, int chunkZ) {
        onLightDataApplied(chunkX, chunkY, chunkZ, false, false, 0L);
    }

    public void queueLightSectionRebuild(int chunkX, int chunkY, int chunkZ) {
        lightUpdates.add(packChunkKey(chunkX, chunkY, chunkZ));
    }

    void drainLightSectionRebuilds() {
        recheckDarkBuilt(Minecraft.getInstance().level);
        for (long key : lightUpdates) {
            if (!lightUpdates.remove(key))
                continue;
            int cx = unpackChunkX(key), cy = unpackChunkY(key), cz = unpackChunkZ(key);
            if (!chunkMesher.hasMeshIgnoreDirty(cx, cy, cz) && !chunkMesher.isBuildPending(cx, cy, cz))
                continue;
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
                    enqueueSecBuild(chunkX, chunkY, chunkZ);
                }
            }
        } catch (Exception ignored) {
        }
    }

    private static long readinessColumnKey(int chunkX, int chunkZ) {
        return ((long) chunkX << 32) | (chunkZ & 0xFFFFFFFFL);
    }

    private void updateTexBackoffState() {
        BuildBudgetEstimator estimator = PerformanceController.getBudgetEstimator();
        double meshMs = estimator != null ? estimator.getEwmaMeshMs() : 0.0;
        if (meshMs > TEXTURE_BACKOFF_HARD_TRIP_MESH_MS) {
            textureBackoffActive = true;
            hotStreak = TEXTURE_BACKOFF_TRIP_CONSEC;
            coolStreak = 0;
            return;
        }
        if (meshMs > TEXTURE_BACKOFF_TRIP_MESH_MS) {
            hotStreak++;
            coolStreak = 0;
            if (hotStreak >= TEXTURE_BACKOFF_TRIP_CONSEC) {
                textureBackoffActive = true;
            }
        } else if (meshMs < TEXTURE_BACKOFF_RECOVERY_MESH_MS) {
            coolStreak++;
            hotStreak = 0;
            if (coolStreak >= TEXTURE_BACKOFF_RECOVER_CONSEC) {
                textureBackoffActive = false;
            }
        } else {
            hotStreak = 0;
            coolStreak = 0;
        }
    }

    private void enqueueSecBuild(int chunkX, int worldY, int chunkZ) {
        var mc = Minecraft.getInstance();
        if (CIRCULAR_DISTANCE && mc.player != null && !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                mc.player.chunkPosition().x(), mc.player.chunkPosition().z(), mc.options.renderDistance().get(), chunkX,
                chunkZ))
            return;
        if (pendingBuildSet.add(packChunkKey(chunkX, worldY, chunkZ))) {
            sortedListDirty = true;
            scanDirty = true;
        }
    }

    private void refreshLoadedNbSec(int chunkX, int worldY,
            int chunkZ) {
        if (!chunkMesher.hasMeshIgnoreDirty(chunkX, worldY, chunkZ)) {
            return;
        }

        chunkMesher.contentChanged(chunkX, worldY, chunkZ, "neighbor_vertical");
        enqueueSecBuild(chunkX, worldY, chunkZ);
    }

    private void getSide(int fromChunkX, int worldY, int fromChunkZ,
            int nx, int nz) {
        if (!chunkMesher.hasMeshIgnoreDirty(nx, worldY, nz)) {
            return;
        }
        chunkMesher.contentChanged(nx, worldY, nz, "neighbor_horizontal");
        enqueueSecBuild(nx, worldY, nz);
    }

    public void scheduleSectionRebuild(int blockX, int blockY, int blockZ) {
        com.pebbles_boon.metalrender.render.far.FarTerrainManager.get().onBlockChanged(blockX, blockZ);
        if (!worldLoaded || !renderingActive) {
            if (!warnedBDrop) {
                warnedBDrop = true;
                MetalLogger.warn(
                        "block rebuild drop [%d,%d,%d]",
                        blockX, blockY, blockZ);
            }
            return;
        }
        warnedBDrop = false;
        int cx = blockX >> 4;
        int cy = blockY >> 4;
        int cz = blockZ >> 4;
        chunkMesher.noteBlockUpdate(cx, cy, cz);
        chunkMesher.contentChanged(cx, cy, cz, "block_update");
        delayBSecRebuild(cx, cy, cz);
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
                        markDirtyAndQ(cx + dx, cy + dy, cz + dz);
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

    private void markDirtyAndQ(int chunkX, int sectionY, int chunkZ) {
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

    private void delayBSecRebuild(int chunkX, int sectionY, int chunkZ) {
        queueUrgentEdit(chunkX, sectionY, chunkZ);
    }

    int drainUrgentBlockEdits() {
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

    private void letBGo() {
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
