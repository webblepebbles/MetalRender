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

final class ChunkScan {
    private final MetalWorldRenderer r;

    ChunkScan(MetalWorldRenderer r) {
        this.r = r;
    }

    static final class PendingBuildCandidate {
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

    // build pending chunk meshes
    void buildPendingChunkMeshes(Minecraft mc) {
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
            float turnDot = r.cachedForwardX * nextForwardX + r.cachedForwardZ * nextForwardZ;
            r.cachedForwardX = nextForwardX;
            r.cachedForwardZ = nextForwardZ;
            if (turnDot < BUILD_SORT_REORDER_DOT_THRESHOLD) {
                if (r.turnPriorityFrames == 0) {
                    if (!r.pendingBuildSet.isEmpty()) {
                        r.sortedListDirty = true;
                    }
                    r.turnPriorityFrames = TURN_PRIORITY_SCAN_FRAMES;
                    r.scanFrontierRing = MetalWorldRenderer.HOT_LOAD_REBUILD_RANGE + 1;
                    r.scanFrameCounter = 0;
                }
            }
        }
        long scanGateNs = System.nanoTime();
        boolean scanDue = scanGateNs - lastScanCallNs >= SCAN_MIN_INTERVAL_NS
                || r.scanDirty
                || mc.player == null
                || mc.player.chunkPosition().x() != r.lastScanPlayerCX
                || mc.player.chunkPosition().z() != r.lastScanPlayerCZ;
        if (scanDue && (r.pendingBuildSet.size() < CHUNK_SCAN_SATURATED_THRESHOLD ||
                (r.frameCount & 1) == 0)) {
            long scanStart = scanGateNs;
            lastScanCallNs = scanGateNs;
            scanNowNs = scanGateNs;
            scanForPendingChunks(mc);
            long scanNs = System.nanoTime() - scanStart;
            r.lastScanMs = scanNs / 1_000_000.0;
            MetalRenderProfiler.getInstance().recordScanTime(scanNs);
        }
        if (mc.player != null) {
            r.drainLightSectionRebuilds();
            int playerChunkX = mc.player.chunkPosition().x();
            int playerChunkZ = mc.player.chunkPosition().z();
            int playerSectionY = mc.player.getBlockY() >> 4;
            boolean turnBurstActive = r.turnPriorityFrames > 0;
            int mesherPending = r.chunkMesher.getPendingCount();
            int visibleBacklog = r.pendingBuildSet.size() + mesherPending;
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
            r.drainUrgentBlockEdits();
            buildFromPendingSet(playerChunkX, playerSectionY, playerChunkZ,
                    buildBudget, minBuilds, highPrioritySubmissions);

            if (r.turnPriorityFrames > 0) {
                r.turnPriorityFrames--;
            }
        }
    }

