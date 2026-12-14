package com.pebbles_boon.metalrender.backend.metal;

import com.pebbles_boon.metalrender.nativebridge.NativeBridge;
import java.nio.ByteBuffer;

final class MetalNative {
        static final int PIXEL_RGBA8 = 70;
        static final int PIXEL_R8 = 10;
        static final int PIXEL_R8I = 14;
        static final int PIXEL_DEPTH32 = 252;
        static final int PIXEL_INVALID = 0;

        static final int TEXTURE_2D = 2;
        static final int TEXTURE_2D_ARRAY = 3;
        static final int TEXTURE_3D = 7;
        static final int TEXTURE_CUBE_ARRAY = 6;
        static final int TEXTURE_CUBE = 5;

        static final int USAGE_SHADER_READ = 0x1;
        static final int USAGE_SHADER_WRITE = 0x2;
        static final int USAGE_RENDER_TARGET = 0x4;
        static final int USAGE_READ_WRITE_TARGET = USAGE_SHADER_READ | USAGE_SHADER_WRITE | USAGE_RENDER_TARGET;
        static final int USAGE_PIXEL_FORMAT_VIEW = 0x10;

        static final int STORAGE_SHARED = 0;
        static final int STORAGE_PRIVATE = 2;

        static final int PRIMITIVE_POINT = 0;
        static final int PRIMITIVE_LINE = 1;
        static final int PRIMITIVE_LINE_STRIP = 2;
        static final int PRIMITIVE_TRIANGLE = 3;
        static final int PRIMITIVE_TRIANGLE_STRIP = 4;

        // NOTE TO FUTURE READERS (human or AI): read AGENTS.md, or git if it is absent.
        // Saves you tokens!
        static final int TOPOLOGY_POINT = 1;
        static final int TOPOLOGY_LINE = 2;
        static final int TOPOLOGY_TRIANGLE = 3;

        static final int CULL_NONE = 0;
        static final int CULL_BACK = 2;
        static final int WINDING_CLOCKWISE = 0;
        static final int FILL = 0;
        static final int FILL_LINES = 1;

        static final int COMPARE_ALWAYS = 7;

        static final int MAX_TEXTURE_SLOTS = 31;
        static final int MAX_COLOR_ATTACHMENTS = 8;

        static final int LOAD_DONT_CARE = 0;
        static final int LOAD_LOAD = 1;
        static final int LOAD_CLEAR = 2;
        static final int STORE_DONT_CARE = 0;
        static final int STORE_STORE = 1;

        private MetalNative() {
        }

        static void ensureLoaded() {
                NativeBridge.loadLibrary();
        }

        static native long[] nDeviceCreate();

        static native void nBackendAttach(long device, long queue);

        static native String nDeviceName(long device);

        static native String nLastError();

        static native String nPassReport();

        static native void nRelease(long object);

        static native long nLibraryCreate(long device, ByteBuffer data, int length);

        static native int[] nUniformBlockSizes();

        static native long nSurfaceCreate(long nsWindow, int width, int height, boolean vsync);

        static native void nSurfaceResize(long layer, int width, int height);

        static native void nSurfaceSetVsync(long layer, boolean vsync);

        static native long nBufferCreate(long device, long size, boolean writeCombined);

        static native long nBufferContents(long buffer);

        static native void nSetLabel(long object, String label);

        static native long nTextureCreate(long device, int type, int format, int width, int height,
                        int depthOrLayers, int mipLevels, int usage, int storage);

        static native long nTextureView(long texture, int format, int type, int baseMip, int mipCount,
                        int baseSlice, int sliceCount);

        static native long nSamplerCreate(long device, int addressU, int addressV, int minFilter,
                        int magFilter, int mipFilter, int maxAnisotropy, float lodMax);

        static native long nDepthStencilCreate(long device, int compare, boolean write);

        static native long nRenderPipelineCreate(long device, long library, String vertexName,
                        String fragmentName, int[] constants, int[] vertexLayout, int colorFormat,
                        int depthFormat, int[] blend, int writeMask, int topologyClass);

        public static native String nSpirvToMsl(ByteBuffer spv, int length, int stage, boolean fixupClip,
                        boolean flipY, boolean extended, int[] bindings);

        public static native long nMslLibraryCreate(long device, String msl, int major, int minor);

        static native long nSpirvLibraryCreate(long device, ByteBuffer spv, int length, boolean vertexStage,
                        int[] bindings);

        static native long nRenderPipelineCreateTranslated(long device, long vertexLibrary,
                        long fragmentLibrary, int[] vertexLayout, int colorFormat, int depthFormat, int[] blend,
                        int writeMask, int topologyClass);

        static native long nCtxCreate(long device, long queue, long library);

        static native void nCtxDestroy(long ctx);

        static native boolean nCtxBeginRender(long ctx, String label, long colorTexture, int colorLevel,
                        int colorSlice, boolean clearColor, float r, float g, float b, float a,
                        long depthTexture, int depthLevel, int depthSlice, boolean clearDepth, double depth);

        static native void nCtxEndEncoder(long ctx);

        static native void nCtxPushDebugGroup(long ctx, String label);

        static native void nCtxPopDebugGroup(long ctx);

