package com.pebbles_boon.metalrender.api;

public record FrameContext(float[] modelView, float[] projection, double cameraX, double cameraY, double cameraZ,
                float partialTick, int width, int height) {
}
