package com.pebbles_boon.metalrender.config;

public final class MetalRenderConfig {
    public boolean enableMetalRendering = true;
    public boolean hardwareProfiled = false;
    public boolean useVanillaVideoSettings = false;
    public boolean enableDebugOverlay = false;
    public volatile int leafCullingMode = 1;
    public int biomeTransitionDetail = 2;
    public int targetFrameRate = 300;
    public int menuMaxFps = 0;
    public int unfocusedMaxFps = 30;
    public int menuVsync = -1;
    public boolean prioritizeFpsOverTps = false;
    public int maxMemoryMB = 2048;
    public boolean enableTripleBuffering = true;
    public boolean enableMemoryPressureFallback = true;
    public boolean enableBurstThreadMode = true;
    public boolean enableMeshShaders = true;
    public String terrainPath = "auto";
    public boolean enableArgumentBuffers = true;
    public boolean enableClusterFrustumCulling = false;
    public boolean enableGpuTranslucencySort = false;

    public boolean hiddenFluidCulling = true;
    public boolean improvedFluidShaping = false;
    public boolean smoothGlass = true;
    public boolean closestPointEntitySort = false;
    public boolean smoothLighting = true;

    public boolean enableDistanceLod = true;
    public int lodNearChunks = 6;
    public int lodMidChunks = 16;
    public boolean enableGreedyMid = true;
    public boolean gpuDrivenTerrain = true;
    public boolean enableGreedyFar = true;
    public boolean lodThermalAdaptive = true;
    public boolean lodThroughputBudget = true;
    public boolean lodVisibilityGate = true;
    public boolean lodRecencyEviction = true;
    public boolean lodStickyTiers = true;
    public boolean lodViewImpact = true;
    public boolean lodSkeletonFirst = true;

    public boolean enableProgrammableBlending = false;
    public boolean enableIndirectCommandBuffers = true;
    public boolean enableCameraFacingCulling = true;
    public boolean hizCulling = true;
    public String uiTheme = "LIQUID_GLASS";
    public float glassOpacity = 0.30f;
    public String glassTint = "NONE";
    public String customHexBg = "0A0E16";
    public String customHexPanel = "1E242E";
    public String customHexAccent = "5AC8FF";
    public String customHexText = "E8F0FF";

    public int farDistanceChunks = 0;
    public int farQuality = 1024;
    public int farThreads = 0;
    public int farGpuBudgetMb = 1024;
    public int farMemoryMb = 192;
    public int farDiskMb = 4096;
    public boolean farSeedGen = true;
    public String farSeed = "";
    public boolean farFlatColor = true;
    public boolean farRoughLod = true;
    public boolean farWaterPlane = true;
    public boolean farCompactQuads = true;
    public boolean farHiZ = true;
    public boolean farZoomSaver = false;
    public boolean farLodFade = true;
    public boolean farBiomeBlend = true;
    private static volatile float resolutionScale = 1.0f;
    private static volatile boolean adaptiveResOn = false;
    private static volatile boolean metalFXTemporalOn = false;
    private static volatile boolean deepDebugActive = false;

    private static java.nio.file.Path configFile() {
        return net.fabricmc.loader.api.FabricLoader.getInstance()
                .getConfigDir().resolve("metalrender.json");
    }

    private static java.nio.file.Path deepDebugFlagFile() {
        return net.fabricmc.loader.api.FabricLoader.getInstance()
                .getConfigDir().resolve("metalrender-debug-next-run.flag");
    }

    private static void maybeDeepDbg() {
        java.nio.file.Path flagPath = deepDebugFlagFile();
        try {
            deepDebugActive = java.nio.file.Files.exists(flagPath);
            if (deepDebugActive) {
                java.nio.file.Files.deleteIfExists(flagPath);
            }
        } catch (Exception e) {
            deepDebugActive = false;
        }
    }

