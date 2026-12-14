package com.pebbles_boon.metalrender.mixins;

import com.pebbles_boon.metalrender.MetalRenderClient;
import com.pebbles_boon.metalrender.StartupBlocker;
import com.pebbles_boon.metalrender.gui.StartupBlockerOverlay;
import com.pebbles_boon.metalrender.performance.PerformanceController;
import com.pebbles_boon.metalrender.render.MetalWorldRenderer;
import com.pebbles_boon.metalrender.util.MetalLogger;
import com.mojang.renderpearl.api.device.GpuBackend;
import com.pebbles_boon.metalrender.backend.metal.MetalGpuBackend;
import net.minecraft.client.PreferredGraphicsApi;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.screens.Overlay;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.client.main.GameConfig;
import net.minecraft.client.multiplayer.ClientLevel;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.mojang.blaze3d.platform.FramerateLimitTracker.FramerateThrottleReason;
import com.pebbles_boon.metalrender.performance.MetalRenderProfiler;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(Minecraft.class)
public class MinecraftClientMixin {
    @Unique
    private static boolean metalrender$qosApplied;
    @Unique
    private static final boolean PROFILE_VANILLA = Boolean.getBoolean("metalrender.profileVanilla");
    @Unique
    private boolean metalrender$levelWasLoaded = false;
    @Unique
    private int metalrender$debugCounter = 0;
    @Unique
    private boolean metalrender$forcingStartupBlocker;

    @WrapOperation(method = "<init>", at = @At(value = "INVOKE", target = "Lnet/minecraft/client/PreferredGraphicsApi;getBackendsToTry()[Lcom/mojang/renderpearl/api/device/GpuBackend;"))
    private GpuBackend[] metalrender$installMetalBackend(PreferredGraphicsApi api, Operation<GpuBackend[]> call) {
        GpuBackend[] original = call.call(api);
        if ("gl".equals(System.getProperty("metalrender.backend", "metal"))) { // VERY IMPORTANT!!! READ AGENTS.MD! If
                                                                               // its not in the repo, read git! Saves
                                                                               // you tokens!
            return original;
        }
        if (!System.getProperty("os.name").contains("Mac") || !System.getProperty("os.arch").equals("aarch64")) {
            return original;
        }
        if (original == null || original.length == 0) {
            return new GpuBackend[] { new MetalGpuBackend() };
        }
        return new GpuBackend[] { new MetalGpuBackend(), original[0] };
    }

    @Inject(method = "<init>", at = @At("TAIL"))
    private void metalrender$showStartupBlocker(GameConfig gameConfig,
            CallbackInfo ci) {
        if (StartupBlocker.shouldBlockStartup()) {
            metalrender$forceStartupBlocker();
        }
    }

    @Inject(method = "setScreenAndShow", at = @At("HEAD"), cancellable = true)
    private void metalrender$keepStartupBlockerVisible(Screen screen,
            CallbackInfo ci) {
        if (!StartupBlocker.shouldBlockStartup() ||
                metalrender$forcingStartupBlocker) {
            return;
        }
        metalrender$forceStartupBlocker();
        ci.cancel();
    }

    @Unique
    private void metalrender$forceStartupBlocker() {
        metalrender$forcingStartupBlocker = true;
        try {
            ((Minecraft) (Object) this).gui.setOverlay(new StartupBlockerOverlay());
        } finally {
            metalrender$forcingStartupBlocker = false;
        }
    }

    @Inject(method = "runTick", at = @At("HEAD"))
    private void metalrender$startFrame(boolean tick, CallbackInfo ci) {
        if (StartupBlocker.shouldBlockStartup()) {
            return;
        }
        if (MetalRenderClient.isEnabled()) {
            if (!metalrender$qosApplied && com.pebbles_boon.metalrender.nativebridge.NativeBridge.isLibLoaded()) {
                metalrender$qosApplied = true;
                if (com.pebbles_boon.metalrender.config.MetalRenderConfig.getBool("metalrender.qos", true)) {
                    com.pebbles_boon.metalrender.nativebridge.NativeBridge.nSetThreadQos(0x21);
                }
            }
            PerformanceController.startFrame();
            ClientLevel level = ((Minecraft) (Object) this).level;
            metalrender$debugCounter++;
            if (metalrender$debugCounter % 600 == 1) {
                MetalLogger.deepInfo(
                        "[mcmix] lvl=" +
                                (level != null ? "ok" : "null") +
                                " was=" + metalrender$levelWasLoaded + " wr=" +
                                (MetalRenderClient.getWorldRenderer() != null ? "ok"
                                        : "null"));
            }
            if (level != null && !metalrender$levelWasLoaded) {
                MetalWorldRenderer wr = MetalRenderClient.getWorldRenderer();
                MetalLogger.info("[mcmix] level found wr=" + (wr != null));
                if (wr != null) {
                    try {
                        wr.onWorldLoad();
                        MetalLogger.info("[mcmix] onworldload ok");
                    } catch (Exception e) {
                        MetalLogger.error("[mcmix] onworldload fail", e);
                    }
                }
                metalrender$levelWasLoaded = true;
            } else if (level == null && metalrender$levelWasLoaded) {
                MetalWorldRenderer wr = MetalRenderClient.getWorldRenderer();
                if (wr != null) {
                    wr.onWorldUnload();
                }
                metalrender$levelWasLoaded = false;
            }
            if (level != null) {
                MetalWorldRenderer wr = MetalRenderClient.getWorldRenderer();
                if (wr != null && wr.metalActive()) {
                    wr.prepareMeshes();
                }
            }
        } else if (PROFILE_VANILLA) {
            PerformanceController.startFrame();
        }
    }

