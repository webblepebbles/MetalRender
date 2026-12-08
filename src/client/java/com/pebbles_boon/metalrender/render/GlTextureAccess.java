package com.pebbles_boon.metalrender.render;

import com.mojang.renderpearl.api.textures.GpuTexture;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import java.lang.invoke.MethodHandle;
import java.lang.invoke.MethodHandles;
import java.lang.reflect.Method;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.client.renderer.texture.TextureHandle;
import net.minecraft.resources.Identifier;

public final class GlTextureAccess {
    private static final Class<?> TYPE;
    private static final MethodHandle GL_ID;

    static {
        Class<?> type = null;
        MethodHandle handle = null;
        try {
            type = Class.forName("com.mojang.renderpearl.backend.opengl.GlTexture");
            Method method = type.getMethod("glId");
            method.setAccessible(true);
            handle = MethodHandles.lookup().unreflect(method);
        } catch (Throwable ignored) {
        }
        TYPE = type;
        GL_ID = handle;
    }

    private GlTextureAccess() {
    }

    public static boolean isGl(Object texture) {
        return TYPE != null && TYPE.isInstance(texture);
    }

    public static int glId(Object texture) {
        if (GL_ID == null || !isGl(texture)) {
            return 0;
        }
        try {
            return (int) GL_ID.invoke(texture);
        } catch (Throwable t) {
            return 0;
        }
    }

    public static GpuTexture gpuTexture(TextureHandle handle) {
        if (handle == null) {
            return null;
        }
        GpuTextureView view = handle.textureView();
        return view == null ? null : view.texture();
    }

    public static int glId(TextureHandle handle) {
        return glId((Object) gpuTexture(handle));
    }

    public record Gl(Object texture, int glId) {
    }

    public static Gl gl(Object texture) {
        if (isGl(texture)) {
            return new Gl(texture, glId(texture));
        }
        return null;
    }

    public static Gl gl(TextureHandle handle) {
        return gl((Object) gpuTexture(handle));
    }

    public static TextureAtlas atlasOf(TextureHandle handle) {
        if (handle == null) {
            return null;
        }
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.getAtlasManager() == null) {
            return null;
        }
        TextureAtlas[] found = new TextureAtlas[1];
        mc.getAtlasManager().forEach((id, atlas) -> {
            if (found[0] == null && atlas.getTexture() == handle) {
                found[0] = atlas;
            }
        });
        return found[0];
    }

    public static TextureAtlas atlas(Identifier location) {
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.getAtlasManager() == null) {
            return null;
        }
        TextureAtlas[] found = new TextureAtlas[1];
        mc.getAtlasManager().forEach((id, atlas) -> {
            if (found[0] == null && location.equals(atlas.location())) {
                found[0] = atlas;
            }
        });
        return found[0];
    }

    public static TextureHandle handle(Identifier location) {
        Minecraft mc = Minecraft.getInstance();
        if (mc == null) {
            return null;
        }
        TextureAtlas atlas = atlas(location);
        if (atlas != null) {
            return atlas.getTexture();
        }
        return mc.getTextureManager() == null ? null : mc.getTextureManager().getTexture(location);
    }
}
