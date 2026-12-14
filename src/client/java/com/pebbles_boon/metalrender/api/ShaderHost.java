package com.pebbles_boon.metalrender.api;

public interface ShaderHost {
    int PASS_OPAQUE = 0;
    int PASS_CUTOUT = 1;
    int PASS_TRANSLUCENT = 2;
    int PASS_SHADOW = 3;

    default boolean isActive() {
        return false;
    }

    default void onFrameBegin(FrameContext ctx) {
    }

    default void beforeTerrainOpaque() {
    }

    default void afterTerrainOpaque() {
    }

    default void beforeTerrainTranslucent() {
    }

    default void afterTerrainTranslucent() {
    }

    default void onFrameEnd() {
    }

    default long terrainPipelineOverride(int pass) {
        return 0L;
    }

    default long farTerrainPipelineOverride(int pass) {
        return 0L;
    }

    default boolean wantsShadowPass() {
        return false;
    }

    default void onShadowPass(ShadowContext ctx) {
    }

    default void onTerrainEncoder(long nativeEncoder, int pass, int width, int height) {
    }
}