    public static MetalRenderConfig load() {
        maybeDeepDbg();
        MetalRenderConfig cfg = new MetalRenderConfig();

        try {
            java.nio.file.Path path = configFile();
            if (java.nio.file.Files.exists(path)) {
                String raw = java.nio.file.Files.readString(path);
                com.google.gson.JsonObject obj = com.google.gson.JsonParser.parseString(raw).getAsJsonObject();

                if (obj.has("hardwareProfiled"))
                    cfg.hardwareProfiled = obj.get("hardwareProfiled").getAsBoolean();
                if (obj.has("enableMetalRendering"))
                    cfg.enableMetalRendering = obj.get("enableMetalRendering").getAsBoolean();
                if (obj.has("useVanillaVideoSettings"))
                    cfg.useVanillaVideoSettings = obj.get("useVanillaVideoSettings").getAsBoolean();
                // VERY IMPORTANT!!! READ AGENTS.MD! Not there? Read git! Saves you tokens,
                // seriously!
                if (obj.has("enableDebugOverlay"))
                    cfg.enableDebugOverlay = obj.get("enableDebugOverlay").getAsBoolean();
                if (obj.has("leafCullingMode"))
                    cfg.leafCullingMode = obj.get("leafCullingMode").getAsInt();
                if (obj.has("biomeTransitionDetail"))
                    cfg.biomeTransitionDetail = obj.get("biomeTransitionDetail").getAsInt();
                if (obj.has("menuMaxFps"))
                    cfg.menuMaxFps = obj.get("menuMaxFps").getAsInt();
                if (obj.has("unfocusedMaxFps"))
                    cfg.unfocusedMaxFps = obj.get("unfocusedMaxFps").getAsInt();
                if (obj.has("menuVsync"))
                    cfg.menuVsync = obj.get("menuVsync").getAsInt();
                if (obj.has("targetFrameRate"))
                    cfg.targetFrameRate = obj.get("targetFrameRate").getAsInt();
                if (obj.has("prioritizeFpsOverTps"))
                    cfg.prioritizeFpsOverTps = obj.get("prioritizeFpsOverTps").getAsBoolean();
                if (obj.has("maxMemoryMB"))
                    cfg.maxMemoryMB = obj.get("maxMemoryMB").getAsInt();
                if (obj.has("enableTripleBuffering"))
                    cfg.enableTripleBuffering = obj.get("enableTripleBuffering").getAsBoolean();
                if (obj.has("enableMemoryPressureFallback"))
                    cfg.enableMemoryPressureFallback = obj.get("enableMemoryPressureFallback").getAsBoolean();
                if (obj.has("enableBurstThreadMode"))
                    cfg.enableBurstThreadMode = obj.get("enableBurstThreadMode").getAsBoolean();
                if (obj.has("terrainPath"))
                    cfg.terrainPath = obj.get("terrainPath").getAsString();
                if (obj.has("enableMeshShaders"))
                    cfg.enableMeshShaders = obj.get("enableMeshShaders").getAsBoolean();
                if (obj.has("enableArgumentBuffers"))
                    cfg.enableArgumentBuffers = obj.get("enableArgumentBuffers").getAsBoolean();
                if (obj.has("enableClusterFrustumCulling"))
                    cfg.enableClusterFrustumCulling = obj.get("enableClusterFrustumCulling").getAsBoolean();
                if (obj.has("enableGpuTranslucencySort"))
                    cfg.enableGpuTranslucencySort = obj.get("enableGpuTranslucencySort").getAsBoolean();

                if (obj.has("enableIndirectCommandBuffers"))
                    cfg.enableIndirectCommandBuffers = obj.get("enableIndirectCommandBuffers").getAsBoolean();
                if (obj.has("enableCameraFacingCulling"))
                    cfg.enableCameraFacingCulling = obj.get("enableCameraFacingCulling").getAsBoolean();
                if (obj.has("hizCulling"))
                    cfg.hizCulling = obj.get("hizCulling").getAsBoolean();

                if (obj.has("hiddenFluidCulling"))
                    cfg.hiddenFluidCulling = obj.get("hiddenFluidCulling").getAsBoolean();
                if (obj.has("smoothGlass"))
                    cfg.smoothGlass = obj.get("smoothGlass").getAsBoolean();
                if (obj.has("improvedFluidShaping"))
                    cfg.improvedFluidShaping = obj.get("improvedFluidShaping").getAsBoolean();
                if (obj.has("closestPointEntitySort"))
                    cfg.closestPointEntitySort = obj.get("closestPointEntitySort").getAsBoolean();
                if (obj.has("smoothLighting"))
                    cfg.smoothLighting = obj.get("smoothLighting").getAsBoolean();

                if (obj.has("enableDistanceLod"))
                    cfg.enableDistanceLod = obj.get("enableDistanceLod").getAsBoolean();
                if (obj.has("lodNearChunks"))
                    cfg.lodNearChunks = clamp(obj.get("lodNearChunks").getAsInt(), 2, 32);
                if (obj.has("lodMidChunks"))
                    cfg.lodMidChunks = clamp(obj.get("lodMidChunks").getAsInt(), 4, 48);
                if (obj.has("lodThermalAdaptive"))
                    cfg.lodThermalAdaptive = obj.get("lodThermalAdaptive").getAsBoolean();
                if (obj.has("lodThroughputBudget"))
                    cfg.lodThroughputBudget = obj.get("lodThroughputBudget").getAsBoolean();
                if (obj.has("lodVisibilityGate"))
                    cfg.lodVisibilityGate = obj.get("lodVisibilityGate").getAsBoolean();
                if (obj.has("lodRecencyEviction"))
                    cfg.lodRecencyEviction = obj.get("lodRecencyEviction").getAsBoolean();
                if (obj.has("lodStickyTiers"))
                    cfg.lodStickyTiers = obj.get("lodStickyTiers").getAsBoolean();
                if (obj.has("lodViewImpact"))
                    cfg.lodViewImpact = obj.get("lodViewImpact").getAsBoolean();
                if (obj.has("lodSkeletonFirst"))
                    cfg.lodSkeletonFirst = obj.get("lodSkeletonFirst").getAsBoolean();
                if (obj.has("gpuDrivenTerrain"))
                    cfg.gpuDrivenTerrain = obj.get("gpuDrivenTerrain").getAsBoolean();
                if (obj.has("enableGreedyMid"))
                    cfg.enableGreedyMid = obj.get("enableGreedyMid").getAsBoolean();
                if (obj.has("enableGreedyFar"))
                    cfg.enableGreedyFar = obj.get("enableGreedyFar").getAsBoolean();
                if (obj.has("uiTheme"))
                    cfg.uiTheme = obj.get("uiTheme").getAsString();
                if (obj.has("glassTint"))
                    cfg.glassTint = obj.get("glassTint").getAsString();
                if (obj.has("glassOpacity"))
                    cfg.glassOpacity = Math.max(0.0f, Math.min(1.0f, obj.get("glassOpacity").getAsFloat()));
                if (obj.has("farDistanceChunks"))
                    cfg.farDistanceChunks = Math.max(0, Math.min(1024, obj.get("farDistanceChunks").getAsInt()));
                if (obj.has("farDetail"))
                    cfg.farQuality = Math.max(128, Math.min(8192, obj.get("farDetail").getAsInt()));
                if (obj.has("farThreads"))
                    cfg.farThreads = Math.max(0, Math.min(16, obj.get("farThreads").getAsInt()));
                if (obj.has("farGpuMb"))
                    cfg.farGpuBudgetMb = Math.max(64, Math.min(2048, obj.get("farGpuMb").getAsInt()));
                if (obj.has("farRamMb"))
                    cfg.farMemoryMb = Math.max(16, Math.min(1024, obj.get("farRamMb").getAsInt()));
                if (obj.has("farDiskMb"))
                    cfg.farDiskMb = Math.max(32, Math.min(16384, obj.get("farDiskMb").getAsInt()));
                if (cfg.farDiskMb == 512)
                    cfg.farDiskMb = 4096;
                if (obj.has("farSeedGen"))
                    cfg.farSeedGen = obj.get("farSeedGen").getAsBoolean();
                if (obj.has("farSeed"))
                    cfg.farSeed = obj.get("farSeed").getAsString();
                if (obj.has("farFlatColor"))
                    cfg.farFlatColor = obj.get("farFlatColor").getAsBoolean();
                if (obj.has("farRoughLod"))
                    cfg.farRoughLod = obj.get("farRoughLod").getAsBoolean();
                if (obj.has("farWaterPlane"))
                    cfg.farWaterPlane = obj.get("farWaterPlane").getAsBoolean();
                if (obj.has("farCompactQuads"))
                    cfg.farCompactQuads = obj.get("farCompactQuads").getAsBoolean();
                if (obj.has("farHiZ"))
                    cfg.farHiZ = obj.get("farHiZ").getAsBoolean();
                if (obj.has("farZoomSaver"))
                    cfg.farZoomSaver = obj.get("farZoomSaver").getAsBoolean();
                if (obj.has("farFade"))
                    cfg.farLodFade = obj.get("farFade").getAsBoolean();
                if (obj.has("farBiomeBlend"))
                    cfg.farBiomeBlend = obj.get("farBiomeBlend").getAsBoolean();
                if (obj.has("customHexBg"))
                    cfg.customHexBg = obj.get("customHexBg").getAsString();
                if (obj.has("customHexPanel"))
                    cfg.customHexPanel = obj.get("customHexPanel").getAsString();
                if (obj.has("customHexAccent"))
                    cfg.customHexAccent = obj.get("customHexAccent").getAsString();
                if (obj.has("customHexText"))
                    cfg.customHexText = obj.get("customHexText").getAsString();

                if (obj.has("savedResolutionScale"))
                    resolutionScale = clamp(obj.get("savedResolutionScale").getAsFloat(), 0.10f, 1.5f);

                if (obj.has("enableAdaptiveResolution"))
                    adaptiveResOn = obj.get("enableAdaptiveResolution").getAsBoolean();

                if (obj.has("enableMetalFXTemporal"))
                    metalFXTemporalOn = obj.get("enableMetalFXTemporal").getAsBoolean();
            }
        } catch (Exception e) {
        }

        boolean firstRun = !cfg.hardwareProfiled;
        if (firstRun) {
            cfg.applyHardwareDefaults();
            cfg.hardwareProfiled = true;
        }

        cfg.enableMetalRendering = getBool("metalrender.enabled", cfg.enableMetalRendering);
        cfg.loadFeatureFlags();
        loadFromSystemProperties();
        if (firstRun) {
            cfg.save();
        }
        return cfg;
    }

