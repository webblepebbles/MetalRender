package com.pebbles_boon.metalrender.render.far.seed;

import com.pebbles_boon.metalrender.util.MetalLogger;
import java.lang.reflect.Proxy;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.function.Predicate;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Holder;
import net.minecraft.tags.BlockTags;
import net.minecraft.util.RandomSource;
import net.minecraft.util.random.WeightedList;
import net.minecraft.util.valueproviders.ConstantInt;
import net.minecraft.util.valueproviders.IntProvider;
import net.minecraft.util.valueproviders.UniformInt;
import net.minecraft.util.valueproviders.WeightedListInt;
import net.minecraft.world.level.WorldGenLevel;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.levelgen.feature.TreeFeature;
import net.minecraft.world.level.levelgen.feature.featuresize.TwoLayersFeatureSize;
import net.minecraft.world.level.levelgen.feature.foliageplacers.AcaciaFoliagePlacer;
import net.minecraft.world.level.levelgen.feature.foliageplacers.CherryFoliagePlacer;
import net.minecraft.world.level.levelgen.feature.foliageplacers.DarkOakFoliagePlacer;
import net.minecraft.world.level.levelgen.feature.foliageplacers.FoliagePlacer;
import net.minecraft.world.level.levelgen.feature.stateproviders.BlockStateProvider;
import net.minecraft.world.level.levelgen.feature.trunkplacers.CherryTrunkPlacer;
import net.minecraft.world.level.levelgen.feature.trunkplacers.DarkOakTrunkPlacer;
import net.minecraft.world.level.levelgen.feature.trunkplacers.ForkingTrunkPlacer;
import net.minecraft.world.level.levelgen.feature.trunkplacers.TrunkPlacer;
import net.minecraft.world.level.material.Fluids;

public final class FarTreeTemplates {
    public static final int REACH = 12;
    private static final int VARIANTS = 16;
    private static final int[][] NONE = new int[0][];
    private static final Map<FarBiomeStyle.Species, int[][]> CACHE = new ConcurrentHashMap<>();

    private FarTreeTemplates() {
    }

    public static int[] pick(FarBiomeStyle.Species sp, long hash) {
        int[][] set = CACHE.computeIfAbsent(sp, FarTreeTemplates::build);
        if (set.length == 0) {
            return null;
        }
        return set[(int) ((hash >>> 40) & 0xFFFF) % set.length];
    }

    public static int dx(int e) {
        return (e & 31) - 16;
    }

    public static int dz(int e) {
        return ((e >>> 5) & 31) - 16;
    }

    public static int dy(int e) {
        return (e >>> 10) & 63;
    }

    public static boolean log(int e) {
        return (e >>> 16) != 0;
    }

    private static final Map<FarBiomeStyle.Species, net.minecraft.resources.ResourceKey<net.minecraft.world.level.levelgen.feature.Feature>> REGISTERED = Map
            .of(FarBiomeStyle.RED_POPLAR, net.minecraft.data.worldgen.features.TreeFeatures.RED_POPLAR,
                    FarBiomeStyle.ORANGE_POPLAR, net.minecraft.data.worldgen.features.TreeFeatures.ORANGE_POPLAR,
                    FarBiomeStyle.YELLOW_POPLAR, net.minecraft.data.worldgen.features.TreeFeatures.YELLOW_POPLAR,
                    FarBiomeStyle.SUPER_BIRCH, net.minecraft.data.worldgen.features.TreeFeatures.SUPER_BIRCH_BEES,
                    FarBiomeStyle.MEGA_PINE, net.minecraft.data.worldgen.features.TreeFeatures.MEGA_PINE,
                    FarBiomeStyle.MEGA_SPRUCE, net.minecraft.data.worldgen.features.TreeFeatures.MEGA_SPRUCE,
                    FarBiomeStyle.MEGA_JUNGLE, net.minecraft.data.worldgen.features.TreeFeatures.MEGA_JUNGLE_TREE,
                    FarBiomeStyle.FANCY_OAK, net.minecraft.data.worldgen.features.TreeFeatures.FANCY_OAK);

    private static volatile net.minecraft.core.HolderLookup.Provider vanilla;

    private static TreeFeature registered(FarBiomeStyle.Species sp) {
        var key = REGISTERED.get(sp);
        if (key == null) {
            return null;
        }
        if (vanilla == null) {
            synchronized (FarTreeTemplates.class) {
                if (vanilla == null) {
                    vanilla = net.minecraft.data.registries.VanillaRegistries.createWorldLookup();
                }
            }
        }
        var f = vanilla.lookupOrThrow(net.minecraft.core.registries.Registries.FEATURE).getOrThrow(key).value();
        return f instanceof TreeFeature tf ? tf : null;
    }

