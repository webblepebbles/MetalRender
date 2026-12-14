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
import static com.pebbles_boon.metalrender.render.chunk.ChunkMesher.*;

final class MeshBuilder {
    final GrowableStagingBuffer solidBuffer;
    final GrowableStagingBuffer waterBuffer;
    final BlockStateModelSet blockModels;
    final SectionSnapshot snapshot;
    final MeshBuildContext context;
    final int chunkX, chunkY, chunkZ;
    final int lodTier;
    boolean detailOverride;
    final boolean smoothLightingEnabled;
    final boolean smoothGlassEnabled;
    final boolean fastLeaves;

    int opaqueQuadCount = 0;
    int waterQuadCount = 0;
    boolean arenaWater;
    final boolean hostStream = hostStreamWanted();
    long curMeta;
    long[] opaqueMeta = hostStream ? new long[256] : null;
    long[] waterMeta = hostStream ? new long[64] : null;

    void noteQuad(boolean water) {
        if (!hostStream) {
            return;
        }
        if (water) {
            int n = waterQuadCount - 1;
            if (n >= waterMeta.length) {
                waterMeta = Arrays.copyOf(waterMeta, Math.max(n + 1, waterMeta.length * 2));
            }
            waterMeta[n] = curMeta;
        } else {
            int n = opaqueQuadCount - 1;
            if (n >= opaqueMeta.length) {
                opaqueMeta = Arrays.copyOf(opaqueMeta, Math.max(n + 1, opaqueMeta.length * 2));
            }
            opaqueMeta[n] = curMeta;
        }
    }

    long[] fluidTops;
    int fluidTopCount;
    final float[] cornerHeights = new float[4];
    boolean[] greedyCovered = null;
    int greedyMergedQuads = 0;
    int greedyCoveredFaces = 0;
    final byte missingNeighbors;

    MeshBuilder(GrowableStagingBuffer solidBuffer, GrowableStagingBuffer waterBuffer,
            BlockStateModelSet blockModels,
            SectionSnapshot snapshot, MeshBuildContext context, int chunkX, int chunkY, int chunkZ,
            int lodTier) {
        this.solidBuffer = solidBuffer;
        this.waterBuffer = waterBuffer;
        this.blockModels = blockModels;
        this.snapshot = snapshot;
        this.context = context;
        this.chunkX = chunkX;
        this.chunkY = chunkY;
        this.chunkZ = chunkZ;
        this.lodTier = lodTier;
        this.missingNeighbors = computeMissingNeighborMask(context.world, chunkX, chunkZ);
        MetalRenderConfig cfg = MetalRenderClient.getConfig();
        this.fastLeaves = cfg != null && cfg.leafCullingMode == 0;
        this.smoothGlassEnabled = cfg == null || cfg.smoothGlass;
        this.smoothLightingEnabled = (cfg == null || cfg.smoothLighting)
                && vanillaSmoothLightingEnabled();
    }

    static boolean vanillaSmoothLightingEnabled() {
        try {
            Minecraft mc = Minecraft.getInstance();
            if (mc != null && mc.options != null && mc.options.ambientOcclusion() != null) {
                Object v = mc.options.ambientOcclusion().get();
                if (v instanceof Boolean b) {
                    return b;
                }
            }
        } catch (Exception ignored) {
        }
        return true;
    }

    // build
    void build() {
        if (snapshot == null || snapshot.paddedBlockStates == null)
            return;
        if (lodTier >= 1 && blockModels != null) {
            try {
                MetalRenderConfig cfg = MetalRenderClient.getConfig();
                boolean wantGreedy = (lodTier == 1 && (cfg == null || cfg.enableGreedyMid))
                        || (lodTier >= 2 && (cfg == null || cfg.enableGreedyFar));
                if (wantGreedy) {
                    buildGreedyPass();
                }
            } catch (Exception ignored) {
            }
        }
        RandomSource random = REUSABLE_RANDOM.get();
        BlockPos.MutableBlockPos pos = new BlockPos.MutableBlockPos();
        for (int y = 0; y < SECTION_SIZE; y++) {
            for (int z = 0; z < SECTION_SIZE; z++) {
                for (int x = 0; x < SECTION_SIZE; x++) {
                    int stateId = getPaddedBlockStateId(x, y, z);
                    if (stateId == 0)
                        continue;
                    BlockState state = getStateById(stateId);
                    if (state.isAir())
                        continue;

                    pos.set(chunkX * 16 + x, chunkY * 16 + y, chunkZ * 16 + z);
                    curMeta = (stateId & 0xFFFFFFFFL) | ((long) (x | (y << 4) | (z << 8)) << 32);

                    if (!isEnclosedCube(stateId, x, y, z)
                            && state.getRenderShape() == net.minecraft.world.level.block.RenderShape.MODEL) {
                        if (blockModels != null) {
                            BlockStateModel model = getCachedModel(state);
                            if (model != null) {
                                renderBlockModel(model, state, pos, x, y, z, random);
                            }
                        }
                    }

                    FluidState fluid = state.getFluidState();
                    if (!fluid.isEmpty()) {
                        renderFluid(fluid, pos, x, y, z);
                    }
                }
            }
        }
        if (fluidTopCount > 0) {
            emitMergedFluidTops();
        }
        if (greedyMergedQuads > 0 && MetalRenderConfig.isDeepDebugActive()) {
            MetalLogger.info("greedy lod%d: merged=%d faces=%d",
                    lodTier, greedyMergedQuads, greedyCoveredFaces);
        }
    }

    boolean isEnclosedCube(int stateId, int x, int y, int z) {
        int sf = StateTable.flags(stateId);
        if ((sf & StateTable.FULL_FACES) != StateTable.FULL_FACES || (sf & StateTable.LEAVES) != 0)
            return false;
        return facesUs(getPaddedBlockStateId(x, y - 1, z), 1 << 1)
                && facesUs(getPaddedBlockStateId(x, y + 1, z), 1 << 0)
                && facesUs(getPaddedBlockStateId(x, y, z - 1), 1 << 3)
                && facesUs(getPaddedBlockStateId(x, y, z + 1), 1 << 2)
                && facesUs(getPaddedBlockStateId(x - 1, y, z), 1 << 5)
                && facesUs(getPaddedBlockStateId(x + 1, y, z), 1 << 4);
    }

    static boolean facesUs(int nid, int faceBit) {
        if (nid == 0)
            return false;
        int nf = StateTable.flags(nid);
        return (nf & faceBit) != 0 && (nf & StateTable.LEAVES) == 0;
    }

    boolean isGreedyCovered(int x, int y, int z, Direction dir) {
        if (greedyCovered == null)
            return false;
        int cell = (y * SECTION_SIZE + z) * SECTION_SIZE + x;
        return greedyCovered[cell * 6 + dir.get3DDataValue()];
    }

    void setGreedyCovered(int x, int y, int z, Direction dir) {
        if (greedyCovered == null)
            return;
        int cell = (y * SECTION_SIZE + z) * SECTION_SIZE + x;
        int idx = cell * 6 + dir.get3DDataValue();
        if (!greedyCovered[idx]) {
            greedyCovered[idx] = true;
            greedyCoveredFaces++;
        }
    }

    static final class GreedyTemplate {
        final float[] px = new float[4];
        final float[] py = new float[4];
        final float[] pz = new float[4];
        final float[] u = new float[4];
        final float[] v = new float[4];
        final int tintIndex;
        final boolean tinted;
        final int spriteHash;
        final int uvHash;
        final int posHash;

        GreedyTemplate(float[] px, float[] py, float[] pz, float[] u, float[] v,
                int tintIndex, boolean tinted, int spriteHash, int uvHash, int posHash) {
            System.arraycopy(px, 0, this.px, 0, 4);
            System.arraycopy(py, 0, this.py, 0, 4);
            System.arraycopy(pz, 0, this.pz, 0, 4);
            System.arraycopy(u, 0, this.u, 0, 4);
            System.arraycopy(v, 0, this.v, 0, 4);
            this.tintIndex = tintIndex;
            this.tinted = tinted;
            this.spriteHash = spriteHash;
            this.uvHash = uvHash;
            this.posHash = posHash;
        }
    }

    static final class GreedyStateInfo {
        final GreedyTemplate[] byDir = new GreedyTemplate[6];
    }

    void buildGreedyPass() {
        greedyCovered = new boolean[SECTION_SIZE * SECTION_SIZE * SECTION_SIZE * 6];
        greedyMergedQuads = 0;
        greedyCoveredFaces = 0;
        it.unimi.dsi.fastutil.ints.Int2ObjectOpenHashMap<GreedyStateInfo> stateCache = new it.unimi.dsi.fastutil.ints.Int2ObjectOpenHashMap<>(
                128);
        for (Direction dir : ALL_DIRECTIONS) {
            try {
                greedyForDirection(dir, stateCache);
            } catch (Exception ignored) {
            }
        }
    }

    static final boolean GREEDY_IGNORE_ROTATION = MetalRenderConfig.getBool("metalrender.greedyIgnoreRotation", true);
    static final int GREEDY_TINT_STEP_MID = Integer.getInteger("metalrender.greedyTintStepMid", 8);
    static final int GREEDY_TINT_STEP_FAR = Integer.getInteger("metalrender.greedyTintStepFar", 16);

