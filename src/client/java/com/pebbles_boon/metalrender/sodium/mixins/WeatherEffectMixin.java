package com.pebbles_boon.metalrender.sodium.mixins;

import com.mojang.renderpearl.api.commands.RenderPass;
import com.pebbles_boon.metalrender.MetalRenderClient;
import com.pebbles_boon.metalrender.render.MetalWorldRenderer;
import net.minecraft.client.renderer.WeatherEffectRenderer;
import net.minecraft.client.renderer.oit.OitStage;
import net.minecraft.client.renderer.state.level.WeatherRenderState;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(WeatherEffectRenderer.class)
public class WeatherEffectMixin {
    @Inject(method = "render", at = @At("HEAD"), cancellable = true, require = 0)
    private void metalrender$suppressVanillaWeather(WeatherRenderState state, RenderPass pass, OitStage stage,
            CallbackInfo ci) {
        if (!MetalRenderClient.isEnabled()) {
            return;
        }
        MetalWorldRenderer wr = MetalRenderClient.getWorldRenderer();
        if (wr != null && wr.captureActive()) {
            ci.cancel();
        }
    }
}