    private static TreeFeature feature(FarBiomeStyle.Species sp) {
        if (REGISTERED.containsKey(sp)) {
            return registered(sp);
        }
        TrunkPlacer trunk;
        FoliagePlacer foliage;
        if (sp == FarBiomeStyle.ACACIA) {
            trunk = new ForkingTrunkPlacer(5, 2, 2);
            foliage = new AcaciaFoliagePlacer(ConstantInt.of(2), ConstantInt.of(0));
        } else if (sp == FarBiomeStyle.CHERRY) {
            IntProvider branches = new WeightedListInt(WeightedList.<IntProvider>builder().add(ConstantInt.of(1), 1)
                    .add(ConstantInt.of(2), 1).add(ConstantInt.of(3), 1).build());
            trunk = new CherryTrunkPlacer(7, 1, 0, branches, UniformInt.of(2, 4), UniformInt.of(-4, -3),
                    UniformInt.of(-1, 0));
            foliage = new CherryFoliagePlacer(ConstantInt.of(4), ConstantInt.of(0), ConstantInt.of(5), 0.25f, 0.5f,
                    0.16666667f, 0.33333334f);
        } else if (sp == FarBiomeStyle.PALE_OAK || sp == FarBiomeStyle.DARK_OAK) {
            trunk = new DarkOakTrunkPlacer(6, 2, 1);
            foliage = new DarkOakFoliagePlacer(ConstantInt.of(0), ConstantInt.of(0));
        } else {
            return null;
        }
        return new TreeFeature.Builder(BlockStateProvider.of(sp.log()), trunk, BlockStateProvider.of(sp.leaves()),
                foliage, new TwoLayersFeatureSize(1, 0, 1), Holder.direct(BlockStateProvider.of(Blocks.DIRT)))
                .build();
    }

    private static WorldGenLevel emptyLevel() {
        BlockState air = Blocks.AIR.defaultBlockState();
        return (WorldGenLevel) Proxy.newProxyInstance(FarTreeTemplates.class.getClassLoader(),
                new Class<?>[] { WorldGenLevel.class }, (proxy, m, args) -> {
                    switch (m.getName()) {
                        case "isStateAtPosition":
                            return ((Predicate<Object>) args[1]).test(air);
                        case "isFluidAtPosition":
                            return ((Predicate<Object>) args[1]).test(Fluids.EMPTY.defaultFluidState());
                        case "getBlockState":
                            return air;
                        case "getFluidState":
                            return Fluids.EMPTY.defaultFluidState();
                        case "ensureCanWrite":
                            return true;
                        case "hashCode":
                            return System.identityHashCode(proxy);
                        case "equals":
                            return proxy == args[0];
                        case "toString":
                            return "FarTreeLevel";
                        case "getMinY":
                            return -64;
                        case "getHeight":
                            return 384;
                        default:
                            break;
                    }
                    Class<?> r = m.getReturnType();
                    if (r == boolean.class) {
                        return false;
                    }
                    if (r == int.class) {
                        return 0;
                    }
                    if (r == long.class) {
                        return 0L;
                    }
                    if (r == float.class) {
                        return 0f;
                    }
                    if (r == double.class) {
                        return 0d;
                    }
                    return null;
                });
    }

    private static int[][] build(FarBiomeStyle.Species sp) {
        try {
            TreeFeature tf = feature(sp);
            if (tf == null) {
                return NONE;
            }
            WorldGenLevel level = emptyLevel();
            Block logBlock = sp.log().getBlock();
            int[][] out = new int[VARIANTS][];
            for (int v = 0; v < VARIANTS; v++) {
                RandomSource r = RandomSource.create(0x5EEDL * 31 + v * 7919L + logBlock.hashCode());
                Map<BlockPos, Boolean> blocks = new HashMap<>();
                Set<BlockPos> leaves = new HashSet<>();
                int height = tf.trunkPlacer().getTreeHeight(r);
                int foliageHeight = tf.foliagePlacer().foliageHeight(r, height, tf);
                int radius = tf.foliagePlacer().foliageRadius(r, height - foliageHeight);
                List<FoliagePlacer.FoliageAttachment> att = tf.trunkPlacer().placeTrunk(level, (p, s) -> {
                    if (s.is(BlockTags.LOGS)) {
                        blocks.put(p.immutable(), true);
                    }
                }, r, height, BlockPos.ZERO, tf);
                FoliagePlacer.FoliageSetter setter = new FoliagePlacer.FoliageSetter() {
                    @Override
                    public void set(BlockPos p, BlockState s) {
                        BlockPos k = p.immutable();
                        leaves.add(k);
                        blocks.putIfAbsent(k, false);
                    }

                    @Override
                    public boolean isSet(BlockPos p) {
                        return leaves.contains(p);
                    }
                };
                for (FoliagePlacer.FoliageAttachment a : att) {
                    tf.foliagePlacer().createFoliage(level, setter, r, tf, height, a, foliageHeight, radius);
                }
                int[] t = new int[blocks.size()];
                int n = 0;
                for (Map.Entry<BlockPos, Boolean> e : blocks.entrySet()) {
                    BlockPos p = e.getKey();
                    if (p.getY() < 0 || p.getY() > 63 || Math.abs(p.getX()) > REACH || Math.abs(p.getZ()) > REACH) {
                        continue;
                    }
                    t[n++] = (p.getX() + 16) | ((p.getZ() + 16) << 5) | (p.getY() << 10) | (e.getValue() ? 1 << 16 : 0);
                }
                out[v] = java.util.Arrays.copyOf(t, n);
            }
            return out;
        } catch (Throwable t) {
            MetalLogger.warn("far tree templates for %s failed: %s", sp.log(), t.toString());
            return NONE;
        }
    }
}