    static int snapTint(int rgb, int step) {
        int r = Math.min(255, ((rgb >> 16 & 0xFF) + step / 2) / step * step);
        int g = Math.min(255, ((rgb >> 8 & 0xFF) + step / 2) / step * step);
        int b = Math.min(255, ((rgb & 0xFF) + step / 2) / step * step);
        return (r << 16) | (g << 8) | b;
    }

    GreedyStateInfo getGreedyStateInfo(int stateId,
            it.unimi.dsi.fastutil.ints.Int2ObjectOpenHashMap<GreedyStateInfo> cache) {
        GreedyStateInfo cached = cache.get(stateId);
        if (cached != null)
            return cached;
        GreedyStateInfo info = new GreedyStateInfo();
        cache.put(stateId, info);
        BlockState state;
        try {
            state = getStateById(stateId);
        } catch (Exception ignored) {
            return info;
        }
        try {
            if (state.isAir() || (!state.isSolidRender() && !(fastLeaves && state.getBlock() instanceof LeavesBlock)))
                return info;
            if (state.getRenderShape() != net.minecraft.world.level.block.RenderShape.MODEL)
                return info;
            BlockStateModel model = getCachedModel(state);
            if (model == null)
                return info;
            BlockPos dummyA = new BlockPos(0, 0, 0);
            BlockPos dummyB = new BlockPos(7, 3, 11);
            for (Direction dir : ALL_DIRECTIONS) {
                GreedyTemplate tA = extractGreedyTemplate(state, model, dir, dummyA);
                if (tA == null)
                    continue;
                GreedyTemplate tB = extractGreedyTemplate(state, model, dir, dummyB);
                if (tB == null)
                    continue;
                boolean sameRotation = tA.uvHash == tB.uvHash && tA.posHash == tB.posHash;
                if ((!sameRotation && !GREEDY_IGNORE_ROTATION)
                        || tA.spriteHash != tB.spriteHash || tA.tintIndex != tB.tintIndex
                        || tA.tinted != tB.tinted) {
                    continue;
                }
                info.byDir[dir.get3DDataValue()] = tA;
            }
        } catch (Exception ignored) {
        }
        return info;
    }

    GreedyTemplate extractGreedyTemplate(BlockState state, BlockStateModel model,
            Direction dir, BlockPos pos) {
        try {
            RandomSource random = REUSABLE_RANDOM.get();
            try {
                random.setSeed(state.getSeed(pos));
            } catch (Exception ignored) {
                random.setSeed(0);
            }
            java.util.ArrayList<BlockStateModelPart> parts = PARTS_POOL.get();
            int saved = parts.size();
            try {
                model.collectParts(random, parts);
                int quadCount = 0;
                BakedQuad found = null;
                for (int i = saved; i < parts.size(); i++) {
                    BlockStateModelPart part = parts.get(i);
                    if (part == null)
                        continue;
                    List<BakedQuad> quads;
                    try {
                        quads = part.getQuads(dir);
                    } catch (Exception ignored) {
                        continue;
                    }
                    if (quads == null || quads.isEmpty())
                        continue;
                    for (BakedQuad q : quads) {
                        if (q == null)
                            continue;
                        quadCount++;
                        if (found == null)
                            found = q;
                        if (quadCount > 1)
                            return null;
                    }
                }
                if (quadCount != 1 || found == null)
                    return null;
                float[] qpx = new float[4];
                float[] qpy = new float[4];
                float[] qpz = new float[4];
                float[] qu = new float[4];
                float[] qv = new float[4];
                for (int i = 0; i < 4; i++) {
                    org.joml.Vector3fc p = found.position(i);
                    qpx[i] = p.x();
                    qpy[i] = p.y();
                    qpz[i] = p.z();
                    long packedUV = found.packedUV(i);
                    qu[i] = Float.intBitsToFloat((int) packedUV);
                    qv[i] = Float.intBitsToFloat((int) (packedUV >> 32));
                }
                float plane;
                switch (dir) {
                    case UP -> plane = 1.0f;
                    case DOWN -> plane = 0.0f;
                    case EAST -> plane = 1.0f;
                    case WEST -> plane = 0.0f;
                    case SOUTH -> plane = 1.0f;
                    default -> plane = 0.0f;
                }
                final float eps = 1.5e-3f;
                for (int i = 0; i < 4; i++) {
                    float n = switch (dir.getAxis()) {
                        case X -> qpx[i];
                        case Y -> qpy[i];
                        default -> qpz[i];
                    };
                    if (Math.abs(n - plane) > eps)
                        return null;
                }
                float minX = 32, maxX = -32, minY = 32, maxY = -32, minZ = 32, maxZ = -32;
                for (int i = 0; i < 4; i++) {
                    minX = Math.min(minX, qpx[i]);
                    maxX = Math.max(maxX, qpx[i]);
                    minY = Math.min(minY, qpy[i]);
                    maxY = Math.max(maxY, qpy[i]);
                    minZ = Math.min(minZ, qpz[i]);
                    maxZ = Math.max(maxZ, qpz[i]);
                }
                boolean full;
                switch (dir.getAxis()) {
                    case X -> full = minY <= eps && maxY >= 1.0f - eps && minZ <= eps && maxZ >= 1.0f - eps;
                    case Y -> full = minX <= eps && maxX >= 1.0f - eps && minZ <= eps && maxZ >= 1.0f - eps;
                    default -> full = minX <= eps && maxX >= 1.0f - eps && minY <= eps && maxY >= 1.0f - eps;
                }
                if (!full)
                    return null;
                TextureAtlasSprite sprite;
                int tintIndex;
                boolean tinted;
                try {
                    sprite = found.materialInfo().sprite();
                    tintIndex = found.materialInfo().tintIndex();
                    tinted = found.materialInfo().isTinted() || tintIndex >= 0;
                    if (state.getBlock() == Blocks.GRASS_BLOCK && dir.getAxis() != Direction.Axis.Y) {
                        if (tinted || isGrassSideOverlay(sprite))
                            return null;
                        if (lodTier == 1)
                            return null;
                    }
                } catch (Exception ignored) {
                    return null;
                }
                int spriteHash = System.identityHashCode(sprite);
                int uvHash = 1;
                for (int i = 0; i < 4; i++) {
                    uvHash = 31 * uvHash + Float.floatToIntBits(qu[i]);
                    uvHash = 31 * uvHash + Float.floatToIntBits(qv[i]);
                }
                int posHash = 1;
                for (int i = 0; i < 4; i++) {
                    posHash = 31 * posHash + Float.floatToIntBits(qpx[i]);
                    posHash = 31 * posHash + Float.floatToIntBits(qpy[i]);
                    posHash = 31 * posHash + Float.floatToIntBits(qpz[i]);
                }
                return new GreedyTemplate(qpx, qpy, qpz, qu, qv, tintIndex, tinted, spriteHash, uvHash, posHash);
            } finally {
                while (parts.size() > saved)
                    parts.remove(parts.size() - 1);
            }
        } catch (Exception ignored) {
            return null;
        }
    }

    static final class GreedyMaterial {
        final int spriteHash;
        final int uvHash;
        final int posHash;
        final int tintIndex;
        final int tintColor;
        final int light;
        final int alpha;
        final GreedyTemplate template;
        final float shade;

        GreedyMaterial(int spriteHash, int uvHash, int posHash, int tintIndex, int tintColor,
                int light, int alpha, GreedyTemplate template, float shade) {
            this.spriteHash = spriteHash;
            this.uvHash = uvHash;
            this.posHash = posHash;
            this.tintIndex = tintIndex;
            this.tintColor = tintColor;
            this.light = light;
            this.alpha = alpha;
            this.template = template;
            this.shade = shade;
        }

        @Override
        public boolean equals(Object o) {
            if (!(o instanceof GreedyMaterial m))
                return false;
            return spriteHash == m.spriteHash && uvHash == m.uvHash && posHash == m.posHash
                    && tintIndex == m.tintIndex && tintColor == m.tintColor && light == m.light
                    && alpha == m.alpha;
        }

        boolean matches(GreedyTemplate t, int tint, int lt, int a) {
            return spriteHash == t.spriteHash && uvHash == t.uvHash && posHash == t.posHash
                    && tintIndex == t.tintIndex && tintColor == tint && light == lt && alpha == a;
        }

        static int hash(int spriteHash, int uvHash, int posHash, int tintIndex, int tintColor, int light,
                int alpha) {
            int h = spriteHash;
            h = 31 * h + uvHash;
            h = 31 * h + posHash;
            h = 31 * h + tintIndex;
            h = 31 * h + tintColor;
            h = 31 * h + light;
            h = 31 * h + alpha;
            return h;
        }

        @Override
        public int hashCode() {
            int h = spriteHash;
            h = 31 * h + uvHash;
            h = 31 * h + posHash;
            h = 31 * h + tintIndex;
            h = 31 * h + tintColor;
            h = 31 * h + light;
            h = 31 * h + alpha;
            return h; // i felt like adding a comment here
        }
    }

