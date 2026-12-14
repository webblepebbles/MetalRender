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
import static com.pebbles_boon.metalrender.render.ChunkKeys.*;

final class CaveCull {
    private final ChunkMesher chunkMesher;
    private final CullingOrcreator cullingOrcreator;

    CaveCull(ChunkMesher chunkMesher, CullingOrcreator cullingOrcreator) {
        this.chunkMesher = chunkMesher;
        this.cullingOrcreator = cullingOrcreator;
    }

    static final boolean CAVE_CULLING = MetalRenderConfig.getBool("metalrender.caveCulling", true);
    private final Object caveLock = new Object();
    private volatile it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap sectionConn = new it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap();
    private volatile Thread caveWorker;
    private volatile CaveRequest caveRequest;
    private volatile CaveRequest caveHandledRequest;
    private volatile CaveResult caveResult;
    private CaveResult uploadedCaveRes;
    private volatile double caveLastWalkMs;
    private volatile long caveWalkCount;
    private volatile long caveWalkReuseCount;
    private boolean caveNatActive;

    private record CaveRequest(int x, int y, int z, int radius, int minY, int maxY, long generation) {
    }

    private record CaveResult(CaveRequest request, long[] keys, double millis) {
    }

    void start() {
        if (!CAVE_CULLING || caveWorker != null)
            return;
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
                        if (caveWorker != worker)
                            return;
                        long remaining = 100_000_000L - (System.nanoTime() - lastStart);
                        if (caveRequest != null && caveRequest != caveHandledRequest && remaining <= 0)
                            break;
                        caveLock.wait(caveRequest != null && caveRequest != caveHandledRequest
                                ? Math.max(1, (remaining + 999999) / 1000000)
                                : 0);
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
                            if ((i & 255) == 0 && worker.isInterrupted())
                                return;
                            var mesh = snapshot[i];
                            long key = packChunkKey(mesh.chunkX, mesh.chunkY, mesh.chunkZ);
                            freshMasks.put(key, dirty.contains(key) ? (1L << 36) - 1 : mesh.visibilityMask);
                        }
                        if (caveWorker != worker || chunkMesher.getConnectivityGeneration() != request.generation)
                            continue;
                        connectivityChanged = masks == null || !masks.equals(freshMasks);
                        if (connectivityChanged)
                            masks = freshMasks;
                        masksGeneration = request.generation;
                        synchronized (caveLock) {
                            if (caveWorker != worker)
                                return;
                            sectionConn = freshMasks;
                        }
                    }
                    if (!connectivityChanged && lastComputed != null
                            && lastComputed.request.x == request.x && lastComputed.request.y == request.y
                            && lastComputed.request.z == request.z
                            && lastComputed.request.radius == request.radius
                            && lastComputed.request.minY == request.minY && lastComputed.request.maxY == request.maxY) {
                        caveWalkReuseCount++;
                        if (caveWorker == worker && caveRequest == request)
                            caveResult = new CaveResult(request, lastComputed.keys, lastComputed.millis);
                        continue;
                    }
                    long[] visible = cullingOrcreator.computeVisibleLoadedSections(request.x, request.y, request.z,
                            request.radius, request.minY, request.maxY, masks);
                    CaveResult result = new CaveResult(request, visible, (System.nanoTime() - lastStart) / 1_000_000.0);
                    caveWalkCount++;
                    lastComputed = result;
                    if (caveWorker == worker) {
                        caveLastWalkMs = result.millis;
                        if (caveRequest == request)
                            caveResult = result;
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

    void stop() {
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
        sectionConn = new it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap();
        uploadedCaveRes = null;
        caveLastWalkMs = 0;
        caveNatActive = false;
        if (NativeBridge.isLibLoaded())
            NativeBridge.nSetVisibleSections(null, 0);
        MetalRenderProfiler.getInstance().setCaveVisibility(0, 0);
    }

    void update(double cameraX, double cameraY, double cameraZ) {
        var mc = Minecraft.getInstance();
        if (!CAVE_CULLING || caveWorker == null || mc.level == null || !NativeBridge.isLibLoaded())
            return;
        int x = (int) Math.floor(cameraX / 16), y = (int) Math.floor(cameraY / 16), z = (int) Math.floor(cameraZ / 16);
        int radius = mc.options.renderDistance().get(), minY = mc.level.getMinSectionY(),
                maxY = mc.level.getMaxSectionY();
        long generation = chunkMesher.getConnectivityGeneration();
        synchronized (caveLock) {
            if (caveRequest == null || caveRequest.x != x || caveRequest.y != y
                    || caveRequest.z != z || caveRequest.radius != radius || caveRequest.minY != minY
                    || caveRequest.maxY != maxY
                    || caveRequest.generation != generation) {
                boolean pending = caveRequest != null && caveRequest != caveHandledRequest;
                caveRequest = new CaveRequest(x, y, z, radius, minY, maxY, generation);
                if (!pending)
                    caveLock.notifyAll();
            }
        }
        CaveResult result = caveResult;
        boolean fresh = result != null && result.request == caveRequest
                && result.request.generation == chunkMesher.getConnectivityGeneration();
        if (fresh) {
            if (uploadedCaveRes != result || (!caveNatActive && result.keys.length > 0)) {
                NativeBridge.nSetVisibleSections(result.keys, result.keys.length);
                uploadedCaveRes = result;
                caveNatActive = result.keys.length > 0;
            }
        } else if (caveNatActive) {
            NativeBridge.nSetVisibleSections(null, 0);
            caveNatActive = false;
            uploadedCaveRes = null;
        }
        MetalRenderProfiler.getInstance().setCaveVisibility(
                fresh && caveNatActive ? result.keys.length : chunkMesher.getMeshCount(),
                caveLastWalkMs);
        MetalRenderProfiler.getInstance().setCaveWorkCounts(caveWalkCount, caveWalkReuseCount);
    }
}