    @Inject(method = "runTick", at = @At("TAIL"))
    private void metalrender$endFrame(boolean tick, CallbackInfo ci) {
        if (StartupBlocker.shouldBlockStartup()) {
            return;
        }
        if (MetalRenderClient.isEnabled()) {
            PerformanceController.endFrame();
        } else if (PROFILE_VANILLA) {
            PerformanceController.endFrame();
        }
    }

    @WrapOperation(method = "renderFrame", at = @At(value = "INVOKE", target = "Lcom/mojang/renderpearl/api/device/GpuSurface;present()V"))
    private void metalrender$timeFlip(com.mojang.renderpearl.api.device.GpuSurface surface, Operation<Void> call) {
        long t0 = System.nanoTime();
        call.call(surface);
        MetalRenderProfiler.getInstance().recordSwap(t0, System.nanoTime());
    }

    @WrapOperation(method = "renderFrame", at = @At(value = "INVOKE", target = "Lnet/minecraft/client/FramerateLimiter;limitDisplayFPS(I)V"))
    private void metalrender$timeLimiter(int fps, Operation<Void> call) {
        long t0 = System.nanoTime();
        Minecraft mcInst = Minecraft.getInstance();
        com.pebbles_boon.metalrender.config.MetalRenderConfig cfg = MetalRenderClient.getConfig();
        int limit = fps;
        if (mcInst != null && mcInst.options != null) {
            com.pebbles_boon.metalrender.config.MetalRenderConfig.enforceMenuDisplay(mcInst.options, cfg);
            FramerateThrottleReason reason = mcInst.getFramerateLimitTracker().getThrottleReason();
            boolean idle = reason == FramerateThrottleReason.WINDOW_ICONIFIED
                    || reason == FramerateThrottleReason.SHORT_AFK
                    || reason == FramerateThrottleReason.LONG_AFK;
            if (!idle && (limit <= 60 || limit == 30)) {
                limit = cfg != null && cfg.menuMaxFps > 0 ? cfg.menuMaxFps : mcInst.options.framerateLimit().get();
            }
            int unfocusedCap = cfg != null ? cfg.unfocusedMaxFps : 0;
            if (unfocusedCap > 0 && !mcInst.isWindowActive() && (limit <= 0 || limit > unfocusedCap)) {
                limit = unfocusedCap;
            }
        }
        if (limit <= 0 || limit >= 260 || UNCAPPED) {
            MetalRenderProfiler.getInstance().recordLimiter(0);
            return;
        }
        if (PRECISE_LIMITER && com.pebbles_boon.metalrender.nativebridge.NativeBridge.isLibLoaded()) {
            long period = 1_000_000_000L / limit;
            long target = metalrender$lastLimitedFrame + period;
            long remaining = target - System.nanoTime();
            if (remaining > 200_000L) {
                com.pebbles_boon.metalrender.nativebridge.NativeBridge.nPreciseSleep(remaining - 100_000L);
            }
            while (System.nanoTime() < target) {
                Thread.onSpinWait();
            }
            long now = System.nanoTime();
            metalrender$lastLimitedFrame = now - target > period ? now : target;
        } else {
            call.call(limit);
        }
        MetalRenderProfiler.getInstance().recordLimiter(System.nanoTime() - t0);
    }

    @org.spongepowered.asm.mixin.Unique
    private static final boolean UNCAPPED = com.pebbles_boon.metalrender.config.MetalRenderConfig
            .getBool("metalrender.uncapped", false);

    @org.spongepowered.asm.mixin.Unique
    private static final boolean PRECISE_LIMITER = com.pebbles_boon.metalrender.config.MetalRenderConfig
            .getBool("metalrender.preciseLimiter", true);

    @org.spongepowered.asm.mixin.Unique
    private static long metalrender$lastLimitedFrame = System.nanoTime();
}