    void greedyForDirection(Direction dir,
            it.unimi.dsi.fastutil.ints.Int2ObjectOpenHashMap<GreedyStateInfo> stateCache) {
        int lastStateId = -1;
        GreedyStateInfo lastStateInfo = null;
        int dirIdx = dir.get3DDataValue();
        int sx = dir.getStepX();
        int sy = dir.getStepY();
        int sz = dir.getStepZ();
        int towardUs = 1 << dir.getOpposite().get3DDataValue();
        float shade = 1.0f;
        try {
            if (context != null && context.faceShade != null && dirIdx < context.faceShade.length)
                shade = context.faceShade[dirIdx];
        } catch (Exception ignored) {
        }
        int[] mask = new int[256];
        GreedyMaterial[] matByIdx = new GreedyMaterial[256];
        int[] matSlots = new int[512];
        int nextMatIdx = 1;
        boolean[] consumed = new boolean[256];

        for (int slice = 0; slice < SECTION_SIZE; slice++) {
            java.util.Arrays.fill(mask, 0);
            java.util.Arrays.fill(matByIdx, null);
            java.util.Arrays.fill(consumed, false);
            if (nextMatIdx > 1)
                java.util.Arrays.fill(matSlots, 0);
            nextMatIdx = 1;
            int lastIdx = 0;

            for (int v = 0; v < SECTION_SIZE; v++) {
                for (int u = 0; u < SECTION_SIZE; u++) {
                    int x, y, z;
                    switch (dir.getAxis()) {
                        case Y -> {
                            x = u;
                            y = slice;
                            z = v;
                        }
                        case Z -> {
                            x = u;
                            y = v;
                            z = slice;
                        }
                        default -> {
                            x = slice;
                            y = v;
                            z = u;
                        }
                    }
                    int stateId = getPaddedBlockStateId(x, y, z);
                    if (stateId == 0)
                        continue;
                    int nid = getPaddedBlockStateId(x + sx, y + sy, z + sz);
                    if (nid != 0) {
                        int nf = StateTable.flags(nid);
                        if ((nf & towardUs) != 0 && ((nf | StateTable.flags(stateId)) & StateTable.LEAVES) == 0)
                            continue;
                    }
                    BlockState state;
                    try {
                        state = getStateById(stateId);
                    } catch (Exception ignored) {
                        continue;
                    }
                    try {
                        if (state.isAir())
                            continue;
                    } catch (Exception ignored) {
                        continue;
                    }
                    GreedyStateInfo sinfo;
                    if (stateId == lastStateId) {
                        sinfo = lastStateInfo;
                    } else {
                        sinfo = getGreedyStateInfo(stateId, stateCache);
                        lastStateId = stateId;
                        lastStateInfo = sinfo;
                    }
                    GreedyTemplate template = sinfo.byDir[dirIdx];
                    if (template == null)
                        continue;
                    boolean culled;
                    try {
                        culled = shouldCullFace(x, y, z, dir, state);
                    } catch (Exception ignored) {
                        continue;
                    }
                    if (culled)
                        continue;
                    int emission = 0;
                    try {
                        emission = state.getLightEmission();
                    } catch (Exception ignored) {
                    }
                    byte lightByte = computeFaceLightFast(x, y, z, dir, emission);
                    int light = lightByte & 0xFF;
                    if (lodTier >= 2) {
                        int bl = (((light & 0xF) + 1) / 3) * 3;
                        int sl = ((((light >> 4) & 0xF) + 1) / 3) * 3;
                        light = bl | (sl << 4);
                    }
                    int tintColor = 0xFFFFFF;
                    if (template.tinted) {
                        try {
                            tintColor = getBiomeTint(x, y, z, template.tintIndex);
                        } catch (Exception ignored) {
                            tintColor = 0xFFFFFF;
                        }
                        int step = lodTier >= 2 ? GREEDY_TINT_STEP_FAR : GREEDY_TINT_STEP_MID;
                        if (step > 1)
                            tintColor = snapTint(tintColor, step);
                    } else if (state.getBlock() == Blocks.GRASS_BLOCK && dir.getAxis() != Direction.Axis.Y) {
                        continue;
                    }
                    int alpha = fastLeaves && state.getBlock() instanceof LeavesBlock ? 0xFE : 0xFF;
                    int idx = 0;
                    if (lastIdx != 0 && matByIdx[lastIdx].matches(template, tintColor, light, alpha)) {
                        idx = lastIdx;
                    } else {
                        int h = GreedyMaterial.hash(template.spriteHash, template.uvHash, template.posHash,
                                template.tintIndex, tintColor, light, alpha);
                        int slot = (h ^ (h >>> 16)) & 511;
                        while (true) {
                            int cand = matSlots[slot];
                            if (cand == 0)
                                break;
                            if (matByIdx[cand].matches(template, tintColor, light, alpha)) {
                                idx = cand;
                                break;
                            }
                            slot = (slot + 1) & 511;
                        }
                        if (idx == 0) {
                            if (nextMatIdx >= matByIdx.length)
                                continue;
                            idx = nextMatIdx++;
                            matSlots[slot] = idx;
                            matByIdx[idx] = new GreedyMaterial(template.spriteHash, template.uvHash,
                                    template.posHash, template.tintIndex, tintColor, light, alpha, template,
                                    shade);
                        }
                        lastIdx = idx;
                    }
                    mask[v * SECTION_SIZE + u] = idx;
                }
            }

            for (int v = 0; v < SECTION_SIZE; v++) {
                for (int u = 0; u < SECTION_SIZE; u++) {
                    int mi = mask[v * SECTION_SIZE + u];
                    if (mi == 0 || consumed[v * SECTION_SIZE + u])
                        continue;
                    int w = 1;
                    while (u + w < SECTION_SIZE && !consumed[v * SECTION_SIZE + u + w]
                            && mask[v * SECTION_SIZE + u + w] == mi)
                        w++;
                    int h = 1;
                    outer: while (v + h < SECTION_SIZE) {
                        for (int k = 0; k < w; k++) {
                            if (consumed[(v + h) * SECTION_SIZE + u + k]
                                    || mask[(v + h) * SECTION_SIZE + u + k] != mi)
                                break outer;
                        }
                        h++;
                    }
                    for (int dv = 0; dv < h; dv++)
                        for (int du = 0; du < w; du++)
                            consumed[(v + dv) * SECTION_SIZE + u + du] = true;
                    GreedyMaterial mat = matByIdx[mi];
                    if (mat != null) {
                        emitGreedyRect(dir, slice, u, v, w, h, mat);
                        for (int dv = 0; dv < h; dv++) {
                            for (int du = 0; du < w; du++) {
                                int cu = u + du;
                                int cv = v + dv;
                                int cx, cy, cz;
                                switch (dir.getAxis()) {
                                    case Y -> {
                                        cx = cu;
                                        cy = slice;
                                        cz = cv;
                                    }
                                    case Z -> {
                                        cx = cu;
                                        cy = cv;
                                        cz = slice;
                                    }
                                    default -> {
                                        cx = slice;
                                        cy = cv;
                                        cz = cu;
                                    }
                                }
                                setGreedyCovered(cx, cy, cz, dir);
                            }
                        }
                    }
                }
            }
        }
    }

    // emit greedy rect
    void emitGreedyRect(Direction dir, int slice, int u0, int v0, int w, int h,
            GreedyMaterial mat) {
        try {
            int u1 = u0 + w;
            int v1 = v0 + h;
            GreedyTemplate t = mat.template;
            byte normalIndex = (byte) dir.get3DDataValue();
            float shade = mat.shade;
            int tint = mat.tintColor;
            float tr = ((tint >> 16) & 0xFF) * shade;
            float tg = ((tint >> 8) & 0xFF) * shade;
            float tb = (tint & 0xFF) * shade;
            byte r = (byte) Math.min(255, (int) tr);
            byte g = (byte) Math.min(255, (int) tg);
            byte b = (byte) Math.min(255, (int) tb);
            byte a = (byte) (mat.alpha & 0xFF);
            byte light = (byte) (mat.light & 0xFF);
            for (int i = 0; i < 4; i++) {
                float rx = t.px[i];
                float ry = t.py[i];
                float rz = t.pz[i];
                float wx, wy, wz;
                switch (dir.getAxis()) {
                    case Y -> {
                        wx = (rx < 0.5f ? u0 : u1);
                        wy = slice + (ry < 0.5f ? 0.0f : 1.0f);
                        if (dir == Direction.DOWN)
                            wy = slice + (ry < 0.5f ? 0.0f : 1.0f);
                        wz = (rz < 0.5f ? v0 : v1);
                    }
                    case Z -> {
                        wx = (rx < 0.5f ? u0 : u1);
                        wy = (ry < 0.5f ? v0 : v1);
                        wz = slice + (rz < 0.5f ? 0.0f : 1.0f);
                    }
                    default -> {
                        wx = slice + (rx < 0.5f ? 0.0f : 1.0f);
                        wy = (ry < 0.5f ? v0 : v1);
                        wz = (rz < 0.5f ? u0 : u1);
                    }
                }
                short px = (short) (wx * 256.0f);
                short py = (short) (wy * 256.0f);
                short pz = (short) (wz * 256.0f);
                short su = (short) (t.u[i] * 65535f);
                short sv = (short) (t.v[i] * 65535f);
                emitVertex(solidBuffer, px, py, pz, su, sv, r, g, b, a, light, normalIndex);
            }
            opaqueQuadCount++;
            noteQuad(false);
            greedyMergedQuads++;
        } catch (Exception ignored) {
        }
    }

