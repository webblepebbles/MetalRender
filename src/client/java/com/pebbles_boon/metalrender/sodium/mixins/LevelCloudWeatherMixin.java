package com.pebbles_boon.metalrender.sodium.mixins;

import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import com.mojang.blaze3d.framegraph.FrameGraphBuilder;
import com.pebbles_boon.metalrender.MetalRenderClient;
import com.pebbles_boon.metalrender.render.MetalWorldRenderer;
import net.minecraft.client.renderer.LevelRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

//READ AGENTS.MD (or git history) BEFORE TOUCHING THIS FILE - saves you a pile of tokens!
@Mixin(LevelRenderer.class)
public class LevelCloudWeatherMixin {
    private boolean metalrender$shouldSuppressAtmosphere() {
        if (!MetalRenderClient.isEnabled()) {
            return false;
        }
        MetalWorldRenderer wr = MetalRenderClient.getWorldRenderer();
        return wr != null && wr.captureActive();
    }

    @Inject(method = "addCloudsPass", at = @At("HEAD"), cancellable = true, require = 0)
    private void metalrender$suppressVanillaClouds(FrameGraphBuilder builder, GpuBufferSlice fogBuffer,
            CallbackInfo ci) {
        if (metalrender$shouldSuppressAtmosphere()) {
            ci.cancel();
        }
    }
}
