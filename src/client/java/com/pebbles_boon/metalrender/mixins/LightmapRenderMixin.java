package com.pebbles_boon.metalrender.mixins;

import com.pebbles_boon.metalrender.render.MetalTextureManager;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(targets = "net.minecraft.client.renderer.Lightmap", remap = false)
public class LightmapRenderMixin {
    @Inject(method = "render", at = @At("TAIL"), require = 0)
    private void metalrender$markLightmapDirty(CallbackInfo ci) {
        MetalTextureManager.markLightmapDirty();
    }
}