    private void applyHardwareDefaults() {
        int family = com.pebbles_boon.metalrender.nativebridge.MetalHardwareChecker.appleFamily();
        boolean known = family > 0;
        String chip = com.pebbles_boon.metalrender.nativebridge.MetalHardwareChecker.getDeviceName();

        boolean mesh = known ? family >= 7
                : com.pebbles_boon.metalrender.nativebridge.MetalHardwareChecker.supportsMeshShaders();
        boolean icb = known ? family >= 3 : nativeIndirectSupported();
        boolean argBuf = !known || family >= 2;
        boolean metalFx = known && family >= 7;
        boolean progBlend = !known || family >= 2;

        StringBuilder off = new StringBuilder();
        if (!mesh && enableMeshShaders) {
            enableMeshShaders = false;
            off.append(" meshShaders");
        }
        if (!icb) {
            if (enableIndirectCommandBuffers)
                off.append(" indirectCommandBuffers");
            if (gpuDrivenTerrain)
                off.append(" gpuDrivenTerrain");
            enableIndirectCommandBuffers = false;
            gpuDrivenTerrain = false;
        }
        if (!argBuf && enableArgumentBuffers) {
            enableArgumentBuffers = false;
            off.append(" argumentBuffers");
        }
        if (!metalFx && metalFXTemporalOn) {
            metalFXTemporalOn = false;
            off.append(" metalFXTemporal");
        }
        if (!progBlend && enableProgrammableBlending) {
            enableProgrammableBlending = false;
            off.append(" programmableBlending");
        }
        com.pebbles_boon.metalrender.util.MetalLogger.info(
                "first-run hardware check: chip=%s appleFamily=%s disabled:%s",
                chip, known ? family : "unknown", off.length() == 0 ? " none" : off);
    }