    int getPaddedBlockStateId(int x, int y, int z) {
        int px = x + PADDED_RADIUS;
        int py = y + PADDED_RADIUS;
        int pz = z + PADDED_RADIUS;
        return snapshot.paddedBlockStates[(py * PADDED_SIZE + pz) * PADDED_SIZE + px];
    }

    BlockState getPaddedBlockState(int x, int y, int z) {
        int stateId = getPaddedBlockStateId(x, y, z);
        if (stateId == 0)
            return null;
        return getStateById(stateId);
    }

    BlockState getStateById(int stateId) {
        return StateTable.state(stateId);
    }

    BlockStateModel getCachedModel(BlockState state) {
        IdentityHashMap<BlockState, BlockStateModel> cache = MODEL_CACHE.get();
        BlockStateModel model = cache.get(state);
        if (model == null && !cache.containsKey(state)) {
            try {
                model = blockModels.get(state);
            } catch (RuntimeException ignored) {
                model = null;
            }
            if (cache.size() < MODEL_CACHE_CAP) {
                cache.put(state, model);
            }
        }
        return model;
    }

    byte getPaddedLight(int x, int y, int z) {
        int px = x + PADDED_RADIUS;
        int py = y + PADDED_RADIUS;
        int pz = z + PADDED_RADIUS;
        return snapshot.paddedLight[(py * PADDED_SIZE + pz) * PADDED_SIZE + px];
    }

    int getBiomeTint(int x, int y, int z) {
        return getBiomeTint(x, y, z, 0);
    }

    int getBiomeTint(int x, int y, int z, int tintIndex) {
        int slot = tintIndex >= 0 && tintIndex < BIOME_TINT_SLOTS ? tintIndex : 0;
        return snapshot.biomeTints[(y * 256 + z * 16 + x) * BIOME_TINT_SLOTS + slot];
    }

    boolean isGrassSideOverlay(TextureAtlasSprite sprite) {
        TextureAtlasSprite overlay = context.grassSideOverlaySprite;
        if (sprite == null) {
            return false;
        }
        try {
            Identifier spriteName = sprite.contents().name();
            if (Identifier.fromNamespaceAndPath("minecraft", "block/grass_block_side_overlay")
                    .equals(spriteName)) {
                return true;
            }
            if (overlay != null && spriteName.equals(overlay.contents().name())) {
                return true;
            }
        } catch (RuntimeException ignored) {
        }
        if (overlay == null) {
            return false;
        }
        if (sprite == overlay || sprite.contents() == overlay.contents()) {
            return true;
        }
        return sprite.atlasLocation().equals(overlay.atlasLocation()) &&
                Float.compare(sprite.getU0(), overlay.getU0()) == 0 &&
                Float.compare(sprite.getU1(), overlay.getU1()) == 0 &&
                Float.compare(sprite.getV0(), overlay.getV0()) == 0 &&
                Float.compare(sprite.getV1(), overlay.getV1()) == 0;
    }

    static boolean isFarDetail(BlockState state) {
        net.minecraft.world.level.block.Block b = state.getBlock();
        return b instanceof net.minecraft.world.level.block.SeagrassBlock
                || b instanceof net.minecraft.world.level.block.TallSeagrassBlock
                || b instanceof net.minecraft.world.level.block.FlowerBedBlock
                || b instanceof net.minecraft.world.level.block.LeafLitterBlock
                || b instanceof net.minecraft.world.level.block.MangrovePropaguleBlock
                || b instanceof net.minecraft.world.level.block.SeaPickleBlock;
    }

    boolean isCrossLike(BlockState state, BlockStateModel model, RandomSource random,
            BlockPos pos) {
        if (state.isAir() || state.isSolidRender()) {
            return false;
        }
        java.util.ArrayList<BlockStateModelPart> parts = PARTS_POOL.get();
        int savedSize = parts.size();
        try {
            random.setSeed(state.getSeed(pos));
            model.collectParts(random, parts);
            int orientations = 0;
            for (int i = savedSize; i < parts.size(); i++) {
                BlockStateModelPart part = parts.get(i);
                if (part == null) {
                    continue;
                }
                for (Direction direction : ALL_DIRECTIONS) {
                    List<BakedQuad> quads = part.getQuads(direction);
                    if (quads != null && !quads.isEmpty()) {
                        return false;
                    }
                }
                List<BakedQuad> quads = part.getQuads(null);
                if (quads == null) {
                    continue;
                }
                for (BakedQuad quad : quads) {
                    if (quad == null) {
                        continue;
                    }
                    int orientation = crossQuadOrientation(quad);
                    if (orientation == 0) {
                        return false;
                    }
                    orientations |= orientation;
                }
            }
            return orientations == 3;
        } catch (RuntimeException ignored) {
            return false;
        } finally {
            while (parts.size() > savedSize) {
                parts.remove(parts.size() - 1);
            }
        }
    }

    static int crossQuadOrientation(BakedQuad quad) {
        org.joml.Vector3fc a = quad.position(0);
        org.joml.Vector3fc b = quad.position(1);
        org.joml.Vector3fc c = quad.position(2);
        float ux = b.x() - a.x(), uy = b.y() - a.y(), uz = b.z() - a.z();
        float vx = c.x() - a.x(), vy = c.y() - a.y(), vz = c.z() - a.z();
        float nx = uy * vz - uz * vy;
        float ny = uz * vx - ux * vz;
        float nz = ux * vy - uy * vx;
        float scale = Math.max(Math.abs(nx), Math.abs(nz));
        float eps = 1.0e-4f;
        if (scale < eps || Math.abs(ny) > eps * scale
                || Math.min(Math.abs(nx), Math.abs(nz)) < eps * scale) {
            return 0;
        }
        org.joml.Vector3fc d = quad.position(3);
        if (Math.abs(nx * (d.x() - a.x()) + ny * (d.y() - a.y())
                + nz * (d.z() - a.z())) > eps * scale) {
            return 0;
        }
        return nx * nz > 0 ? 1 : 2;
    }

    void renderBlockModel(BlockStateModel model, BlockState state, BlockPos pos,
            int lx, int ly, int lz, RandomSource random) {
        boolean blockEmitsLight;
        try {
            blockEmitsLight = state.getLightEmission() != 0;
        } catch (RuntimeException ignored) {
            blockEmitsLight = false;
        }
        boolean crossLike = isCrossLike(state, model, random, pos);
        if (lodTier >= 2 && (crossLike || isFarDetail(state))) {
            return;
        }
        if (lodTier >= 1 && state.getBlock() instanceof net.minecraft.world.level.block.VineBlock) {
            return;
        }
        try {
            random.setSeed(state.getSeed(pos));
            java.util.ArrayList<BlockStateModelPart> parts = PARTS_POOL.get();
            parts.clear();
            model.collectParts(random, parts);
            for (BlockStateModelPart part : parts) {
                if (part == null) {
                    continue;
                }
                boolean partAO;
                try {
                    partAO = part.useAmbientOcclusion();
                } catch (RuntimeException ignored) {
                    partAO = true;
                }
                boolean forceFlat = crossLike || !partAO || blockEmitsLight;
                for (Direction direction : ALL_DIRECTIONS) {
                    if (lodTier >= 1 && isGreedyCovered(lx, ly, lz, direction))
                        continue;
                    List<BakedQuad> quads;
                    try {
                        quads = part.getQuads(direction);
                    } catch (RuntimeException ignored) {
                        continue;
                    }
                    if (quads == null || quads.isEmpty() || shouldCullFace(lx, ly, lz, direction, state))
                        continue;
                    for (BakedQuad quad : quads) {
                        if (quad != null) {
                            emitBakedQuad(quad, lx, ly, lz, state, false, forceFlat, crossLike, false);
                        }
                    }
                }
                try {
                    List<BakedQuad> noCull = part.getQuads(null);
                    if (noCull != null) {
                        for (BakedQuad quad : noCull) {
                            if (quad != null) {
                                emitBakedQuad(quad, lx, ly, lz, state, false, true, crossLike, !partAO);
                            }
                        }
                    }
                } catch (RuntimeException ignored) {
                }
            }
        } catch (RuntimeException ignored) {
        }
    }

    boolean shouldCullFace(int x, int y, int z, Direction direction, BlockState state) {
        int nx = x + direction.getStepX();
        int ny = y + direction.getStepY();
        int nz = z + direction.getStepZ();
        int neighborId = getPaddedBlockStateId(nx, ny, nz);
        if (neighborId == 0)
            return false;
        int nf = StateTable.flags(neighborId);
        if ((nf & StateTable.LEAVES) == 0
                && (nf & (1 << direction.getOpposite().get3DDataValue())) != 0
                && !(state.getBlock() instanceof LeavesBlock)) {
            return true;
        }
        BlockState neighbor = getStateById(neighborId);
        if (neighbor.isAir())
            return false;
        boolean currentIsLeaves = state.getBlock() instanceof LeavesBlock;
        boolean neighborIsLeaves = neighbor.getBlock() instanceof LeavesBlock;
        if (currentIsLeaves || neighborIsLeaves) {
            return isOpaqueForCulling(neighbor);
        }
        com.pebbles_boon.metalrender.culling.ShapeComparisonCache cache = SHAPE_CACHE.get();
        return com.pebbles_boon.metalrender.culling.BlockFaceCulling.shouldCullFace(state, neighbor,
                direction, cache);
    }

