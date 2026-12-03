package com.pebbles_boon.metalrender.render.far;

import com.pebbles_boon.metalrender.nativebridge.NativeBridge;

public final class FarShaderNative {
    static {
        NativeBridge.loadLibrary();
    }

    private FarShaderNative() {
    }
    public static native void nFarSetPipelineOverride(long opaque, long cutout, long water);

    public static native void nFarExternalDrawEx(long encoder, int width, int height, long opaque, long cutout);
    public static native void nFarExternalWaterDrawEx(long encoder, int width, int height, long water);

    public static native void nFarShadowDraw(long encoder, float[] lightView, float[] lightProj, float shadowDistance,
            long pipeline);


            
    public static native long nFarExtVertexFunction();

    public static void setPipelineOverride(long opaque, long cutout, long water) {
        nFarSetPipelineOverride(opaque, cutout, water);
    }

    public static long extVertexFunction() {
        return nFarExtVertexFunction();
    }

    public static void shadowDraw(long encoder, float[] lightView, float[] lightProj, float shadowDistance,
            long pipeline) {
        nFarShadowDraw(encoder, lightView, lightProj, shadowDistance, pipeline);
    }
}