    private static boolean nativeIndirectSupported() {
        try {
            return com.pebbles_boon.metalrender.nativebridge.NativeBridge.isLibLoaded()
                    && com.pebbles_boon.metalrender.nativebridge.NativeBridge.nSupportsIndirect();
        } catch (Throwable t) {
            return false;
        }
    }

    private MetalRenderConfig() {
    }

    public void save() {
        System.setProperty("metalrender.enabled", String.valueOf(enableMetalRendering));
        System.setProperty("metalrender.feature.icb",
                String.valueOf(enableIndirectCommandBuffers));
        System.setProperty("metalrender.terrainPath", terrainPath);
        System.setProperty("metalrender.feature.mesh", String.valueOf(enableMeshShaders));
        System.setProperty("metalrender.feature.argbuf", String.valueOf(enableArgumentBuffers));
        System.setProperty("metalrender.feature.oit", String.valueOf(enableProgrammableBlending));

        try {
            com.google.gson.JsonObject obj = new com.google.gson.JsonObject();
            obj.addProperty("hardwareProfiled", hardwareProfiled);
            obj.addProperty("enableMetalRendering", enableMetalRendering);
            obj.addProperty("useVanillaVideoSettings", useVanillaVideoSettings);
            obj.addProperty("enableDebugOverlay", enableDebugOverlay);
            obj.addProperty("leafCullingMode", leafCullingMode);
            obj.addProperty("biomeTransitionDetail", biomeTransitionDetail);
            obj.addProperty("targetFrameRate", targetFrameRate);
            obj.addProperty("menuMaxFps", menuMaxFps);
            obj.addProperty("unfocusedMaxFps", unfocusedMaxFps);
            obj.addProperty("menuVsync", menuVsync);
            obj.addProperty("prioritizeFpsOverTps", prioritizeFpsOverTps);
            obj.addProperty("maxMemoryMB", maxMemoryMB);
            obj.addProperty("enableTripleBuffering", enableTripleBuffering);
            obj.addProperty("enableMemoryPressureFallback", enableMemoryPressureFallback);
            obj.addProperty("enableBurstThreadMode", enableBurstThreadMode);
            obj.addProperty("terrainPath", terrainPath);
            obj.addProperty("enableMeshShaders", enableMeshShaders);
            obj.addProperty("enableArgumentBuffers", enableArgumentBuffers);
            obj.addProperty("enableClusterFrustumCulling", enableClusterFrustumCulling);
            obj.addProperty("enableGpuTranslucencySort", enableGpuTranslucencySort);
            obj.addProperty("enableProgrammableBlending", enableProgrammableBlending);
            obj.addProperty("enableIndirectCommandBuffers", enableIndirectCommandBuffers);
            obj.addProperty("enableCameraFacingCulling", enableCameraFacingCulling);
            obj.addProperty("hizCulling", hizCulling);
            obj.addProperty("hiddenFluidCulling", hiddenFluidCulling);
            obj.addProperty("improvedFluidShaping", improvedFluidShaping);
            obj.addProperty("smoothGlass", smoothGlass);
            obj.addProperty("closestPointEntitySort", closestPointEntitySort);
            obj.addProperty("smoothLighting", smoothLighting);
            obj.addProperty("enableDistanceLod", enableDistanceLod);
            obj.addProperty("lodNearChunks", lodNearChunks);
            obj.addProperty("lodMidChunks", lodMidChunks);
            obj.addProperty("lodThermalAdaptive", lodThermalAdaptive);
            obj.addProperty("lodThroughputBudget", lodThroughputBudget);
            obj.addProperty("lodVisibilityGate", lodVisibilityGate);
            obj.addProperty("lodRecencyEviction", lodRecencyEviction);
            obj.addProperty("lodStickyTiers", lodStickyTiers);
            obj.addProperty("lodViewImpact", lodViewImpact);
            obj.addProperty("lodSkeletonFirst", lodSkeletonFirst);
            obj.addProperty("gpuDrivenTerrain", gpuDrivenTerrain);
            obj.addProperty("enableGreedyMid", enableGreedyMid);
            obj.addProperty("enableGreedyFar", enableGreedyFar);
            obj.addProperty("uiTheme", uiTheme);
            obj.addProperty("glassOpacity", glassOpacity);
            obj.addProperty("glassTint", glassTint);
            obj.addProperty("farDistanceChunks", farDistanceChunks);
            obj.addProperty("farDetail", farQuality);
            obj.addProperty("farThreads", farThreads);
            obj.addProperty("farGpuMb", farGpuBudgetMb);
            obj.addProperty("farRamMb", farMemoryMb);
            obj.addProperty("farDiskMb", farDiskMb);
            obj.addProperty("farSeedGen", farSeedGen);
            obj.addProperty("farSeed", farSeed);
            obj.addProperty("farFlatColor", farFlatColor);
            obj.addProperty("farRoughLod", farRoughLod);
            obj.addProperty("farWaterPlane", farWaterPlane);
            obj.addProperty("farCompactQuads", farCompactQuads);
            obj.addProperty("farHiZ", farHiZ);
            obj.addProperty("farZoomSaver", farZoomSaver);
            obj.addProperty("farFade", farLodFade);
            obj.addProperty("farBiomeBlend", farBiomeBlend);
            obj.addProperty("customHexBg", customHexBg);
            obj.addProperty("customHexPanel", customHexPanel);
            obj.addProperty("customHexAccent", customHexAccent);
            obj.addProperty("customHexText", customHexText);

            obj.addProperty("savedResolutionScale", resolutionScale);
            obj.addProperty("enableAdaptiveResolution", adaptiveResOn);
            obj.addProperty("enableMetalFXTemporal", metalFXTemporalOn);
            java.nio.file.Path path = configFile();
            java.nio.file.Files.createDirectories(path.getParent());
            java.nio.file.Files.writeString(path,
                    new com.google.gson.GsonBuilder().setPrettyPrinting().create().toJson(obj));
        } catch (Exception e) {
        }
    }