    boolean isOpaqueForCulling(BlockState state) {
        if (state.isSolidRender()) {
            return true;
        }
        return fastLeaves && state.getBlock() instanceof LeavesBlock;
    }

    void renderFluid(FluidState fluid, BlockPos pos, int lx, int ly, int lz) {
        boolean isWater = fluid.getType() == net.minecraft.world.level.material.Fluids.WATER ||
                fluid.getType() == net.minecraft.world.level.material.Fluids.WATER;
        boolean isLava = fluid.getType() == net.minecraft.world.level.material.Fluids.LAVA ||
                fluid.getType() == net.minecraft.world.level.material.Fluids.LAVA;
        if (!isWater && !isLava) {
            return;
        }

        BlockState self = getPaddedBlockState(lx, ly, lz);
        BlockState above = getPaddedBlockState(lx, ly + 1, lz);
        boolean upVisible = above == null || fluid.getType() != above.getFluidState().getType();
        BlockState below = getPaddedBlockState(lx, ly - 1, lz);
        boolean downVisible = net.minecraft.client.renderer.block.FluidRenderer.shouldRenderFace(
                fluid, self, Direction.DOWN, below != null ? below.getFluidState()
                        : net.minecraft.world.level.material.Fluids.EMPTY.defaultFluidState());

        float[] cornerHeights = this.cornerHeights;
        cornerHeights[0] = sampleFluidCornerHeight(lx, ly, lz, 0, 0, isLava);
        cornerHeights[1] = sampleFluidCornerHeight(lx, ly, lz, 1, 0, isLava);
        cornerHeights[2] = sampleFluidCornerHeight(lx, ly, lz, 1, 1, isLava);
        cornerHeights[3] = sampleFluidCornerHeight(lx, ly, lz, 0, 1, isLava);

        if (arenaWater) {
            for (int i = 0; i < 4; i++) {
                cornerHeights[i] = Math.round(cornerHeights[i] * 128.0f) / 128.0f;
            }
        }

        byte light = computeFluidLight(lx, ly, lz);
        int fluidColor = isLava ? 0xFFFFFF : getBiomeTint(lx, ly, lz);
        byte r = (byte) ((fluidColor >> 16) & 0xFF);
        byte g = (byte) ((fluidColor >> 8) & 0xFF);
        byte b = (byte) (fluidColor & 0xFF);
        byte a = isLava ? (byte) 0xFF : WATER_ALPHA;

        float minHeight = Math.min(Math.min(cornerHeights[0], cornerHeights[1]),
                Math.min(cornerHeights[2], cornerHeights[3]));
        if (upVisible && !fluidFaceOccluded(above, Direction.UP, minHeight)) {
            float flowAngle = computeFluidFlowAngle(fluid, pos);
            float h = cornerHeights[0];
            if (arenaWater && MERGE_FLUID_TOPS && Float.isNaN(flowAngle) && h > 0.0f
                    && cornerHeights[1] == h && cornerHeights[2] == h && cornerHeights[3] == h) {
                deferFluidTop(lx, ly, lz, h, fluidColor, light, isLava);
            } else {
                renderFluidTop(lx, ly, lz, cornerHeights, r, g, b, a, light, flowAngle, isLava);
            }
        }

        for (Direction dir : ALL_DIRECTIONS) {
            if (dir.getAxis() == Direction.Axis.Y)
                continue;
            int nx = lx + dir.getStepX();
            int nz = lz + dir.getStepZ();
            if (isWater && ((nx < 0 && (missingNeighbors & NEIGHBOR_MISSING_MINUS_X) != 0)
                    || (nx > 15 && (missingNeighbors & NEIGHBOR_MISSING_PLUS_X) != 0)
                    || (nz < 0 && (missingNeighbors & NEIGHBOR_MISSING_MINUS_Z) != 0)
                    || (nz > 15 && (missingNeighbors & NEIGHBOR_MISSING_PLUS_Z) != 0)))
                continue;
            BlockState neighbor = getPaddedBlockState(nx, ly, nz);
            if (!net.minecraft.client.renderer.block.FluidRenderer.shouldRenderFace(fluid, self, dir,
                    neighbor != null ? neighbor.getFluidState()
                            : net.minecraft.world.level.material.Fluids.EMPTY.defaultFluidState()))
                continue;
            float sideHeight = switch (dir) {
                case NORTH -> Math.max(cornerHeights[0], cornerHeights[1]);
                case SOUTH -> Math.max(cornerHeights[3], cornerHeights[2]);
                case WEST -> Math.max(cornerHeights[0], cornerHeights[3]);
                default -> Math.max(cornerHeights[1], cornerHeights[2]);
            };
            if (fluidFaceOccluded(neighbor, dir, sideHeight))
                continue;
            renderFluidSide(lx, ly, lz, dir, cornerHeights, r, g, b, a, light, isLava);
        }

        if (downVisible && lodTier < 2) {
            BlockState downState = getPaddedBlockState(lx, ly - 1, lz);
            if (!fluidFaceOccluded(downState, Direction.DOWN, fluid.getOwnHeight())) {
                renderFluidBottom(lx, ly, lz, r, g, b, a, light, isLava);
            }
        }
    }

    boolean fluidFaceOccluded(BlockState state, Direction direction, float height) {
        if (state == null) {
            return false;
        }
        if (state.getBlock() instanceof net.minecraft.world.level.block.HalfTransparentBlock) {
            return true;
        }
        net.minecraft.world.phys.shapes.VoxelShape shape = state.getFaceOcclusionShape(
                direction.getOpposite());
        if (shape.isEmpty()) {
            return false;
        }
        return net.minecraft.world.phys.shapes.Shapes.blockOccludes(
                net.minecraft.world.phys.shapes.Shapes.box(0.0, 0.0, 0.0, 1.0, height, 1.0),
                shape, direction);
    }

    void deferFluidTop(int lx, int ly, int lz, float h, int rgb, byte light, boolean lava) {
        if (fluidTops == null) {
            fluidTops = FLUID_TOP_GRID.get();
            java.util.Arrays.fill(fluidTops, 0L);
        }
        int hq = Math.round(h * 128.0f);
        fluidTops[(ly * 16 + lz) * 16 + lx] = (1L << 62) | ((long) hq << 40) | ((lava ? 1L : 0L) << 39)
                | ((long) (light & 0xFF) << 24) | (rgb & 0xFFFFFFL);
        fluidTopCount++;
    }

    // emit merged fluid tops
    void emitMergedFluidTops() {
        long[] grid = fluidTops;
        for (int y = 0; y < 16; y++) {
            for (int z = 0; z < 16; z++) {
                for (int x = 0; x < 16; x++) {
                    int at = (y * 16 + z) * 16 + x;
                    long key = grid[at];
                    if (key == 0L) {
                        continue;
                    }
                    int w = 1;
                    while (x + w < 16 && grid[at + w] == key) {
                        w++;
                    }
                    int d = 1;
                    grow: while (z + d < 16) {
                        int row = (y * 16 + z + d) * 16 + x;
                        for (int k = 0; k < w; k++) {
                            if (grid[row + k] != key) {
                                break grow;
                            }
                        }
                        d++;
                    }
                    for (int dz = 0; dz < d; dz++) {
                        int row = (y * 16 + z + dz) * 16 + x;
                        for (int k = 0; k < w; k++) {
                            grid[row + k] = 0L;
                        }
                    }
                    boolean lava = ((key >> 39) & 1L) != 0L;
                    int hq = (int) ((key >> 40) & 0xFFL);
                    byte light = (byte) ((key >> 24) & 0xFFL);
                    byte r = (byte) ((key >> 16) & 0xFF);
                    byte g = (byte) ((key >> 8) & 0xFF);
                    byte b = (byte) (key & 0xFF);
                    byte a = lava ? (byte) 0xFF : WATER_ALPHA;
                    short px0 = (short) (x * 256);
                    short px1 = (short) ((x + w) * 256);
                    short pz0 = (short) (z * 256);
                    short pz1 = (short) ((z + d) * 256);
                    short py = (short) (y * 256 + hq * 2 - Math.round(FLUID_EPSILON * 256.0f));
                    TextureAtlasSprite sprite = lava ? context.lavaStillSprite : context.waterStillSprite;
                    short u0 = mapFluidU(sprite, 0.0f);
                    short u1 = mapFluidU(sprite, 1.0f);
                    short v0 = mapFluidV(sprite, 0.0f);
                    short v1 = mapFluidV(sprite, 1.0f);
                    emitVertex(waterBuffer, px0, py, pz0, u0, v0, r, g, b, a, light, (byte) 1);
                    emitVertex(waterBuffer, px0, py, pz1, u0, v1, r, g, b, a, light, (byte) 1);
                    emitVertex(waterBuffer, px1, py, pz1, u1, v1, r, g, b, a, light, (byte) 1);
                    emitVertex(waterBuffer, px1, py, pz0, u1, v0, r, g, b, a, light, (byte) 1);
                    waterQuadCount++;
                    noteQuad(true);
                    if (w * d > 1) {
                        greedyMergedQuads++;
                    }
                    x += w - 1;
                }
            }
        }
        fluidTopCount = 0;
    }