    void scanForPendingChunks(Minecraft mc) {
        ClientLevel world = mc.level;
        if (world == null)
            return;
        if (mc.player == null)
            return;
        int renderDist = mc.options.renderDistance().get();
        int mesherPending = r.chunkMesher.getPendingCount();
        int visibleBacklog = r.pendingBuildSet.size() + mesherPending;
        boolean scanPressured = visibleBacklog >= CHUNK_SCAN_PRESSURE_THRESHOLD;
        boolean scanSaturated = visibleBacklog >= CHUNK_SCAN_SATURATED_THRESHOLD;
        int closeRange = Math.min(MetalWorldRenderer.HOT_LOAD_REBUILD_RANGE, renderDist);
        if (scanSaturated) {
            closeRange = Math.min(closeRange, SATURATED_CLOSE_SCAN_RANGE);
        } else if (scanPressured) {
            closeRange = Math.min(closeRange, PRESSURED_CLOSE_SCAN_RANGE);
        }
        int playerChunkX = mc.player.chunkPosition().x();
        int playerChunkZ = mc.player.chunkPosition().z();
        int playerSectionY = mc.player.getBlockY() >> 4;
        if (scanSaturated) {
            if ((r.frameCount % 10) == 0) {
                int keep = Math.max(closeRange,
                        r.scanFrontierRing + NORMAL_FRONTIER_RING_SCAN_SPAN);
                trimPendingBuildSet(playerChunkX, playerChunkZ, keep);
                visibleBacklog = r.pendingBuildSet.size() + mesherPending;
                scanPressured = visibleBacklog >= CHUNK_SCAN_PRESSURE_THRESHOLD;
                scanSaturated = visibleBacklog >= CHUNK_SCAN_SATURATED_THRESHOLD;
            }
        }
        boolean playerMovedChunk = (playerChunkX != r.lastScanPlayerCX || playerChunkZ != r.lastScanPlayerCZ);
        boolean renderDistChanged = (renderDist != r.lastScanRenderDist);
        if (playerMovedChunk || renderDistChanged) {
            r.lastScanPlayerCX = playerChunkX;
            r.lastScanPlayerCZ = playerChunkZ;
            r.lastScanRenderDist = renderDist;
            r.sortedListDirty = true;
            if (renderDistChanged) {
                r.pendingBuildSet.clear();
                scanRingsInRange(world, playerChunkX, playerChunkZ, playerSectionY, 0,
                        closeRange);
                r.scanFrontierRing = closeRange + 1;
                r.scanFrameCounter = 0;
            } else {
                scanRingsInRange(world, playerChunkX, playerChunkZ, playerSectionY, 0,
                        closeRange);
                r.scanFrontierRing = closeRange + 1;
            }
        }
        long nowNs = System.nanoTime();
        boolean fullRescanDue = lastFullRescanNs == 0L ||
                nowNs - lastFullRescanNs >= FULL_RENDERDIST_RESCAN_INTERVAL_NS;
        r.scanFrameCounter++;
        if (fullRescanDue) {
            scanRingsInRange(world, playerChunkX, playerChunkZ, playerSectionY, 0,
                    closeRange);
            lastFullRescanNs = nowNs;
            r.scanFrameCounter = 0;
            r.scanFrontierRing = closeRange + 1;
            r.scanDirty = false;
        } else {
            boolean queuePressure = !r.pendingBuildSet.isEmpty() || r.chunkMesher.getPendingCount() > 0;
            boolean needScan = r.scanDirty || playerMovedChunk || queuePressure;
            boolean idleFrontierDue = !needScan && (r.scanFrameCounter % 8 == 0)
                    && r.scanFrontierRing <= renderDist;
            if (!needScan && !idleFrontierDue) {
                if (r.turnPriorityFrames > 0 && !scanPressured) {
                    scanForwardSector(world, playerChunkX, playerChunkZ, playerSectionY,
                            renderDist);
                }
                return;
            }
            int closeRangeRescanInterval = queuePressure
                    ? ACTIVE_CLOSE_RANGE_RESCAN_INTERVAL
                    : IDLE_CLOSE_RANGE_RESCAN_INTERVAL;
            if (needScan && !playerMovedChunk &&
                    r.scanFrameCounter % closeRangeRescanInterval == 0) {
                scanRingsInRange(world, playerChunkX, playerChunkZ, playerSectionY, 0,
                        closeRange);
            }
            int frontierStart = Math.max(closeRange + 1, r.scanFrontierRing);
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
                r.scanFrontierRing = frontierEnd + 1;
                if (r.scanFrontierRing > renderDist) {
                    r.scanFrontierRing = closeRange + 1;
                }
            }
            r.scanDirty = false;
        }
        if (r.turnPriorityFrames > 0 && !scanPressured) {
            scanForwardSector(world, playerChunkX, playerChunkZ, playerSectionY,
                    renderDist);
        }
    }

    void scanRingsInRange(ClientLevel world, int playerChunkX,
            int playerChunkZ, int playerSectionY,
            int startRing, int endRing) {
        for (int ring = startRing; ring <= endRing; ring++) {
            for (int dx = -ring; dx <= ring; dx++) {
                for (int dz = -ring; dz <= ring; dz++) {
                    if (ring > 0 && Math.abs(dx) < ring && Math.abs(dz) < ring)
                        continue;
                    int cx = playerChunkX + dx;
                    int cz = playerChunkZ + dz;
                    if (MetalWorldRenderer.CIRCULAR_DISTANCE
                            && !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                                    playerChunkX, playerChunkZ, Minecraft.getInstance().options.renderDistance().get(),
                                    cx, cz))
                        continue;
                    maybeQueueSecs(world, cx, cz, playerSectionY,
                            Math.max(Math.abs(dx), Math.abs(dz)));
                }
            }
        }
    }

    void scanForwardSector(ClientLevel world, int playerChunkX,
            int playerChunkZ, int playerSectionY,
            int renderDist) {
        int startRing = Math.min(MetalWorldRenderer.HOT_LOAD_REBUILD_RANGE, renderDist) + 1;
        scanForwardSector(world, playerChunkX, playerChunkZ, playerSectionY,
                startRing, renderDist);
    }

    void scanForwardSector(ClientLevel world, int playerChunkX,
            int playerChunkZ, int playerSectionY,
            int startRing, int endRing) {
        float minForwardDotSq = MetalWorldRenderer.TURN_PRIORITY_SCAN_COS_THRESHOLD
                * MetalWorldRenderer.TURN_PRIORITY_SCAN_COS_THRESHOLD;
        for (int ring = startRing; ring <= endRing; ring++) {
            for (int dx = -ring; dx <= ring; dx++) {
                for (int dz = -ring; dz <= ring; dz++) {
                    if (ring > 0 && Math.abs(dx) < ring && Math.abs(dz) < ring) {
                        continue;
                    }
                    if (dx == 0 && dz == 0) {
                        continue;
                    }
                    if (MetalWorldRenderer.CIRCULAR_DISTANCE
                            && !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                                    playerChunkX, playerChunkZ, Minecraft.getInstance().options.renderDistance().get(),
                                    playerChunkX + dx, playerChunkZ + dz))
                        continue;
                    float forwardDot = dx * r.cachedForwardX + dz * r.cachedForwardZ;
                    if (forwardDot <= 0.0f) {
                        continue;
                    }
                    float distSq = (dx * dx) + (dz * dz);
                    if (forwardDot * forwardDot < distSq * minForwardDotSq) {
                        continue;
                    }
                    maybeQueueSecs(world, playerChunkX + dx,
                            playerChunkZ + dz, playerSectionY, ring);
                }
            }
        }
    }

    void trimPendingBuildSet(int playerChunkX, int playerChunkZ,
            int keepRange) {
        if (r.pendingBuildSet.isEmpty()) {
            return;
        }
        boolean removed = false;
        it.unimi.dsi.fastutil.longs.LongIterator iterator = r.pendingBuildSet.iterator();
        while (iterator.hasNext()) {
            long key = iterator.nextLong();
            int chunkX = unpackChunkX(key);
            int chunkZ = unpackChunkZ(key);
            int dx = chunkX - playerChunkX;
            int dz = chunkZ - playerChunkZ;
            int chunkDistance = Math.max(Math.abs(dx), Math.abs(dz));
            if (chunkDistance <= keepRange || r.isInForwardPriorityCone(dx, dz)) {
                continue;
            }
            iterator.remove();
            removed = true;
        }
        if (removed) {
            r.sortedListDirty = true;
            long now = System.currentTimeMillis();
            if (now - lastTrimLogMs >= 2000) {
                lastTrimLogMs = now;
                MetalLogger.deepInfo(
                        "queue_trim: keep=%d player=[%d,%d] p=%d cp=%d m=%d",
                        keepRange, playerChunkX, playerChunkZ, r.pendingBuildSet.size(),
                        r.chunkMesher.getPendingCount(), r.chunkMesher.getMeshCount());
            }
        }
    }

    int getScanVerticalRange(int chunkDistance) {
        if (chunkDistance <= MetalWorldRenderer.HOT_LOAD_REBUILD_RANGE) {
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

    static int lowestSurfaceSectionAround(ClientLevel world, int chunkX, int chunkZ) {
        int lowest = Integer.MAX_VALUE;
        var source = world.getChunkSource();
        for (int dz = -1; dz <= 1; dz++) {
            for (int dx = -1; dx <= 1; dx++) {
                LevelChunk c = source.getChunkNow(chunkX + dx, chunkZ + dz);
                if (c == null)
                    continue;
                for (int z = 0; z < 16; z += 2) {
                    for (int x = 0; x < 16; x += 2) {
                        int h = c.getHeight(net.minecraft.world.level.levelgen.Heightmap.Types.WORLD_SURFACE, x, z);
                        int sy = Math.floorDiv(h, 16);
                        if (sy < lowest)
                            lowest = sy;
                    }
                }
            }
        }
        return lowest;
    }

    void maybeQueueSecs(ClientLevel world, int chunkX,
            int chunkZ, int playerSectionY,
            int chunkDistance) {
        var mc = Minecraft.getInstance();
        if (MetalWorldRenderer.CIRCULAR_DISTANCE && mc.player != null
                && !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                        mc.player.chunkPosition().x(), mc.player.chunkPosition().z(), mc.options.renderDistance().get(),
                        chunkX, chunkZ))
            return;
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
        long scanStamp = (scanEpoch + (r.chunkMesher.getConnectivityGeneration() & 0xFFFFFFFFL)) * 0x9E3779B97F4A7C15L
                + System.identityHashCode(chunk) * 31L + playerSectionY * 1000003L + maxVerticalRange;
        if (scanStamp != 0L && scannedChunkStamps.get(scanKey) == scanStamp)
            return;
        boolean allMeshed = true;
        int highestNonAirSection = Integer.MIN_VALUE;
        int lowestSurfaceSection = Integer.MAX_VALUE;
        if (maxVerticalRange != Integer.MAX_VALUE) {
            for (int sy = sections.length - 1; sy >= 0; sy--) {
                LevelChunkSection section = sections[sy];
                if (section != null && !section.hasOnlyAir()) {
                    highestNonAirSection = chunk.getSectionYFromSectionIndex(sy);
                    break;
                }
            }
            lowestSurfaceSection = lowestSurfaceSectionAround(world, chunkX, chunkZ);
        }
        for (int sy = 0; sy < sections.length; sy++) {
            LevelChunkSection section = sections[sy];
            if (section == null || section.hasOnlyAir())
                continue;
            int worldY = chunk.getSectionYFromSectionIndex(sy);
            if (maxVerticalRange != Integer.MAX_VALUE) {
                boolean withinVerticalWindow = Math.abs(worldY - playerSectionY) <= maxVerticalRange;
                boolean withinSurfaceBand = highestNonAirSection != Integer.MIN_VALUE &&
                        (worldY >= highestNonAirSection - SURFACE_SECTION_EXTRA_DEPTH
                                || worldY >= lowestSurfaceSection - 1);
                if (!withinVerticalWindow && !withinSurfaceBand) {
                    continue;
                }
            }
            long sectionKey = packChunkKey(chunkX, worldY, chunkZ);
            if (r.pendingBuildSet.contains(sectionKey)) {
                allMeshed = false;
                continue;
            }
            if (!r.chunkMesher.hasMesh(chunkX, worldY, chunkZ)) {
                allMeshed = false;
                r.chunkMesher.noteSectionAvailable(chunkX, worldY, chunkZ);
                if (r.pendingBuildSet.add(sectionKey)) {
                    r.sortedListDirty = true;
                    if (MetalRenderConfig.isDeepDebugActive()) {
                        MetalLogger.debug(
                                "queue_add: chunk=[%d,%d,%d] dist=%d p=%d",
                                chunkX, worldY, chunkZ, chunkDistance, r.pendingBuildSet.size());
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

    int buildFromPendingSet(int playerChunkX, int playerSectionY,
            int playerChunkZ, long budgetNanos,
            int minBuilds, int highPrioritySubmissions) {
        if (r.pendingBuildSet.isEmpty())
            return 0;
        r.readinessCache.clear();
        r.lightReadinessCache.clear();
        int lightSkipped = 0;
        if (r.sortedListDirty) {
            int currentSize = r.pendingBuildSet.size();
            int sortInterval = currentSize > 25000 ? 30
                    : (currentSize > 15000 ? 20
                            : (currentSize > 5000 ? 10
                                    : (currentSize > 1000 ? 5 : 3)));
            int playerMovedSinceSort = Math.max(
                    Math.abs(playerChunkX - lastSortedPlayerCX),
                    Math.abs(playerChunkZ - lastSortedPlayerCZ));
            boolean shouldSort = r.turnPriorityFrames == TURN_PRIORITY_SCAN_FRAMES
                    || currentSize > lastSortedSize + 256
                    || currentSize < lastSortedSize * 3 / 4
                    || framesSinceLastSort >= sortInterval
                    || playerMovedSinceSort > 4
                    || r.sortedBuildList.isEmpty();
            if (shouldSort) {
                r.sortedBuildList.clear();
                r.sortedBuildList.addAll(r.pendingBuildSet);
                final int pcx = playerChunkX;
                final int pcy = playerSectionY;
                final int pcz = playerChunkZ;
                final float fwdX = r.cachedForwardX;
                final float fwdZ = r.cachedForwardZ;
                int n = r.sortedBuildList.size();
                if (sortKeyScratch.length < n) {
                    sortKeyScratch = new long[Math.max(n * 2, 1024)];
                }
                for (int i = 0; i < n; i++) {
                    long key = r.sortedBuildList.getLong(i);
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
                    sortReorderScratch.add(r.sortedBuildList.getLong(
                            (int) (sortKeyScratch[i] & 0xFFFFFFFFL)));
                }
                r.sortedBuildList.clear();
                r.sortedBuildList.addAll(sortReorderScratch);
                lastSortedSize = r.sortedBuildList.size();
                lastSortedPlayerCX = playerChunkX;
                lastSortedPlayerCZ = playerChunkZ;
                framesSinceLastSort = 0;
            } else {
                framesSinceLastSort++;
            }
            r.sortedListDirty = false;
        }
        if (goneCount > 0) {
            r.sortedBuildList.removeIf((it.unimi.dsi.fastutil.longs.LongPredicate) k -> k == GONE);
            goneCount = 0;
        }
        Minecraft mc = Minecraft.getInstance();
        ClientLevel world = mc != null ? mc.level : null;
        if (world == null) {
            return 0;
        }
        long deadline = budgetNanos > 0 ? System.nanoTime() + budgetNanos : Long.MAX_VALUE;
        int maxSubmit = r.pendingBuildSet.size() > 20000 ? 200 : 500;
        int thermalState = 0;
        if ((r.frameCount & 31) == 0) {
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
        int maxInFlightBuildTasks = MetalWorldRenderer.currentInFlightBudget();
        int reserveSlots = fpsPriorityMode ? 0 : RESERVED_PRIORITY_IN_FLIGHT_SLOTS;
        int backgroundInFlightLimit = Math.max(1, maxInFlightBuildTasks - reserveSlots);
        int backgroundSubmissionBudget = r.turnPriorityFrames > 0
                ? TURN_PRIORITY_BACKGROUND_SUBMISSIONS_PER_PASS
                : NORMAL_BACKGROUND_SUBMISSIONS_PER_PASS;
        if (fpsPriorityMode) {
            backgroundInFlightLimit = maxInFlightBuildTasks;
            backgroundSubmissionBudget = Math.max(
                    backgroundSubmissionBudget,
                    FPS_PRIORITY_NORMAL_BACKGROUND_SUBMISSIONS_PER_PASS);
        }
        int currentMeshCount = r.chunkMesher.getMeshCount();
        while (!r.sortedBuildList.isEmpty() && built < maxSubmit) {
            if (budgetNanos > 0 && built >= minBuilds &&
                    System.nanoTime() >= deadline)
                break;
            int currentPending = r.chunkMesher.getPendingCount();
            if (currentPending >= maxInFlightBuildTasks) {
                break;
            }
            PendingBuildCandidate importantCandidate = null;
            PendingBuildCandidate normalCandidate = null;
            int index = 0;
            final int baseScanLimit = (r.pendingBuildSet.size() > 10000 && budgetNanos > 3_000_000L) ? 256 : 128;
            int scanLimit = Math.min(baseScanLimit, r.sortedBuildList.size());
            while (true) {
                while (index < scanLimit) {
                    long key = r.sortedBuildList.getLong(index);
                    if (key == GONE) {
                        index++;
                        continue;
                    }
                    int cx = unpackChunkX(key);
                    int cy = unpackChunkY(key);
                    int cz = unpackChunkZ(key);
                    if (MetalWorldRenderer.CIRCULAR_DISTANCE
                            && !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                                    playerChunkX, playerChunkZ, mc.options.renderDistance().get(), cx, cz)) {
                        r.pendingBuildSet.remove(key);
                        r.sortedBuildList.set(index++, GONE);
                        goneCount++;
                        continue;
                    }
                    if (r.chunkMesher.hasMesh(cx, cy, cz)) {
                        r.pendingBuildSet.remove(key);
                        r.sortedBuildList.set(index++, GONE);
                        goneCount++;
                        continue;
                    }
                    if (currentMeshCount >= r.maxMeshes && r.chunkMesher.getMesh(cx, cy, cz) == null) {
                        index++;
                        continue;
                    }
                    int dx = cx - playerChunkX;
                    int dz = cz - playerChunkZ;
                    int chunkDist = Math.max(Math.abs(dx), Math.abs(dz));
                    boolean bypassReadiness = chunkDist <= MetalWorldRenderer.IMPORTANT_REBUILD_CHUNK_RANGE;
                    if (!bypassReadiness && !r.isSectionBuildReady(world, cx, cy, cz)) {
                        if (MetalRenderConfig.isDeepDebugActive()) {
                            MetalLogger.debug(
                                    "build_defer: chunk=[%d,%d,%d] dist=%d",
                                    cx, cy, cz, chunkDist);
                        }
                        index++;
                        continue;
                    }
                    if (!r.isSectionLightReady(world, cx, cy, cz)) {
                        lightSkipped++;
                        index++;
                        continue;
                    }
                    PendingBuildCandidate candidate = new PendingBuildCandidate(
                            key, index, cx, cy, cz, chunkDist);
                    boolean ringBoost = r.lodRingBoostKeys.contains(key);
                    boolean importantBuild = (importantSubmitted < highPrioritySubmissions &&
                            r.isImportantPendingBuild(dx, dz, chunkDist)) || ringBoost;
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
                if (scanLimit >= r.sortedBuildList.size()) {
                    break;
                }
                scanLimit = Math.min(scanLimit + 128, r.sortedBuildList.size());
            }

            if (importantCandidate == null && normalCandidate == null) {
                break;
            }

            final PendingBuildCandidate candidate;
            final boolean highPriority;
            if (importantCandidate == null) {
                candidate = normalCandidate;
                highPriority = false;
                remainingPrioritizedBuilds = MetalWorldRenderer.PRIORITIZED_BUILD_STREAK_LIMIT;
            } else if (normalCandidate == null) {
                candidate = importantCandidate;
                highPriority = true;
                remainingPrioritizedBuilds = Math.max(0, remainingPrioritizedBuilds - 1);
            } else if (remainingPrioritizedBuilds <= 0) {
                candidate = normalCandidate;
                highPriority = false;
                remainingPrioritizedBuilds = MetalWorldRenderer.PRIORITIZED_BUILD_STREAK_LIMIT;
            } else if (importantCandidate.index <= normalCandidate.index) {
                candidate = importantCandidate;
                highPriority = true;
                remainingPrioritizedBuilds = Math.max(0, remainingPrioritizedBuilds - 1);
            } else {
                candidate = normalCandidate;
                highPriority = false;
                remainingPrioritizedBuilds = MetalWorldRenderer.PRIORITIZED_BUILD_STREAK_LIMIT;
            }

            r.pendingBuildSet.remove(candidate.key);
            r.sortedBuildList.set(candidate.index, GONE);
            goneCount++;
            r.lodRingBoostKeys.remove(candidate.key);

            boolean interactivePriority = highPriority &&
                    candidate.chunkDist <= INTERACTIVE_PRIORITY_CHUNK_RANGE &&
                    r.turnPriorityFrames > 0 &&
                    r.chunkMesher.getInteractiveQueueDepth() < MAX_INTERACTIVE_PRIORITY_QUEUE_DEPTH;
            if (!highPriority && !interactivePriority) {
                if (backgroundSubmissions >= backgroundSubmissionBudget) {
                    break;
                }
                if (r.chunkMesher.getPendingCount() >= backgroundInFlightLimit) {
                    break;
                }
            }
            boolean submitted;
            if (interactivePriority) {
                submitted = r.chunkMesher.buildMeshFromWorldInteractive(
                        candidate.chunkX, candidate.chunkY, candidate.chunkZ);
            } else {
                submitted = r.chunkMesher.buildMeshFromWorld(candidate.chunkX, candidate.chunkY,
                        candidate.chunkZ, highPriority);
            }
            if (!submitted) {
                r.pendingBuildSet.add(candidate.key);
                r.sortedListDirty = true;
                break;
            }
            if (built < 5 || MetalRenderConfig.isDeepDebugActive()) {
                MetalLogger.debug(
                        "build_queue: chunk=[%d,%d,%d] high=%s int=%s p=%d m=%d",
                        candidate.chunkX, candidate.chunkY, candidate.chunkZ,
                        highPriority, interactivePriority,
                        r.pendingBuildSet.size(), r.chunkMesher.getMeshCount());
            }
            if (highPriority) {
                importantSubmitted++;
            } else {
                backgroundSubmissions++;
            }
            built++;
        }
        if (built > 0 && System.currentTimeMillis() - lastQLogMs >= 5000) {
            lastQLogMs = System.currentTimeMillis();
            MetalLogger.deepInfo(
                    "build_pass: built=%d imp=%d bg=%d p=%d cp=%d m=%d bud=%d",
                    built, importantSubmitted, backgroundSubmissions,
                    r.pendingBuildSet.size(), r.chunkMesher.getPendingCount(),
                    r.chunkMesher.getMeshCount(), budgetNanos);
        }
        if (lightSkipped > 0 && System.currentTimeMillis() - lastLightWaitLogMs >= 5000) {
            lastLightWaitLogMs = System.currentTimeMillis();
            MetalLogger.deepInfo("light_wait: %d sections held for skylight data (p=%d)",
                    lightSkipped, r.pendingBuildSet.size());
        }
        return built;
    }

    static final long CHUNK_BUILD_BUDGET_NS = 2_500_000L;

    static final int MIN_CHUNK_BUILDS_PER_FRAME = 10;

    static final int CHUNK_BACKLOG_PRESSURE_THRESHOLD = 384;

    static final int CHUNK_BACKLOG_HEAVY_THRESHOLD = 1024;

    static final int CHUNK_SCAN_PRESSURE_THRESHOLD = 4096;

    static final int CHUNK_SCAN_SATURATED_THRESHOLD = 12288;

    static final long CHUNK_BACKLOG_BUILD_BURST_NS = 2_500_000L;

    static final int MIN_CHUNK_BACKLOG_BUILDS_PER_FRAME = 12;

    static final long CHUNK_HEAVY_BACKLOG_BUILD_BURST_NS = 3_000_000L;

    static final int MIN_CHUNK_HEAVY_BACKLOG_BUILDS_PER_FRAME = 12;

    static final long CHUNK_SATURATED_BUILD_BUDGET_NS = 1_500_000L;

    static final int MIN_CHUNK_SATURATED_BUILDS_PER_FRAME = 4;

    static final long CHUNK_TURN_BUILD_BURST_NS = 3_500_000L;

    static final int MIN_CHUNK_TURN_BUILDS_PER_FRAME = 12;

    static final int BASE_HIGH_PRIORITY_SUBMISSIONS_PER_PASS = 12;

    static final int BACKLOG_HIGH_PRIORITY_SUBMISSIONS_PER_PASS = 24;

    static final int HEAVY_BACKLOG_HIGH_PRIORITY_SUBMISSIONS_PER_PASS = 32;

    static final int TURN_HIGH_PRIORITY_SUBMISSIONS_PER_PASS = 24;

    static final int SATURATED_HIGH_PRIORITY_SUBMISSIONS_PER_PASS = 4;

    static final int RESERVED_PRIORITY_IN_FLIGHT_SLOTS = 32;

    static final int FPS_PRIORITY_NORMAL_BACKGROUND_SUBMISSIONS_PER_PASS = 192;

    static final int MID_DISTANCE_SCAN_VERTICAL_RANGE = 8;

    static final int FAR_DISTANCE_SCAN_VERTICAL_RANGE = 5;

    static final int EXTREME_DISTANCE_SCAN_VERTICAL_RANGE = 3;

    static final int SURFACE_SECTION_EXTRA_DEPTH = 2;

    static final float BUILD_SORT_REORDER_DOT_THRESHOLD = 0.9848f;

    static final int TURN_PRIORITY_SCAN_FRAMES = 6;

    static final int INTERACTIVE_PRIORITY_CHUNK_RANGE = 6;

    static final int MAX_INTERACTIVE_PRIORITY_QUEUE_DEPTH = 16;

    static final int TURN_PRIORITY_BACKGROUND_SUBMISSIONS_PER_PASS = 24;

    static final int NORMAL_BACKGROUND_SUBMISSIONS_PER_PASS = 128;

    static final int ACTIVE_CLOSE_RANGE_RESCAN_INTERVAL = 3;

    static final int IDLE_CLOSE_RANGE_RESCAN_INTERVAL = 8;

    static final int NORMAL_FRONTIER_RING_SCAN_SPAN = 6;

    static final int PRESSURED_CLOSE_SCAN_RANGE = 6;

    static final int SATURATED_CLOSE_SCAN_RANGE = 4;

    static final long FULL_RENDERDIST_RESCAN_INTERVAL_NS = 3_000_000_000L;

    long lastLightWaitLogMs;

    long lastQLogMs;

    long[] sortKeyScratch = new long[1024];

    private static final long GONE = Long.MIN_VALUE;

    private int goneCount;

    final it.unimi.dsi.fastutil.longs.LongArrayList sortReorderScratch = new it.unimi.dsi.fastutil.longs.LongArrayList();

    int lastSortedSize = 0;

    int framesSinceLastSort = 0;

    int lastSortedPlayerCX = Integer.MIN_VALUE, lastSortedPlayerCZ = Integer.MIN_VALUE;

    int remainingPrioritizedBuilds = MetalWorldRenderer.PRIORITIZED_BUILD_STREAK_LIMIT;

    int cachedThermalState = 0;

    long lastFullRescanNs = 0L;

    static final long SCAN_MIN_INTERVAL_NS = 16_000_000L;

    long lastScanCallNs;

    long scanNowNs;

    long lastTrimLogMs = 0;

    final it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap scannedChunkStamps = new it.unimi.dsi.fastutil.longs.Long2LongOpenHashMap();
}