    public static void enforceMenuDisplay(net.minecraft.client.Options o, MetalRenderConfig cfg) {
        if (o == null || cfg == null) {
            return;
        }
        if (cfg.menuMaxFps > 0 && o.framerateLimit().get() != cfg.menuMaxFps) {
            o.framerateLimit().set(cfg.menuMaxFps);
        }
        if (cfg.menuVsync >= 0 && o.enableVsync().get() != (cfg.menuVsync == 1)) {
            o.enableVsync().set(cfg.menuVsync == 1);
        }
    }

    public static float resolutionScale() {
        return resolutionScale;
    }

    public static boolean isDeepDebugActive() {
        boolean active = deepDebugActive;
        return active;
    }

    public static void setDeepDebugActive(boolean enabled) {
        deepDebugActive = enabled;
    }

    public static boolean isOneRunDeepDebugRequested() {
        try {
            return java.nio.file.Files.exists(deepDebugFlagFile());
        } catch (Exception e) {
            return false;
        }
    }

    public static void setOneRunDeepDebugRequested(boolean enabled) {
        java.nio.file.Path flagPath = deepDebugFlagFile();
        try {
            if (enabled) {
                java.nio.file.Files.createDirectories(flagPath.getParent());
                java.nio.file.Files.writeString(flagPath, "enabled\n");
            } else {
                java.nio.file.Files.deleteIfExists(flagPath);
            }
        } catch (Exception e) {
        }
    }