    byte computeFluidLight(int lx, int ly, int lz) {
        byte self = getPaddedLight(lx, ly, lz);
        byte above = getPaddedLight(lx, ly + 1, lz);
        int block = Math.max(self & 0xF, above & 0xF);
        int sky = Math.max((self >> 4) & 0xF, (above >> 4) & 0xF);
        return (byte) (block | (sky << 4));
    }

    boolean isWaterFluid(FluidState fs) {
        return fs.getType() == net.minecraft.world.level.material.Fluids.WATER ||
                fs.getType() == net.minecraft.world.level.material.Fluids.WATER;
    }

    boolean isLavaFluid(FluidState fs) {
        return fs.getType() == net.minecraft.world.level.material.Fluids.LAVA ||
                fs.getType() == net.minecraft.world.level.material.Fluids.LAVA;
    }

    short mapFluidU(TextureAtlasSprite sprite, float u) {
        if (sprite == null) {
            return (short) (u * 65535f);
        }
        float t = sprite.getU0() + u * (sprite.getU1() - sprite.getU0());
        return (short) (t * 65535f);
    }

    short mapFluidV(TextureAtlasSprite sprite, float v) {
        if (sprite == null) {
            return (short) (v * 65535f);
        }
        float t = sprite.getV0() + v * (sprite.getV1() - sprite.getV0());
        return (short) (t * 65535f);
    }

    float sampleFluidHeight(int x, int y, int z, boolean lava) {
        BlockState state = getPaddedBlockState(x, y, z);
        if (state == null)
            return 0.0f;
        FluidState fs = state.getFluidState();
        boolean matchingFluid = lava ? isLavaFluid(fs) : isWaterFluid(fs);
        if (matchingFluid) {
            BlockState above = getPaddedBlockState(x, y + 1, z);
            if (above != null) {
                FluidState aboveFs = above.getFluidState();
                if (lava ? isLavaFluid(aboveFs) : isWaterFluid(aboveFs)) {
                    return 1.0f;
                }
            }
            return fs.getOwnHeight();
        }
        return state.isSolid() ? -1.0f : 0.0f;
    }

    float sampleFluidCornerHeight(int lx, int ly, int lz, int dx, int dz,
            boolean lava) {
        float weightedHeight = 0.0f;
        int weight = 0;
        for (int sx = 0; sx <= 1; sx++) {
            for (int sz = 0; sz <= 1; sz++) {
                int nx = lx + dx + sx - 1;
                int nz = lz + dz + sz - 1;
                float height = sampleFluidHeight(nx, ly, nz, lava);
                if (height >= 1.0f) {
                    return 1.0f;
                }
                if (height >= 0.8f) {
                    weightedHeight += height * 10.0f;
                    weight += 10;
                } else if (height >= 0.0f) {
                    weightedHeight += height;
                    weight++;
                }
            }
        }
        return weight > 0 ? weightedHeight / weight : 0.0f;
    }

    float computeFluidFlowAngle(FluidState fluid, BlockPos pos) {
        Vec3 flow = context.world != null
                ? fluid.getFlow(context.world, pos)
                : Vec3.ZERO;
        if (flow.x == 0.0 && flow.z == 0.0) {
            return Float.NaN;
        }
        return (float) Math.atan2(flow.z, flow.x);
    }

    void renderFluidTop(int lx, int ly, int lz, float[] heights, byte r, byte g, byte b, byte a, byte light,
            float flowAngle, boolean lava) {
        float h0 = heights[0];
        float h1 = heights[1];
        float h2 = heights[2];
        float h3 = heights[3];
        float minH = Math.min(Math.min(h0, h1), Math.min(h2, h3));
        if (minH <= 0.0f)
            return;

        float y0 = ly + h0 - FLUID_EPSILON;
        float y1 = ly + h1 - FLUID_EPSILON;
        float y2 = ly + h2 - FLUID_EPSILON;
        float y3 = ly + h3 - FLUID_EPSILON;

        short px0 = (short) (lx * 256.0f);
        short pz0 = (short) (lz * 256.0f);
        short px1 = (short) ((lx + 1) * 256.0f);
        short pz1 = (short) ((lz + 1) * 256.0f);

        short py0 = (short) (y0 * 256.0f);
        short py1 = (short) (y1 * 256.0f);
        short py2 = (short) (y2 * 256.0f);
        short py3 = (short) (y3 * 256.0f);

        float fu0, fv0, fu1, fv1, fu2, fv2, fu3, fv3;
        if (Float.isNaN(flowAngle)) {
            fu0 = 0.0f;
            fv0 = 0.0f;
            fu1 = 0.0f;
            fv1 = 1.0f;
            fu2 = 1.0f;
            fv2 = 1.0f;
            fu3 = 1.0f;
            fv3 = 0.0f;
        } else {
            float dir = flowAngle - ((float) Math.PI / 2.0f);
            float sin = (float) Math.sin(dir) * 0.25f;
            float cos = (float) Math.cos(dir) * 0.25f;
            fu0 = 0.5f + (-cos - sin);
            fv0 = 0.5f + (-cos + sin);
            fu1 = 0.5f + (-cos + sin);
            fv1 = 0.5f + (cos + sin);
            fu2 = 0.5f + (cos + sin);
            fv2 = 0.5f + (cos - sin);
            fu3 = 0.5f + (cos - sin);
            fv3 = 0.5f + (-cos - sin);
        }

        boolean flowing = !Float.isNaN(flowAngle);
        TextureAtlasSprite topSprite = lava
                ? (flowing ? context.lavaFlowingSprite : context.lavaStillSprite)
                : (flowing ? context.waterFlowingSprite : context.waterStillSprite);
        short u0 = mapFluidU(topSprite, fu0);
        short v0 = mapFluidV(topSprite, fv0);
        short u1 = mapFluidU(topSprite, fu1);
        short v1 = mapFluidV(topSprite, fv1);
        short u2 = mapFluidU(topSprite, fu2);
        short v2 = mapFluidV(topSprite, fv2);
        short u3 = mapFluidU(topSprite, fu3);
        short v3 = mapFluidV(topSprite, fv3);

        GrowableStagingBuffer target = waterBuffer;
        emitVertex(target, px0, py0, pz0, u0, v0, r, g, b, a, light, (byte) 1);
        emitVertex(target, px0, py3, pz1, u1, v1, r, g, b, a, light, (byte) 1);
        emitVertex(target, px1, py2, pz1, u2, v2, r, g, b, a, light, (byte) 1);
        emitVertex(target, px1, py1, pz0, u3, v3, r, g, b, a, light, (byte) 1);
        waterQuadCount++;
        noteQuad(true);
    }

    void renderFluidSide(int lx, int ly, int lz, Direction dir, float[] heights, byte r, byte g, byte b,
            byte a,
            byte light, boolean lava) {
        float h0, h1;
        short x0, z0, x1, z1;
        TextureAtlasSprite sideSprite = lava ? context.lavaFlowingSprite : context.waterFlowingSprite;

        switch (dir) {
            case NORTH:
                h0 = heights[0];
                h1 = heights[1];
                x0 = (short) (lx * 256.0f);
                z0 = (short) ((lz + FLUID_EPSILON) * 256.0f);
                x1 = (short) ((lx + 1) * 256.0f);
                z1 = (short) ((lz + FLUID_EPSILON) * 256.0f);
                break;
            case SOUTH:
                h0 = heights[3];
                h1 = heights[2];
                x0 = (short) (lx * 256.0f);
                z0 = (short) ((lz + 1 - FLUID_EPSILON) * 256.0f);
                x1 = (short) ((lx + 1) * 256.0f);
                z1 = (short) ((lz + 1 - FLUID_EPSILON) * 256.0f);
                break;
            case WEST:
                h0 = heights[0];
                h1 = heights[3];
                x0 = (short) ((lx + FLUID_EPSILON) * 256.0f);
                z0 = (short) (lz * 256.0f);
                x1 = (short) ((lx + FLUID_EPSILON) * 256.0f);
                z1 = (short) ((lz + 1) * 256.0f);
                break;
            case EAST:
                h0 = heights[1];
                h1 = heights[2];
                x0 = (short) ((lx + 1 - FLUID_EPSILON) * 256.0f);
                z0 = (short) (lz * 256.0f);
                x1 = (short) ((lx + 1 - FLUID_EPSILON) * 256.0f);
                z1 = (short) ((lz + 1) * 256.0f);
                break;
            default:
                return;
        }

        short py0 = (short) ((ly + h0) * 256.0f);
        short py1 = (short) ((ly + h1) * 256.0f);
        short pyBase = (short) (ly * 256.0f);
        short uLeft = mapFluidU(sideSprite, 0.5f);
        short uRight = mapFluidU(sideSprite, 0.0f);
        short vTop0 = mapFluidV(sideSprite, (1.0f - h0) * 0.5f);
        short vTop1 = mapFluidV(sideSprite, (1.0f - h1) * 0.5f);
        short vBottom = mapFluidV(sideSprite, 0.5f);

        byte normal = (byte) dir.get3DDataValue();
        GrowableStagingBuffer target = waterBuffer;
        emitVertex(target, x0, py0, z0, uLeft, vTop0, r, g, b, a, light, normal);
        emitVertex(target, x0, pyBase, z0, uLeft, vBottom, r, g, b, a, light, normal);
        emitVertex(target, x1, pyBase, z1, uRight, vBottom, r, g, b, a, light, normal);
        emitVertex(target, x1, py1, z1, uRight, vTop1, r, g, b, a, light, normal);
        waterQuadCount++;
        noteQuad(true);
    }

