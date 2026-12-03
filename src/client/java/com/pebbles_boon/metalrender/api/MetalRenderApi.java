package com.pebbles_boon.metalrender.api;

import com.pebbles_boon.metalrender.MetalRenderClient;
import com.pebbles_boon.metalrender.render.MetalWorldRenderer;
import com.pebbles_boon.metalrender.render.far.FarTerrainManager;

public final class MetalRenderApi {
    private static volatile ShaderHost shaderHost;

    private MetalRenderApi() {
    }

    public static void setShaderHost(ShaderHost host) {
        shaderHost = host;
    }

    public static ShaderHost getShaderHost() {
        return shaderHost;
    }

    public static boolean isShaderActive() {
        ShaderHost h = shaderHost;
        return h != null && h.isActive();
    }

    public static boolean isBackendMode() {
        return MetalRenderClient.isBackendMode();
    }

    public static long getDeviceHandle() {
        try {
            var r = MetalRenderClient.getRenderer();
            return r == null ? 0L : r.getBackend().getDeviceHandle();
        } catch (Throwable t) {
            return 0L;
        }
    }

    public static long getShaderLibraryHandle() {
        try {
            var r = MetalRenderClient.getRenderer();
            return r == null ? 0L : r.getBackend().getShaderLibraryHandle();
        } catch (Throwable t) {
            return 0L;
        }
    }

    public static int drawShadowTerrain(ShadowContext ctx, long nativeEncoder) {
        if (ctx == null || nativeEncoder == 0L || !isShaderActive()) {
            return 0;
        }
        MetalWorldRenderer renderer = MetalRenderClient.getWorldRenderer();
        int drawn = renderer == null ? 0 : renderer.renderShadowTerrain(ctx, nativeEncoder);
        FarTerrainManager.get().drawShadow(ctx, nativeEncoder);
        return drawn;
    }
}