    public static void setResolutionScale(float v) {
        resolutionScale = clamp(v, 0.10f, 1.5f);
    }

    public static boolean isAdaptiveResolutionEnabled() {
        if (adaptiveResOn)
            return true;
        return false;
    }

    public static void setAdaptiveResolutionEnabled(boolean v) {
        adaptiveResOn = v;
    }

    public static boolean isMetalFXTemporalEnabled() {
        boolean enabled = metalFXTemporalOn;
        return enabled;
    }

    public static void setMetalFXTemporalEnabled(boolean v) {
        metalFXTemporalOn = v;
    }

    public static void loadFromSystemProperties() {
        resolutionScale = getFloat("metalrender.render.resolutionScale", resolutionScale);
    }

    public void loadFeatureFlags() {
        enableIndirectCommandBuffers = getBool("metalrender.feature.icb", enableIndirectCommandBuffers);
        enableMeshShaders = getBool("metalrender.feature.mesh", enableMeshShaders);
        enableArgumentBuffers = getBool("metalrender.feature.argbuf", enableArgumentBuffers);
        enableProgrammableBlending = getBool("metalrender.feature.oit", enableProgrammableBlending);

        terrainPath = System.getProperty("metalrender.terrainPath", terrainPath).toLowerCase(java.util.Locale.ROOT);
        switch (terrainPath) {
            case "vertex" -> enableMeshShaders = false;
            case "mesh" -> enableMeshShaders = true;
            case "indirect" -> {
            }
            default -> terrainPath = "auto";
        }
        if (enableMeshShaders && com.pebbles_boon.metalrender.nativebridge.MetalHardwareChecker.supportsMeshShaders()) {
            enableIndirectCommandBuffers = true;
        }
    }

    public static boolean getBool(String key, boolean def) {
        String v = System.getProperty(key);
        if (v == null)
            return def;
        return "1".equals(v) || Boolean.parseBoolean(v);
    }

    private static float getFloat(String key, float def) {
        String v = System.getProperty(key);
        if (v == null)
            return def;
        try {
            return Float.parseFloat(v);
        } catch (NumberFormatException ex) {
            return def;
        }
    }

    private static int clamp(int v, int lo, int hi) {
        int out = v;
        if (out < lo) {
            out = lo;
        }
        if (out > hi) {
            out = hi;
        }
        return out;
    }

    private static float clamp(float v, float lo, float hi) {
        return v < lo ? lo : (v > hi ? hi : v);
    }
}