    void renderFluidBottom(int lx, int ly, int lz, byte r, byte g, byte b, byte a, byte light,
            boolean lava) {
        short px0 = (short) (lx * 256.0f);
        short pz0 = (short) (lz * 256.0f);
        short px1 = (short) ((lx + 1) * 256.0f);
        short pz1 = (short) ((lz + 1) * 256.0f);
        short py = (short) ((ly + FLUID_EPSILON) * 256.0f);

        TextureAtlasSprite bottomSprite = lava ? context.lavaStillSprite : context.waterStillSprite;
        short u0 = mapFluidU(bottomSprite, 0.0f);
        short u1 = mapFluidU(bottomSprite, 1.0f);
        short v0 = mapFluidV(bottomSprite, 0.0f);
        short v1 = mapFluidV(bottomSprite, 1.0f);

        GrowableStagingBuffer target = waterBuffer;
        emitVertex(target, px0, py, pz1, u0, v1, r, g, b, a, light, (byte) 0);
        emitVertex(target, px0, py, pz0, u0, v0, r, g, b, a, light, (byte) 0);
        emitVertex(target, px1, py, pz0, u1, v0, r, g, b, a, light, (byte) 0);
        emitVertex(target, px1, py, pz1, u1, v1, r, g, b, a, light, (byte) 0);
        waterQuadCount++;
        noteQuad(true);
    }

    void emitBakedQuad(BakedQuad quad, int lx, int ly, int lz,
            BlockState state, boolean water, boolean forceFlat, boolean crossLike, boolean ownLight) {
        boolean keepDetail = !water && !crossLike && !state.isSolidRender();
        detailOverride = keepDetail;
        boolean translucentLayer = !water
                && quad.materialInfo().layer() == net.minecraft.client.renderer.chunk.ChunkSectionLayer.TRANSLUCENT;
        GrowableStagingBuffer target = (water || translucentLayer) ? waterBuffer : solidBuffer;
        Direction face = quad.direction();
        float[] glassDu = null;
        float[] glassDv = null;
        if (translucentLayer && face != null && lodTier == 0 && smoothGlassEnabled && isGlassBlock(state)) {
            glassDu = new float[4];
            glassDv = new float[4];
            computeGlassInset(quad, lx, ly, lz, state, face, glassDu, glassDv);
        }
        byte normalIndex = (byte) (face != null && state.isSolidRender()
                ? face.get3DDataValue()
                : 6);
        if (translucentLayer && face != null) {
            normalIndex = (byte) (8 | face.get3DDataValue());
        }
        Direction shadeFace = quad.materialInfo().shadeDirectionOverride() != null
                ? quad.materialInfo().shadeDirectionOverride()
                : face;
        float shade = !crossLike && shadeFace != null
                && shadeFace.get3DDataValue() < context.faceShade.length
                        ? context.faceShade[shadeFace.get3DDataValue()]
                        : 1.0f;

        boolean opaqueLeaves = fastLeaves && state.getBlock() instanceof LeavesBlock;

        TextureAtlasSprite quadSprite = quad.materialInfo().sprite();
        boolean grassOverlay = state.getBlock() == Blocks.GRASS_BLOCK &&
                isGrassSideOverlay(quadSprite);
        boolean grassSideTint = grassOverlay ||
                (state.getBlock() == Blocks.GRASS_BLOCK && face != null
                        && face.getAxis() != Direction.Axis.Y
                        && quad.materialInfo().tintIndex() == 0);
        boolean tinted = grassSideTint || quad.materialInfo().isTinted()
                || quad.materialInfo().tintIndex() >= 0;
        int tintIndex = grassSideTint ? 0 : quad.materialInfo().tintIndex();
        int blockColor = tinted ? getBiomeTint(lx, ly, lz, tintIndex) : 0xFFFFFF;
        byte tintR = (byte) ((blockColor >> 16) & 0xFF);
        byte tintG = (byte) ((blockColor >> 8) & 0xFF);
        byte tintB = (byte) (blockColor & 0xFF);

        boolean smoothAO = !forceFlat && (lodTier == 0 || keepDetail) && face != null && smoothLightingEnabled;
        boolean faceCubic = false;
        if (smoothAO) {
            float minX = 32f, minY = 32f, minZ = 32f;
            float maxX = -32f, maxY = -32f, maxZ = -32f;
            for (int i = 0; i < 4; i++) {
                org.joml.Vector3fc p = quad.position(i);
                minX = Math.min(minX, p.x());
                maxX = Math.max(maxX, p.x());
                minY = Math.min(minY, p.y());
                maxY = Math.max(maxY, p.y());
                minZ = Math.min(minZ, p.z());
                maxZ = Math.max(maxZ, p.z());
            }
            faceCubic = switch (face.getAxis()) {
                case Y -> minY == maxY
                        && (face == Direction.UP ? maxY > 0.9999f : minY < 1.0e-4f);
                case Z -> minZ == maxZ
                        && (face == Direction.SOUTH ? maxZ > 0.9999f : minZ < 1.0e-4f);
                default -> minX == maxX
                        && (face == Direction.EAST ? maxX > 0.9999f : minX < 1.0e-4f);
            };
        }

        for (int i = 0; i < 4; i++) {
            org.joml.Vector3fc pos = quad.position(i);
            long packedUV = quad.packedUV(i);
            float x = pos.x() + lx;
            float y = pos.y() + ly;
            float z = pos.z() + lz;
            if (grassSideTint && face != null && face.getAxis() != Direction.Axis.Y) {
                x += face.getStepX() * GRASS_OVERLAY_OFFSET;
                y += face.getStepY() * GRASS_OVERLAY_OFFSET;
                z += face.getStepZ() * GRASS_OVERLAY_OFFSET;
            }
            float u = Float.intBitsToFloat((int) packedUV);
            float v = Float.intBitsToFloat((int) (packedUV >> 32));
            if (glassDu != null) {
                u += glassDu[i];
                v += glassDv[i];
            }

            boolean fire = state.getBlock() instanceof net.minecraft.world.level.block.BaseFireBlock;
            short px = fire ? packFireCoordinate(pos.x(), lx) : (short) (x * 256.0f);
            short py = fire ? packFireCoordinate(pos.y(), ly) : (short) (y * 256.0f);
            short pz = fire ? packFireCoordinate(pos.z(), lz) : (short) (z * 256.0f);
            short su = (short) (u * 65535f);
            short sv = (short) (v * 65535f);

            byte light;
            float ao;
            if (crossLike || ownLight) {
                light = getPaddedLight(lx, ly, lz);
                int bl = Math.max(light & 0xF, Math.min(15, quad.materialInfo().lightEmission()));
                light = (byte) ((light & 0xF0) | bl);
                ao = 1.0f;
            } else if (lodTier >= 2 && !keepDetail) {
                light = computeFaceLightFast(lx, ly, lz, face, quad.materialInfo().lightEmission());
                ao = 1.0f;
            } else {
                computeVertexLighting(lx, ly, lz, face, faceCubic, pos.x(), pos.y(),
                        pos.z(), quad.materialInfo().lightEmission(), forceFlat);
                light = (byte) ((computedBlock & 0xF) | ((computedSky & 0xF) << 4));
                ao = computedAO;
            }

            float fr, fg, fb;
            if (tinted) {
                fr = (tintR & 0xFF) * shade * ao;
                fg = (tintG & 0xFF) * shade * ao;
                fb = (tintB & 0xFF) * shade * ao;
            } else {
                fr = 255f * shade * ao;
                fg = 255f * shade * ao;
                fb = 255f * shade * ao;
            }
            byte r = (byte) Math.min(255, (int) fr);
            byte g = (byte) Math.min(255, (int) fg);
            byte b = (byte) Math.min(255, (int) fb);
            byte a = translucentLayer ? TRANSLUCENT_BLOCK_ALPHA
                    : (opaqueLeaves ? (byte) 0xFE : (byte) 0xFF);

            emitVertex(target, px, py, pz, su, sv, r, g, b, a, light, normalIndex);
        }
        if (water || translucentLayer) {
            waterQuadCount++;
            noteQuad(true);
        } else {
            opaqueQuadCount++;
            noteQuad(false);
        }
    }

    static boolean isGlassBlock(BlockState state) {
        net.minecraft.world.level.block.Block block = state.getBlock();
        return block instanceof net.minecraft.world.level.block.TransparentBlock
                || block instanceof net.minecraft.world.level.block.TintedGlassBlock;
    }

    boolean sameGlassAt(int x, int y, int z, BlockState state) {
        int id = getPaddedBlockStateId(x, y, z);
        return id != 0 && getStateById(id) == state;
    }

    static float axisComponent(org.joml.Vector3fc p, Direction.Axis axis) {
        return axis == Direction.Axis.X ? p.x() : axis == Direction.Axis.Y ? p.y() : p.z();
    }

