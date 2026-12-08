package com.pebbles_boon.metalrender.render;

import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.renderpearl.api.pipeline.RenderPassLayout;
import com.mojang.renderpearl.api.textures.GpuTextureView;

public final class PassLayouts {
    private PassLayouts() {
    }

    public static RenderPassLayout of(String name, GpuTextureView color, GpuTextureView depth) {
        if (depth != null) {
            return RenderPassLayout.simple(name, color.texture().getFormat(), 1, depth.texture().getFormat());
        }
        return RenderPassLayout.simple(name, color.texture().getFormat(), 1);
    }

    public static RenderPassLayout of(String name, RenderTarget target) {
        return of(name, target.getColorTextureView(), target.getDepthTextureView());
    }
}
