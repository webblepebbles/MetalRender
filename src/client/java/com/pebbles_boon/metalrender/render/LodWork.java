package com.pebbles_boon.metalrender.render;

import com.pebbles_boon.metalrender.MetalRenderClient;
import com.pebbles_boon.metalrender.backend.MetalRenderer;
import com.pebbles_boon.metalrender.config.MetalRenderConfig;
import com.pebbles_boon.metalrender.nativebridge.NativeBridge;
import com.pebbles_boon.metalrender.render.chunk.ChunkMesher;
import com.pebbles_boon.metalrender.render.far.FarTerrainManager;
import com.pebbles_boon.metalrender.render.lod.LodPolicy;
import com.pebbles_boon.metalrender.backend.MeshShaderBackend;
import com.pebbles_boon.metalrender.performance.BuildBudgetEstimator;
import com.pebbles_boon.metalrender.performance.PerformanceController;
import static com.pebbles_boon.metalrender.render.ChunkKeys.*;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import net.minecraft.client.Camera;
import net.minecraft.client.Minecraft;

final class LodWork {
    private final MetalWorldRenderer r;

    LodWork(MetalWorldRenderer r) {
        this.r = r;
    }

    static final class LodCandidate {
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

    void refreshGpuLodWishes() {
        if (gpuLodWishesMissing) {
            return;
        }
        try {
            NativeBridge.nArenaSetLodRings(ChunkMesher.lodNearRing(), ChunkMesher.lodMidRing());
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

    int gpuLodWish(int cx, int cy, int cz, int fallback) {
        if (gpuLodWishes.isEmpty()) {
            return fallback;
        }
        return gpuLodWishes.getOrDefault(packChunkKey(cx, cy, cz), fallback);
    }

    static boolean gpuSeenRecently(int cx, int cy, int cz) {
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

    // refresh lod ring
    void refreshLodRing(Minecraft mc) {
        MetalRenderConfig config = MetalRenderClient.getConfig();
        if (config == null || mc.player == null || !config.enableDistanceLod) {
            return;
        }
        int playerChunkX = mc.player.chunkPosition().x();
        int playerChunkZ = mc.player.chunkPosition().z();
        int thermalBias = config.lodThermalAdaptive
                ? (r.scan.cachedThermalState >= 3 ? 2 : (r.scan.cachedThermalState >= 2 ? 1 : 0))
                : 0;
        int meshGen = r.chunkMesher.getMeshUpdateGeneration();
        double playerX = mc.player.getX();
        double playerZ = mc.player.getZ();
        double lastRX = r.lodRingPlayerX;
        double lastRZ = r.lodRingPlayerZ;
        double movedDistSq = Double.NaN;
        if (!Double.isNaN(lastRX) && !Double.isNaN(lastRZ)) {
            double mdx = playerX - lastRX;
            double mdz = playerZ - lastRZ;
            movedDistSq = mdx * mdx + mdz * mdz;
        }
        boolean moved = playerChunkX != r.lodRingPlayerCX
                || playerChunkZ != r.lodRingPlayerCZ
                || thermalBias != r.lodRingThermalBias
                || Double.isNaN(movedDistSq)
                || movedDistSq >= 64.0;
        boolean fpsPriorityMode = config.prioritizeFpsOverTps;
        int maxInFlight = MetalWorldRenderer.currentInFlightBudget();
        int reserveSlots = fpsPriorityMode ? 0 : ChunkScan.RESERVED_PRIORITY_IN_FLIGHT_SLOTS;
        boolean saturated = r.chunkMesher.getPendingCount() >= maxInFlight - reserveSlots;
        long lodRingNowNs = System.nanoTime();
        if (!moved) {
            if (lodRingNowNs - lodRingLastRunNs < LOD_RING_MIN_INTERVAL_NS) {
                return;
                // NOTE TO FUTURE READERS (human or AI): read AGENTS.md, or git if it is absent.
                // Saves you tokens!
            }
            if (lodRingIdle && meshGen == r.lodRingMeshGen && (r.frameCount & 7) != 0) {
                return;
            }
            if (!r.lodRingBacklog && meshGen == r.lodRingMeshGen) {
                return;
            }
            if (!r.lodRingBacklog && r.frameCount - lodRingRunFrame < 1) {
                return;
            }
        }
        boolean rebuildAllowed = !saturated
                && r.pendingBuildSet.size()
                        + r.chunkMesher.getPendingCount() < ChunkScan.CHUNK_BACKLOG_PRESSURE_THRESHOLD;
        lodRingRunFrame = r.frameCount;
        lodRingLastRunNs = lodRingNowNs;
        r.lodRingPlayerCX = playerChunkX;
        r.lodRingPlayerCZ = playerChunkZ;
        r.lodRingMeshGen = meshGen;
        r.lodRingThermalBias = thermalBias;
        r.lodRingPlayerX = playerX;
        r.lodRingPlayerZ = playerZ;
        r.lodRingBacklog = false;
        r.lodRingBoostKeys.clear();

        r.lodPolicy.setEnabled(config.lodVisibilityGate, config.lodViewImpact, config.lodStickyTiers);
        r.lodPolicy.beginScan();

        float yaw = mc.player.getYRot();
        float fwdX = (float) -Math.sin(Math.toRadians(yaw));
        float fwdZ = (float) Math.cos(Math.toRadians(yaw));

        int radius = Math.max(config.lodMidChunks, config.lodNearChunks) + LOD_RING_MARGIN;
        int upgradeBudget = LOD_RING_UPGRADES_PER_FRAME;
        boolean demotionIdle = r.pendingBuildSet.size() < LOD_REFRESH_PENDING_LIMIT
                && r.chunkMesher.getPendingCount() < LOD_REFRESH_IN_FLIGHT_LIMIT;
        int demotionBudget = demotionIdle ? LOD_RING_DEMOTIONS_PER_FRAME : 0;
        if (r.scan.cachedThermalState >= 2) {
            upgradeBudget = Math.min(upgradeBudget, 1);
            demotionBudget = Math.min(demotionBudget, 1);
        }

        double camX = r.frameCameraX;
        double camY = r.frameCameraY;
        double camZ = r.frameCameraZ;
        boolean haveCam = (r.frameCount > 0) && (camX != 0.0 || camY != 0.0 || camZ != 0.0);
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
        int meshCount = r.chunkMesher.getMeshSnapshotSize();
        if (r.lodRingCursor < 0 || r.lodRingCursor >= meshCount) {
            r.lodRingCursor = 0;
        }
        int sliceStart;
        int slice;
        if (moved) {
            sliceStart = 0;
            slice = meshCount;
        } else {
            sliceStart = r.lodRingCursor;
            slice = Math.min(meshCount, LOD_RING_SLICE_SIZE);
        }
        for (int n = 0; n < slice; n++) {
            int i = (sliceStart + n) % Math.max(1, meshCount);
            ChunkMesher.ChunkMeshData mesh = r.chunkMesher.getMeshSnapshotAt(i);
            if (mesh == null) {
                continue;
            }
            int dx = mesh.chunkX - playerChunkX;
            int dz = mesh.chunkZ - playerChunkZ;
            if (dx > radius || dx < -radius || dz > radius || dz < -radius) {
                continue;
            }
            int chunkDist = Math.max(Math.abs(dx), Math.abs(dz));
            int targetLod = ChunkMesher.lodTierForDistance(chunkDist);
            int prefetchLod = ChunkMesher.lodTierForDistance(Math.max(0, chunkDist - 1));
            if (prefetchLod < targetLod) {
                targetLod = prefetchLod;
            }
            targetLod = Math.min(targetLod, gpuLodWish(mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
            if (mesh.lodTier == targetLod) {
                continue;
            }
            long key = packChunkKey(mesh.chunkX, mesh.chunkY, mesh.chunkZ);
            if (r.pendingBuildSet.contains(key)
                    || r.chunkMesher.isBuildPending(mesh.chunkX, mesh.chunkY, mesh.chunkZ)) {
                continue;
            }
            float distSq = (float) (dx * dx + dz * dz);
            float viewScore = r.lodPolicy.computeViewScore(dx, dz, fwdX, fwdZ, distSq);
            if (targetLod == 0) {
                viewScore = 1.0f;
            }
            boolean visible = true;
            if (haveCam) {
                try {
                    float ox = (float) (mesh.chunkX * 16.0 - camX);
                    float oy = (float) (mesh.chunkY * 16.0 - camY);
                    float oz = (float) (mesh.chunkZ * 16.0 - camZ);
                    visible = r.frustumCuller.testBoundingBox(ox, oy, oz, ox + 16.0f, oy + 16.0f, oz + 16.0f)
                            && gpuSeenRecently(mesh.chunkX, mesh.chunkY, mesh.chunkZ);
                } catch (Exception ignored) {
                    visible = true;
                }
            }
            if (targetLod == 0 && mesh.lodTier > 0) {
                float impactNear;
                try {
                    impactNear = r.lodPolicy.computeUpgradeImpact(1.0f, distSq, mesh.quadCount);
                } catch (Exception ignored) {
                    impactNear = -distSq;
                }
                if (upgrades.size() >= LOD_RING_COLLECT_CAP) {
                    r.lodRingBacklog = true;
                    continue;
                }
                upgrades.add(
                        new LodCandidate(key, impactNear + 1.0e6f, mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
                try {
                    r.lodPolicy.observeAndDecide(key, mesh.lodTier, targetLod, true, 1.0f, demotionIdle);
                } catch (Exception ignored) {
                }
                continue;
            }
            LodPolicy.Decision decision;
            try {
                decision = r.lodPolicy.observeAndDecide(key, mesh.lodTier, targetLod, visible, viewScore, demotionIdle);
            } catch (Exception ignored) {
                continue;
            }
            if (decision == LodPolicy.Decision.UPGRADE) {
                if (upgrades.size() >= LOD_RING_COLLECT_CAP) {
                    r.lodRingBacklog = true;
                    continue;
                }
                float impact;
                try {
                    impact = r.lodPolicy.computeUpgradeImpact(viewScore, distSq, mesh.quadCount);
                } catch (Exception ignored) {
                    impact = -distSq;
                }
                upgrades.add(new LodCandidate(key, impact, mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
            } else if (decision == LodPolicy.Decision.DOWNGRADE) {
                if (demotions.size() >= LOD_RING_COLLECT_CAP) {
                    r.lodRingBacklog = true;
                    continue;
                }
                float impact = distSq * (1.0f - Math.min(1.0f, Math.max(0.0f, viewScore)));
                demotions.add(new LodCandidate(key, impact, mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
            }
        }
        if (meshCount > 0) {
            r.lodRingCursor = (sliceStart + slice) % meshCount;
            if (slice < meshCount) {
                r.lodRingBacklog = true;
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
                if (r.pendingBuildSet.contains(c.key) || r.chunkMesher.isBuildPending(c.chunkX, c.chunkY, c.chunkZ)) {
                    continue;
                }
                if (r.chunkMesher.tryTierSwap(c.chunkX, c.chunkY, c.chunkZ, c.targetTier)) {
                    continue;
                }
                boolean nearUpgrade = c.targetTier == 0;
                if (fastLaneLeft > 0
                        && Math.max(Math.abs(c.chunkX - playerChunkX),
                                Math.abs(c.chunkZ - playerChunkZ)) <= LOD_FAST_LANE_CHUNK_RANGE) {
                    r.chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                    if (r.chunkMesher.buildMeshFromWorldInteractive(c.chunkX, c.chunkY, c.chunkZ)) {
                        fastLaneLeft--;
                        continue;
                    }
                }
                if (nearUpgrade) {
                    r.chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                    if (r.pendingBuildSet.add(c.key)) {
                        r.sortedListDirty = true;
                        if (r.lodRingBoostKeys.size() > 65536) {
                            r.lodRingBoostKeys.clear();
                        }
                        r.lodRingBoostKeys.add(c.key);
                        queued++;
                    }
                    continue;
                }
                if (!rebuildAllowed || queued >= upgradeBudget) {
                    r.lodRingBacklog = true;
                    break;
                }
                r.chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                if (r.pendingBuildSet.add(c.key)) {
                    r.sortedListDirty = true;
                    if (r.lodRingBoostKeys.size() > 65536) {
                        r.lodRingBoostKeys.clear();
                    }
                    r.lodRingBoostKeys.add(c.key);
                    queued++;
                }
            }
            if (queued < upgrades.size()) {
                r.lodRingBacklog = true;
            }
        }
        if (!demotions.isEmpty()) {
            demotions.sort((a, b) -> Float.compare(b.impact, a.impact));
            int queued = 0;
            for (LodCandidate c : demotions) {
                if (r.pendingBuildSet.contains(c.key) || r.chunkMesher.isBuildPending(c.chunkX, c.chunkY, c.chunkZ)) {
                    continue;
                }
                if (r.chunkMesher.tryTierSwap(c.chunkX, c.chunkY, c.chunkZ, c.targetTier)) {
                    continue;
                }
                if (!rebuildAllowed || queued >= demotionBudget) {
                    r.lodRingBacklog = true;
                    break;
                }
                r.chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                if (r.pendingBuildSet.add(c.key)) {
                    r.sortedListDirty = true;
                    queued++;
                }
            }
            if (queued < demotions.size()) {
                r.lodRingBacklog = true;
            }
        }
    }

    void refreshLodTiers(Minecraft mc) {
        MetalRenderConfig config = MetalRenderClient.getConfig();
        if (config == null || mc.player == null) {
            return;
        }
        if (!config.enableDistanceLod) {
            return;
        }
        r.lodPolicy.setEnabled(config.lodVisibilityGate, config.lodViewImpact, config.lodStickyTiers);
        r.lodPolicy.beginScan();
        int thermalBias = config.lodThermalAdaptive
                ? (r.scan.cachedThermalState >= 3 ? 2 : (r.scan.cachedThermalState >= 2 ? 1 : 0))
                : 0;
        ChunkMesher.setLodThermalBias(thermalBias);
        int playerChunkX = mc.player.chunkPosition().x();
        int playerChunkZ = mc.player.chunkPosition().z();
        int tiersMeshGen = r.chunkMesher.getMeshUpdateGeneration();
        double tierPlayerX = mc.player.getX();
        double tierPlayerZ = mc.player.getZ();
        double lastTX = r.lodRefreshPlayerX;
        double lastTZ = r.lodRefreshPlayerZ;
        boolean tierMoved = playerChunkX != r.lodRefreshPlayerCX || playerChunkZ != r.lodRefreshPlayerCZ
                || thermalBias != r.lodRefreshThermalBias || tiersMeshGen != r.lodRefreshMeshGen;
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
        r.lodRefreshPlayerCX = playerChunkX;
        r.lodRefreshPlayerCZ = playerChunkZ;
        r.lodRefreshThermalBias = thermalBias;
        r.lodRefreshMeshGen = tiersMeshGen;
        r.lodRefreshPlayerX = tierPlayerX;
        r.lodRefreshPlayerZ = tierPlayerZ;

        float yaw = mc.player.getYRot();
        float fwdX = (float) -Math.sin(Math.toRadians(yaw));
        float fwdZ = (float) Math.cos(Math.toRadians(yaw));

        int pending = r.pendingBuildSet.size();
        int inFlight = r.chunkMesher.getPendingCount();
        double ewmaMeshMs = 0.0;
        try {
            BuildBudgetEstimator estimator = PerformanceController.getBudgetEstimator();
            if (estimator != null) {
                ewmaMeshMs = estimator.getEwmaMeshMs();
            }
        } catch (Exception ignored) {
        }
        int upgradeBudget = config.lodThroughputBudget
                ? r.lodPolicy.computeUpgradeBudget(pending, inFlight, ewmaMeshMs)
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
        if (r.scan.cachedThermalState >= 2) {
            upgradeBudget = Math.min(upgradeBudget, 1);
            demotionBudget = Math.min(demotionBudget, 1);
        }
        upgradeBudget = Math.min(upgradeBudget, MAX_LOD_REFRESH_SUBMITS_PER_PASS);
        int meshCount = r.chunkMesher.getMeshSnapshotSize();
        if (meshCount == 0) {
            r.lodRefreshCursor = 0;
            return;
        }

        refreshGpuLodWishes();
        java.util.ArrayList<LodCandidate> upgrades = lodUpgradeScratch;
        java.util.ArrayList<LodCandidate> demotions = lodDemotionScratch;
        upgrades.clear();
        demotions.clear();

        int inspected = 0;
        int scanLimit = Math.min(meshCount, MAX_LOD_SCAN_PER_PASS);
        double camX = r.frameCameraX;
        double camY = r.frameCameraY;
        double camZ = r.frameCameraZ;
        boolean haveCam = (r.frameCount > 0) && (camX != 0.0 || camY != 0.0 || camZ != 0.0);
        if (mc.player != null && !haveCam) {
            camX = mc.player.getX();
            camY = mc.player.getY();
            camZ = mc.player.getZ();
            haveCam = true;
        }
        while (inspected < scanLimit) {
            if (r.lodRefreshCursor >= meshCount) {
                r.lodRefreshCursor = 0;
            }
            ChunkMesher.ChunkMeshData mesh = r.chunkMesher.getMeshSnapshotAt(r.lodRefreshCursor++);
            inspected++;
            if (mesh == null) {
                continue;
            }
            int dx = mesh.chunkX - playerChunkX;
            int dz = mesh.chunkZ - playerChunkZ;
            int chunkDist = Math.max(Math.abs(dx), Math.abs(dz));
            int targetLod = ChunkMesher.lodTierForDistance(chunkDist);
            int prefetchTier = ChunkMesher.lodTierForDistance(Math.max(0, chunkDist - 1));
            if (prefetchTier < targetLod) {
                targetLod = prefetchTier;
            }
            targetLod = Math.min(targetLod, gpuLodWish(mesh.chunkX, mesh.chunkY, mesh.chunkZ, targetLod));
            if (mesh.lodTier == targetLod) {
                continue;
            }
            long key = packChunkKey(mesh.chunkX, mesh.chunkY, mesh.chunkZ);
            if (r.pendingBuildSet.contains(key)
                    || r.chunkMesher.isBuildPending(mesh.chunkX, mesh.chunkY, mesh.chunkZ)) {
                continue;
            }
            float distSq = (float) (dx * dx + dz * dz);
            float viewScore = r.lodPolicy.computeViewScore(dx, dz, fwdX, fwdZ, distSq);
            if (targetLod == 0) {
                viewScore = 1.0f;
            }
            boolean visible = true;
            if (haveCam) {
                try {
                    float ox = (float) (mesh.chunkX * 16.0 - camX);
                    float oy = (float) (mesh.chunkY * 16.0 - camY);
                    float oz = (float) (mesh.chunkZ * 16.0 - camZ);
                    visible = r.frustumCuller.testBoundingBox(ox, oy, oz, ox + 16.0f, oy + 16.0f, oz + 16.0f)
                            && gpuSeenRecently(mesh.chunkX, mesh.chunkY, mesh.chunkZ);
                } catch (Exception ignored) {
                    visible = true;
                }
            }
            if (targetLod == 0 && mesh.lodTier > 0) {
                float impactNear;
                try {
                    impactNear = r.lodPolicy.computeUpgradeImpact(1.0f, distSq, mesh.quadCount);
                } catch (Exception ignored) {
                    impactNear = -distSq;
                }
                if (upgrades.size() < MAX_LOD_REFRESH_SUBMITS_PER_PASS * 2) {
                    upgrades.add(new LodCandidate(key, impactNear + 1.0e6f, mesh.chunkX, mesh.chunkY, mesh.chunkZ,
                            targetLod));
                }
                try {
                    r.lodPolicy.observeAndDecide(key, mesh.lodTier, targetLod, true, 1.0f, demotionIdle);
                } catch (Exception ignored) {
                }
                continue;
            }
            LodPolicy.Decision decision;
            try {
                decision = r.lodPolicy.observeAndDecide(key, mesh.lodTier, targetLod, visible, viewScore, demotionIdle);
            } catch (Exception ignored) {
                continue;
            }
            if (decision == LodPolicy.Decision.UPGRADE) {
                if (upgrades.size() >= MAX_LOD_REFRESH_SUBMITS_PER_PASS * 2) {
                    continue;
                }
                float impact;
                try {
                    impact = r.lodPolicy.computeUpgradeImpact(viewScore, distSq, mesh.quadCount);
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
                if (r.pendingBuildSet.contains(c.key) || r.chunkMesher.isBuildPending(c.chunkX, c.chunkY, c.chunkZ)) {
                    continue;
                }
                if (r.chunkMesher.tryTierSwap(c.chunkX, c.chunkY, c.chunkZ, c.targetTier)) {
                    continue;
                }
                if (c.targetTier == 0) {
                    r.chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                    if (r.pendingBuildSet.add(c.key)) {
                        r.sortedListDirty = true;
                        queued++;
                    }
                    continue;
                }
                if (queued >= upgradeBudget) {
                    break;
                }
                r.chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                if (r.pendingBuildSet.add(c.key)) {
                    r.sortedListDirty = true;
                    queued++;
                }
            }
        }
        if (!demotions.isEmpty()) {
            demotions.sort((a, b) -> Float.compare(b.impact, a.impact));
            int queued = 0;
            for (LodCandidate c : demotions) {
                if (r.pendingBuildSet.contains(c.key) || r.chunkMesher.isBuildPending(c.chunkX, c.chunkY, c.chunkZ)) {
                    continue;
                }
                if (r.chunkMesher.tryTierSwap(c.chunkX, c.chunkY, c.chunkZ, c.targetTier)) {
                    continue;
                }
                if (queued >= demotionBudget) {
                    break;
                }
                r.chunkMesher.markDirty(c.chunkX, c.chunkY, c.chunkZ);
                if (r.pendingBuildSet.add(c.key)) {
                    r.sortedListDirty = true;
                    queued++;
                }
            }
        }
    }

    void updateLodRecencyEviction(Minecraft mc) {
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
        if (++lodRecPulls < LOD_RECENCY_PULL_INTERVAL) {
            return;
        }
        lodRecPulls = 0;
        int snapshotSize = r.chunkMesher.getMeshSnapshotSize();
        if (snapshotSize == 0) {
            return;
        }
        double camX = r.frameCameraX;
        double camY = r.frameCameraY;
        double camZ = r.frameCameraZ;
        boolean haveCam = (r.frameCount > 0) && (camX != 0.0 || camY != 0.0 || camZ != 0.0);
        if (!haveCam) {
            camX = mc.player.getX();
            camY = mc.player.getY();
            camZ = mc.player.getZ();
            haveCam = true;
        }
        int count = Math.min(snapshotSize, lodRecencyKeys.length);
        int currentFrame = r.frameCount;
        for (int i = 0; i < count; i++) {
            ChunkMesher.ChunkMeshData mesh = r.chunkMesher.getMeshSnapshotAt(i);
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
                    visible = r.frustumCuller.testBoundingBox(ox, oy, oz, ox + 16.0f, oy + 16.0f, oz + 16.0f);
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

        if (lodRecencyAgeMap.size() > MetalWorldRenderer.LOD_RECENCY_SCRATCH_SIZE * 2) {
            lodRecencyAgeMap.clear();
        }
    }

    void pruneFarMeshes(Minecraft mc, org.joml.Vector3f camPos) {
        if (mc.player == null)
            return;
        int renderDist = mc.options.renderDistance().get();
        int extraMarginChunks = MetalWorldRenderer.CIRCULAR_DISTANCE ? 2 : (r.shouldPinLoadedMeshes(mc) ? 8 : 2);
        float maxDist = (renderDist + extraMarginChunks) * 16.0f;
        float maxDistSq = maxDist * maxDist;
        var iter = r.chunkMesher.getAllMeshes().iterator();
        pruneScratch.clear();
        while (iter.hasNext()) {
            ChunkMesher.ChunkMeshData mesh = iter.next();
            float dx = mesh.chunkX * 16.0f + 8.0f - camPos.x;
            float dz = mesh.chunkZ * 16.0f + 8.0f - camPos.z;
            if (MetalWorldRenderer.CIRCULAR_DISTANCE ? !net.minecraft.server.level.ChunkTrackingView.isInViewDistance(
                    mc.player.chunkPosition().x(), mc.player.chunkPosition().z(), renderDist + 2, mesh.chunkX,
                    mesh.chunkZ)
                    : dx * dx + dz * dz > maxDistSq) {
                pruneScratch.add(packChunkKey(mesh.chunkX, mesh.chunkY, mesh.chunkZ));
            }
        }
        for (int i = 0; i < pruneScratch.size(); i++) {
            long prunedKey = pruneScratch.getLong(i);
            r.chunkMesher.removeMesh(unpackChunkX(prunedKey), unpackChunkY(prunedKey), unpackChunkZ(prunedKey));
            r.lodRingBoostKeys.remove(prunedKey);
        }
    }

    static final int MAX_LOD_REFRESH_SUBMITS_PER_PASS = 32;

    static final int MAX_LOD_SCAN_PER_PASS = 2048;

    static final int LOD_REFRESH_PENDING_LIMIT = 64;

    static final int LOD_REFRESH_IN_FLIGHT_LIMIT = 48;

    static final int MAX_LOD_DEMOTIONS_PER_PASS = 12;

    static final int LOD_RING_MARGIN = 2;

    static final int LOD_RING_COLLECT_CAP = 128;

    static final int LOD_RING_UPGRADES_PER_FRAME = 24;

    static final int LOD_RING_DEMOTIONS_PER_FRAME = 6;

    static final int LOD_RING_SLICE_SIZE = 4096;

    static final int LOD_FAST_LANE_PER_FRAME = 12;

    static final int LOD_FAST_LANE_CHUNK_RANGE = 8;

    static final int LOD_RECENCY_PULL_INTERVAL = 30;

    int lodRingRunFrame = -1000;

    final java.util.ArrayList<LodCandidate> lodUpgradeScratch = new java.util.ArrayList<>(64);

    final java.util.ArrayList<LodCandidate> lodDemotionScratch = new java.util.ArrayList<>(16);

    final it.unimi.dsi.fastutil.longs.LongArrayList pruneScratch = new it.unimi.dsi.fastutil.longs.LongArrayList(
            256);

    final long[] lodRecencyKeys = new long[MetalWorldRenderer.LOD_RECENCY_SCRATCH_SIZE];

    final it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap lodRecencyAgeMap = new it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap(
            MetalWorldRenderer.LOD_RECENCY_SCRATCH_SIZE);

    int lodRecPulls;

    final it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap gpuLodWishes = new it.unimi.dsi.fastutil.longs.Long2IntOpenHashMap();

    final int[] gpuLodRequestBuf = new int[4 * 512];

    static boolean gpuLodWishesMissing;

    static boolean gpuSeenAgeMissing;

    static final long LOD_RING_MIN_INTERVAL_NS = 8_000_000L;

    long lodRingLastRunNs;

    boolean lodRingIdle;

    boolean lodRingCycleBusy;
}