    void computeGlassInset(BakedQuad quad, int lx, int ly, int lz, BlockState state,
            Direction face, float[] du, float[] dv) {
        final float inset = 1.5f / 16.0f;
        for (Direction.Axis axis : Direction.Axis.values()) {
            if (axis == face.getAxis()) {
                continue;
            }
            Direction plus = Direction.get(Direction.AxisDirection.POSITIVE, axis);
            Direction minus = plus.getOpposite();
            boolean joinPlus = sameGlassAt(lx + plus.getStepX(), ly + plus.getStepY(), lz + plus.getStepZ(), state);
            boolean joinMinus = sameGlassAt(lx + minus.getStepX(), ly + minus.getStepY(), lz + minus.getStepZ(), state);
            if (!joinPlus && !joinMinus) {
                continue;
            }
            int lo = -1;
            int hi = -1;
            for (int i = 0; i < 4 && lo < 0; i++) {
                for (int j = 0; j < 4; j++) {
                    org.joml.Vector3fc pi = quad.position(i);
                    org.joml.Vector3fc pj = quad.position(j);
                    float along = axisComponent(pj, axis) - axisComponent(pi, axis);
                    if (along < 0.5f) {
                        continue;
                    }
                    float off = Math.abs(pj.x() - pi.x()) + Math.abs(pj.y() - pi.y()) + Math.abs(pj.z() - pi.z())
                            - along;
                    if (off < 1.0e-4f) {
                        lo = i;
                        hi = j;
                        break;
                    }
                }
            }
            if (lo < 0) {
                continue;
            }
            float span = axisComponent(quad.position(hi), axis) - axisComponent(quad.position(lo), axis);
            long pl = quad.packedUV(lo);
            long ph = quad.packedUV(hi);
            float gu = (Float.intBitsToFloat((int) ph) - Float.intBitsToFloat((int) pl)) / span;
            float gv = (Float.intBitsToFloat((int) (ph >> 32)) - Float.intBitsToFloat((int) (pl >> 32))) / span;
            for (int i = 0; i < 4; i++) {
                float c = axisComponent(quad.position(i), axis);
                if (joinPlus && c > 0.9999f) {
                    du[i] -= gu * inset;
                    dv[i] -= gv * inset;
                } else if (joinMinus && c < 1.0e-4f) {
                    du[i] += gu * inset;
                    dv[i] += gv * inset;
                }
            }
        }
    }

    short packFireCoordinate(float position, int blockOffset) {
        int packed = Math.round(position * 256.0f);
        int boundary = Math.round(position);
        if (position != boundary && packed == boundary * 256) {
            packed += position > boundary ? 1 : -1;
        }
        return (short) (blockOffset * 256 + packed);
    }

    byte computeFaceLightFast(int lx, int ly, int lz, Direction face, int emission) {
        int sx = lx;
        int sy = ly;
        int sz = lz;
        if (face != null) {
            sx = clampLocal(lx + face.getStepX());
            sy = clampLocal(ly + face.getStepY());
            sz = clampLocal(lz + face.getStepZ());
        }
        byte light = getPaddedLight(sx, sy, sz);
        int bl = light & 0xF;
        int sl = (light >> 4) & 0xF;
        if (emission > 0) {
            bl = Math.max(bl, Math.min(15, emission));
        }
        return (byte) ((bl & 0xF) | ((sl & 0xF) << 4));
    }

    int computedBlock;
    int computedSky;
    float computedAO;

    void computeVertexLighting(int lx, int ly, int lz, Direction face,
            boolean faceCubic, float vx, float vy, float vz, int emission, boolean flatLight) {
        if (!flatLight && (lodTier == 0 || detailOverride) && face != null && smoothLightingEnabled) {
            computeSmoothLightAndAO(lx, ly, lz, face, faceCubic, vx, vy, vz, emission);
            return;
        }
        if (face == null) {
            byte light = getPaddedLight(lx, ly, lz);
            computedBlock = light & 0xF;
            computedSky = (light >> 4) & 0xF;
            computedAO = 1.0f;
            return;
        }
        byte light = computeFaceLightFast(lx, ly, lz, face, emission);
        computedBlock = light & 0xF;
        computedSky = (light >> 4) & 0xF;
        computedAO = 1.0f;
    }

    void computeSmoothLightAndAO(int lx, int ly, int lz, Direction face,
            boolean faceCubic, float vx, float vy, float vz, int emission) {
        int stepX = face.getStepX();
        int stepY = face.getStepY();
        int stepZ = face.getStepZ();

        int bx;
        int by;
        int bz;
        if (faceCubic) {
            bx = lx + stepX;
            by = ly + stepY;
            bz = lz + stepZ;
        } else {
            bx = lx;
            by = ly;
            bz = lz;
        }

        int a1;
        int a2;
        switch (face.getAxis()) {
            case X -> {
                a1 = 1;
                a2 = 2;
            }
            case Y -> {
                a1 = 0;
                a2 = 2;
            }
            default -> {
                a1 = 0;
                a2 = 1;
            }
        }
        float p1 = a1 == 0 ? vx : (a1 == 1 ? vy : vz);
        float p2 = a2 == 0 ? vx : (a2 == 1 ? vy : vz);
        int d1 = p1 > 0.5f ? 1 : -1;
        int d2 = p2 > 0.5f ? 1 : -1;

        int s1x = bx;
        int s1y = by;
        int s1z = bz;
        int s2x = bx;
        int s2y = by;
        int s2z = bz;
        int cxc = bx;
        int cyc = by;
        int czc = bz;
        if (a1 == 0) {
            s1x += d1;
            cxc += d1;
        } else if (a1 == 1) {
            s1y += d1;
            cyc += d1;
        } else {
            s1z += d1;
            czc += d1;
        }
        if (a2 == 0) {
            s2x += d2;
            cxc += d2;
        } else if (a2 == 1) {
            s2y += d2;
            cyc += d2;
        } else {
            s2z += d2;
            czc += d2;
        }

        byte light1 = getPaddedLight(s1x, s1y, s1z);
        byte light2 = getPaddedLight(s2x, s2y, s2z);
        float shade1 = getPaddedShade(s1x, s1y, s1z);
        float shade2 = getPaddedShade(s2x, s2y, s2z);

        byte cornerLight;
        float cornerShade;
        if (!isPaddedOccluding(s1x, s1y, s1z) || !isPaddedOccluding(s2x, s2y, s2z)) {
            cornerLight = getPaddedLight(cxc, cyc, czc);
            cornerShade = getPaddedShade(cxc, cyc, czc);
        } else {
            cornerLight = light1;
            cornerShade = shade1;
        }

        // VERY IMPORTANT!!! READ AGENTS.MD! If its not in the repo, read git! Saves you
        // tokens!
        BlockState front = getPaddedBlockState(lx + stepX, ly + stepY, lz + stepZ);
        byte centerLight;
        if (faceCubic || front == null || !front.isSolidRender()) {
            centerLight = getPaddedLight(lx + stepX, ly + stepY, lz + stepZ);
        } else {
            centerLight = getPaddedLight(lx, ly, lz);
        }
        float centerShade = getPaddedShade(bx, by, bz);

        int centerBl = centerLight & 0xF;
        int centerSl = (centerLight >> 4) & 0xF;

        int bl1 = light1 & 0xF;
        int sl1 = (light1 >> 4) & 0xF;
        int bl2 = light2 & 0xF;
        int sl2 = (light2 >> 4) & 0xF;
        int blC = cornerLight & 0xF;
        int slC = (cornerLight >> 4) & 0xF;

        if (centerBl > 2 || centerSl > 2) {
            if (bl1 == 0)
                bl1 = centerBl;
            if (sl1 == 0)
                sl1 = centerSl;
            if (bl2 == 0)
                bl2 = centerBl;
            if (sl2 == 0)
                sl2 = centerSl;
            if (blC == 0)
                blC = centerBl;
            if (slC == 0)
                slC = centerSl;
        }

        int avgBl = (bl1 + bl2 + blC + centerBl + 2) >> 2;
        int avgSl = (sl1 + sl2 + slC + centerSl + 2) >> 2;
        if (emission > 0) {
            avgBl = Math.max(avgBl, Math.min(15, emission));
        }

        computedBlock = avgBl & 0xF;
        computedSky = avgSl & 0xF;
        computedAO = Math.max(0.2f, Math.min(1.0f,
                (shade1 + shade2 + cornerShade + centerShade) * 0.25f));
    }

    boolean isPaddedOccluding(int x, int y, int z) {
        int px = x + PADDED_RADIUS;
        int py = y + PADDED_RADIUS;
        int pz = z + PADDED_RADIUS;
        return snapshot.paddedOcclusion[(py * PADDED_SIZE + pz) * PADDED_SIZE + px] != 0;
    }

    float getPaddedShade(int x, int y, int z) {
        int px = x + PADDED_RADIUS;
        int py = y + PADDED_RADIUS;
        int pz = z + PADDED_RADIUS;
        if (px < 0 || px >= PADDED_SIZE || py < 0 || py >= PADDED_SIZE
                || pz < 0 || pz >= PADDED_SIZE) {
            return 1.0f;
        }
        return (snapshot.paddedShade[(py * PADDED_SIZE + pz) * PADDED_SIZE + px] & 0xFF) / 255.0f;
    }

    int clampLocal(int value) {
        return Math.max(-PADDED_RADIUS,
                Math.min(SECTION_SIZE + PADDED_RADIUS - 1, value));
    }
}
