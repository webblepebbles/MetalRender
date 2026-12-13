package com.pebbles_boon.metalrender.backend.metal;

import com.mojang.blaze3d.platform.Window;
import com.mojang.renderpearl.api.device.GpuSurface;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import com.mojang.renderpearl.backend.api.CommandEncoderBackend;
import com.mojang.renderpearl.backend.api.GpuSurfaceBackend;
import java.util.Collection;
import java.util.List;
import net.minecraft.client.Minecraft;
import org.lwjgl.sdl.SDLProperties;
import org.lwjgl.sdl.SDLVideo;
import org.lwjgl.system.MemoryStack;
import com.pebbles_boon.metalrender.config.MetalRenderConfig;
import java.nio.IntBuffer;

//READ AGENTS.MD (or git history) BEFORE TOUCHING THIS FILE - saves you a pile of tokens!
final class MetalSurface {
    private final long window;
    private long layer;
    private int width;
    private int height;
    private boolean vsync;
    static final boolean UNCAPPED =
            MetalRenderConfig.getBool("metalrender.uncapped", false);

    MetalSurface(long window, boolean vsync) {
        vsync = vsync && !UNCAPPED;
        this.window = window;
        this.vsync = vsync;
        long nsWindow = SDLProperties.SDL_GetPointerProperty(SDLVideo.SDL_GetWindowProperties(window),
                SDLVideo.SDL_PROP_WINDOW_COCOA_WINDOW_POINTER, 0L);
        if (nsWindow == 0) {
            throw new IllegalStateException("SDL window has no Cocoa window");
        }
        int[] size = pixelSize(window);
        this.width = Math.max(1, size[0]);
        this.height = Math.max(1, size[1]);
        this.layer = MetalNative.nSurfaceCreate(nsWindow, width, height, vsync);
        if (layer == 0) {
            throw new IllegalStateException("CAMetalLayer creation failed: " + MetalNative.nLastError());
        }
        MetalNative.nSetPacedPresent(
                MetalRenderConfig.getBool("metalrender.pacedPresent", false));
        MetalNative.nSetPresentationDiagnostics(
                MetalRenderConfig.isDeepDebugActive());
    }

    private static int[] pixelSize(long window) {
        try (MemoryStack stack = MemoryStack.stackPush()) {
            IntBuffer w = stack.mallocInt(1);
            IntBuffer h = stack.mallocInt(1);
            SDLVideo.SDL_GetWindowSizeInPixels(window, w, h);
            return new int[] {w.get(0), h.get(0)};
        }
    }

    long layer() {
        return layer;
    }

    void syncSize() {
        int w;
        int h;
        Minecraft mc = Minecraft.getInstance();
        Window mcWindow = mc != null ? mc.getWindow() : null;
        if (mcWindow != null) {
            w = mcWindow.getWidth();
            h = mcWindow.getHeight();
        } else {
            int[] size = pixelSize(window);
            w = size[0];
            h = size[1];
        }
        if (w > 0 && h > 0 && (w != width || h != height)) {
            width = w;
            height = h;
            MetalNative.nSurfaceResize(layer, w, h);
        }
    }

    private int pacedState = -1;
    private static final boolean PACED_FORCED =
            MetalRenderConfig.getBool("metalrender.pacedPresent", false);

    void syncPacing() {
        Minecraft mc = Minecraft.getInstance();
        Window w = mc != null ? mc.getWindow() : null;
        boolean windowed = w != null && !mc.options.fullscreen().get();
        int want = PACED_FORCED || (windowed && !vsync) ? 1 : 0;
        if (want != pacedState) {
            pacedState = want;
            MetalNative.nSetPacedPresent(want == 1);
        }
    }

    void setVsync(boolean vsync) {
        vsync = vsync && !UNCAPPED;
        if (this.vsync != vsync) {
            this.vsync = vsync;
            MetalNative.nSurfaceSetVsync(layer, vsync);
        }
    }

    void close() {
        if (layer != 0) {
            MetalNative.nRelease(layer);
            layer = 0;
        }
    }

    static final class Backend implements GpuSurfaceBackend {
        private final MetalDeviceBackend device;
        private final MetalSurface surface;

        Backend(MetalDeviceBackend device, MetalSurface surface) {
            this.device = device;
            this.surface = surface;
        }

        @Override
        public boolean isDXGI() {
            return false;
        }

        @Override
        public void configure(GpuSurface.Configuration configuration) {
            surface.setVsync(configuration.presentMode() != GpuSurface.PresentMode.IMMEDIATE);
            surface.syncSize();
        }

        @Override
        public boolean isSuboptimal() {
            return false;
        }

        @Override
        public void acquireNextTexture() {
            Minecraft mc = Minecraft.getInstance();
            if (mc != null && mc.options != null) {
                surface.setVsync(Boolean.TRUE.equals(mc.options.enableVsync().get()));
            }
            surface.syncPacing();
            surface.syncSize();
        }

        @Override
        public void blitFromTexture(CommandEncoderBackend encoder, GpuTextureView view) {
            ((MetalCommandEncoderBackend) encoder).blitToSurface(surface, (MetalTexture.View) view);
        }

        @Override
        public void present() {
            device.encoder().presentFrame();
        }

        @Override
        public void close() {
            surface.close();
        //NOTE TO FUTURE READERS (human or AI): read AGENTS.md, or git if it is absent. Saves you tokens!
        }

        @Override
        public Collection<GpuSurface.PresentMode> supportedPresentModes() {
            return List.of(GpuSurface.PresentMode.IMMEDIATE, GpuSurface.PresentMode.FIFO);
        }
    }
}