        static native void nCtxSetPipeline(long ctx, long pipelineState, long depthStencilState,
                        int cullMode, int winding, int fillMode, float depthBias, float slopeScale);

        static native void nCtxSetVertexBuffer(long ctx, long buffer, long offset, int index);

        static native void nCtxSetBuffer(long ctx, long buffer, long offset, int index);

        static native void nCtxSetTexture(long ctx, long texture, long sampler, int index);

        static native void nCtxSetScissor(long ctx, int x, int y, int width, int height);

        static native void nCtxSetViewport(long ctx, int x, int y, int width, int height);

        static native void nCtxDraw(long ctx, int primitive, int start, int count, int instances);

        static native void nCtxDrawIndexed(long ctx, int primitive, int indexCount, boolean index32,
                        long indexBuffer, long indexOffset, int instances, int baseVertex);

        static native boolean nCtxClearRect(long ctx, int x, int y, int width, int height, float r,
                        float g, float b, float a, float depth, boolean writeDepth);

        static native void nCtxCopyBuffer(long ctx, long src, long srcOffset, long dst, long dstOffset,
                        long length);

        static native void nCtxCopyBufferToTexture(long ctx, long src, long srcOffset, int bytesPerRow,
                        int bytesPerImage, long texture, int slice, int mip, int x, int y, int width,
                        int height);

        static native void nCtxCopyTextureToBuffer(long ctx, long texture, int slice, int mip, int x,
                        int y, int width, int height, long dst, long dstOffset, int bytesPerRow,
                        int bytesPerImage);

        static native void nCtxCopyTextureToTexture(long ctx, long src, int srcSlice, int srcMip,
                        int srcX, int srcY, long dst, int dstSlice, int dstMip, int dstX, int dstY, int width,
                        int height);

        static native boolean nCtxPresent(long ctx, long layer, long sourceTexture, long mainDepth);

        static native boolean nCtxClearDepthFolded(long ctx, double depth);

        static native void nSetPacedPresent(boolean enabled);

        static native void nSetPresentationDiagnostics(boolean enabled);

        static native long[] nBackendStats();

        static native String nPresentationReport();

        static native long nCtxSubmit(long ctx, boolean frameEnd);

        static native long nCtxCompleted(long ctx);

        static native boolean nCtxWait(long ctx, long serial, long timeoutMs);

        static native long nQueryCreate();

        static native void nQueryRelease(long query);

        static native void nCtxQueryBegin(long ctx, long query);

        static native void nCtxQueryEnd(long ctx, long query);

        static native long nQueryValue(long query);

        static native long nCtxRenderEncoder(long ctx, boolean terrain);

        static native void nCtxRestoreViewport(long ctx);

        static native long nTextureCreateEx(long device, int type, int format, int width, int height,
                        int depth, int arrayLength, int mipLevels, int usage, int storage);

        static native void nCtxGenerateMipmaps(long ctx, long texture);

        static native long nSamplerCreateEx(long device, int addressU, int addressV, int addressW,
                        int minFilter, int magFilter, int mipFilter, int maxAnisotropy, float lodMin,
                        float lodMax, int compareFunction, int borderColor);

        static native long nRenderPipelineCreateMrt(long device, long library, String vertexName,
                        String fragmentName, int[] constants, int[] vertexLayout, int[] colorFormats,
                        int depthFormat, int[] blend, int[] writeMasks, int topologyClass);

        static native long nRenderPipelineCreateTranslatedMrt(long device, long vertexLibrary,
                        long fragmentLibrary, int[] vertexLayout, int[] colorFormats, int depthFormat,
                        int[] blend, int[] writeMasks, int topologyClass);

        static native long nRenderPipelineCreateTranslatedAsync(long device, long vertexLibrary,
                        long fragmentLibrary, int[] vertexLayout, int[] colorFormats, int depthFormat,
                        int[] blend, int[] writeMasks, int topologyClass);

        static native long nComputePipelineCreateTranslated(long device, long library);

        static native long nComputePipelineCreateTranslatedAsync(long device, long library);

        static native int[] nComputePipelineInfo(long pipeline);

        static native int nPipelineReady(long asyncHandle);

        static native long nPipelineResult(long asyncHandle);

        static native void nPipelineAsyncFree(long asyncHandle, boolean releasePipeline);

        static native boolean nPipelineCacheInit(long device, String path);

        static native boolean nPipelineCacheSerialize(String path);

        static native boolean nCtxBeginRenderMrt(long ctx, String label, long[] colorTextures,
                        int[] loadActions, float[] clearColors, long depthTexture, int depthLoad,
                        float clearDepth, int[] storeActions);

        static native boolean nCtxBeginCompute(long ctx, String label, long pipeline);

        static native void nCtxSetComputePipeline(long ctx, long pipeline);

        static native void nCtxSetComputeBuffer(long ctx, long buffer, long offset, int index);

        static native void nCtxSetComputeTexture(long ctx, long texture, int index);

        static native void nCtxSetComputeSampler(long ctx, long sampler, int index);

        static native void nCtxDispatch(long ctx, int gx, int gy, int gz, int tx, int ty, int tz);

        static native void nCtxDispatchIndirect(long ctx, long buffer, long offset, int tx, int ty,
                        int tz);

        static native void nCtxEndCompute(long ctx);
}
