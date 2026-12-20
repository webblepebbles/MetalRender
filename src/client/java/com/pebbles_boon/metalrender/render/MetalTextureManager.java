package com.pebbles_boon.metalrender.render;

import com.pebbles_boon.metalrender.MetalRenderClient;
import com.pebbles_boon.metalrender.backend.metal.MetalTexture;
import com.pebbles_boon.metalrender.nativebridge.NativeBridge;
import com.pebbles_boon.metalrender.config.MetalRenderConfig;
import com.pebbles_boon.metalrender.performance.MetalRenderProfiler;
import com.pebbles_boon.metalrender.mixins.accessor.TextureAtlasAccessor;
import com.pebbles_boon.metalrender.util.MetalLogger;
import java.nio.ByteBuffer;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.texture.TextureHandle;
import net.minecraft.client.renderer.texture.TextureAtlas;
import org.lwjgl.BufferUtils;
import org.lwjgl.opengl.GL11;
import org.lwjgl.opengl.GL15;
import org.lwjgl.opengl.GL21;
import org.lwjgl.opengl.GL30;

public class MetalTextureManager {
    private static final net.minecraft.resources.Identifier BLOCKS_ATLAS_ID = TextureAtlas.LOCATION_BLOCKS;
    private final long deviceHandle;
    private long blockAtlasTex;
    private long lightmapTexture;
    private boolean blockAtlasBorrowed;
    private boolean lightmapBorrowed;
    private boolean blockAtlasLoaded;
    private boolean lightmapLoaded;
    private boolean fallbackAtlas;
    private int blockAtlasWidth;
    private int blockAtlasHeight;
    private int blockAtlasMipLevels = 1;
    private int lightmapWidth;
    private int lightmapHeight;
    private byte[] atlasUploadData = null;
    private byte[] atlasReadbackScratch = null;
    private byte[] lightmapUpData = null;
    private ByteBuffer atlasPixelBuf = null;
    private ByteBuffer lightmapPixelBuf = null;
    private static final boolean ATLAS_RECTS = MetalRenderConfig.getBool("metalrender.atlasRects", true);
    private static final boolean ATLAS_BATCH_UPLOAD = MetalRenderConfig.getBool("metalrender.atlasBatchUpload", true);
    private static final boolean ATLAS_TIME_HEARTBEAT = MetalRenderConfig.getBool("metalrender.atlasTimeHeartbeat",
            true);
    private static final boolean ATLAS_RELEASE_BUFFERS = MetalRenderConfig.getBool("metalrender.atlasReleaseBuffers",
            true);
    private static final int RECT_BUFFER_BYTES = 4 * 1024 * 1024;
    private int[] animatedRects = new int[0];
    private int readFbo;
    private ByteBuffer rectBytes;
    private long lastFullReadMs;
    private Object blockAtlasSource;
    public static volatile boolean atlasDirty = true;
    private static volatile boolean lightmapDirty = true;
    private static volatile boolean lightmapRendered;
    private static volatile int lightmapRenderCount;

    public static void markLightmapDirty() {
        lightmapDirty = true;
        if (Minecraft.getInstance().level != null) {
            lightmapRenderCount = Math.min(4, lightmapRenderCount + 1);
            lightmapRendered = lightmapRenderCount >= 4;
        }
    }

    private static final int ATLAS_MIN_UPLOAD_INTERVAL = 1;
    private static final int ATLAS_HEARTBEAT_FRAMES = 1800;

    private static final long ATLAS_MIN_UPLOAD_INTERVAL_MS = 100L;
    private static final long ATLAS_BACKOFF_INTERVAL_MS = 400L;
    private static final double ATLAS_ADAPTIVE_COST_THRESHOLD_MS = 1.5;
    private static final double ATLAS_ADAPTIVE_DELAY_SCALE = 60.0;
    private static final long ATLAS_ADAPTIVE_MAX_DELAY_MS = 700L;
    private long lastAtlasUpMs = 0L;
    private boolean atlasBackoffActive;
    private long atlasExtraDelayMs;
    private static final int LIGHTMAP_MIN_UPLOAD_INTERVAL = 1;
    private static final int LIGHTMAP_MAX_RETRY_DELAY = 64;
    private int lightmapRetryDelay = 1;
    private int lightmapRetryCountdown = 0;
    private int lightmapGeneration = 0;
    private boolean lightmapFailing;
    private int atlasFramesSinceUpload = 0;
    private int lightmapFramesSinceUpload = 0;
    private volatile double lastAtlasMs;
    private volatile double lastLightmapMs;

    public double getLastAtlasMs() {
        return lastAtlasMs;
    }

    public double getLastLightmapMs() {
        return lastLightmapMs;
    }

    public static void markAtlasDirty() {
        atlasDirty = true;
    }

    public MetalTextureManager(long deviceHandle) {
        this.deviceHandle = deviceHandle;
    }

    // load block atlas
    public void loadBlockAtlas() {
        try {
            Minecraft mc = Minecraft.getInstance();
            if (mc == null || mc.getTextureManager() == null)
                return;
            TextureHandle atlasTexture = GlTextureAccess.handle(BLOCKS_ATLAS_ID);
            if (atlasTexture == null) {
                MetalLogger.info("atlas not weady");
                blockAtlasLoaded = true;
                fallbackAtlas = true;
                return;
            }
            int glTexId = 0;
            var gpuTex = GlTextureAccess.gpuTexture(atlasTexture);
            if (MetalRenderClient.isBackendMode()) {
                TextureAtlas foundAtlas = GlTextureAccess.atlasOf(atlasTexture);
                MetalLogger.info("atlas lookup: handle=%s atlas=%s sprites=%s gpuTex=%s", atlasTexture,
                        foundAtlas == null ? "null" : foundAtlas.location(),
                        foundAtlas == null ? -1 : ((TextureAtlasAccessor) foundAtlas).metalrender$getSprites().size(),
                        gpuTex == null ? "null" : gpuTex.getClass().getName());
                if (foundAtlas != null) {
                    com.pebbles_boon.metalrender.render.chunk.ChunkMesher
                            .setAtlasSprites(((TextureAtlasAccessor) foundAtlas).metalrender$getSprites());
                }
                borrowBAtlas(gpuTex);
                return;
            }
            if (GlTextureAccess.gl(gpuTex) instanceof GlTextureAccess.Gl glTex) {
                glTexId = glTex.glId();
            }
            if (glTexId == 0) {
                MetalLogger.info("atlas gl id 0");
                blockAtlasLoaded = true;
                fallbackAtlas = true;
                return;
            }
            int prevTex = GL11.glGetInteger(GL11.GL_TEXTURE_BINDING_2D);
            GL11.glBindTexture(GL11.GL_TEXTURE_2D, glTexId);
            int width = GL11.glGetTexLevelParameteri(GL11.GL_TEXTURE_2D, 0,
                    GL11.GL_TEXTURE_WIDTH);
            int height = GL11.glGetTexLevelParameteri(GL11.GL_TEXTURE_2D, 0,
                    GL11.GL_TEXTURE_HEIGHT);
            if (width <= 0 || height <= 0) {
                GL11.glBindTexture(GL11.GL_TEXTURE_2D, prevTex);
                MetalLogger.info("atlas bad dim %dx%d", width, height);
                blockAtlasLoaded = true;
                fallbackAtlas = true;
                return;
            }
            ByteBuffer pixels = BufferUtils.createByteBuffer(width * height * 4);
            GL11.glGetTexImage(GL11.GL_TEXTURE_2D, 0, GL11.GL_RGBA,
                    GL11.GL_UNSIGNED_BYTE, pixels);
            GL11.glBindTexture(GL11.GL_TEXTURE_2D, prevTex);
            byte[] data = new byte[width * height * 4];
            pixels.get(data);
            int mipLevels = currentMipmapLevels();
            long newTexture = NativeBridge.nCreateTexture2D(deviceHandle, width,
                    height, mipLevels, data);
            if (newTexture != 0) {
                if (blockAtlasTex != 0 && blockAtlasTex != newTexture) {
                    NativeBridge.nDestroyTexture2D(blockAtlasTex);
                }
                blockAtlasTex = newTexture;
                blockAtlasWidth = width;
                blockAtlasHeight = height;
                blockAtlasMipLevels = mipLevels;
                blockAtlasSource = gpuTex;
                lastFullReadMs = System.currentTimeMillis();
                animatedRects = new int[0];
                if (ATLAS_RECTS && GlTextureAccess.atlasOf(atlasTexture) instanceof TextureAtlas atlas) {
                    var rects = new java.util.ArrayList<Integer>();
                    for (var sprite : ((TextureAtlasAccessor) atlas).metalrender$getSprites()) {
                        if (sprite.contents().isAnimated()) {
                            rects.add(sprite.getX());
                            rects.add(sprite.getY());
                            rects.add(sprite.contents().width());
                            rects.add(sprite.contents().height());
                        }
                    }
                    animatedRects = rects.stream().mapToInt(Integer::intValue).toArray();
                    MetalLogger.info("atlas animated sprites: %d", animatedRects.length / 4);
                }
                releaseAtlasBufs();
                blockAtlasLoaded = true;
                fallbackAtlas = false;
                MetalLogger.info("atlas weady: %dx%d h=%d mips=%d", width, height,
                        newTexture, mipLevels);
            } else {
                MetalLogger.error("atlas tex create fail");
                blockAtlasLoaded = true;
                fallbackAtlas = true;
            }
        } catch (Exception e) {
            MetalLogger.error("atlas load fail: %s", e.getMessage());
            blockAtlasLoaded = true;
            fallbackAtlas = true;
        }
    }

    private void borrowBAtlas(Object gpuTex) {
        blockAtlasLoaded = true;
        animatedRects = new int[0];
        if (!(gpuTex instanceof MetalTexture metalTex) || metalTex.handle() == 0) {
            fallbackAtlas = true;
            return;
        }
        if (blockAtlasTex != 0 && !blockAtlasBorrowed) {
            NativeBridge.nDestroyTexture2D(blockAtlasTex);
        }
        blockAtlasTex = metalTex.handle();
        blockAtlasBorrowed = true;
        blockAtlasWidth = metalTex.getWidth(0);
        blockAtlasHeight = metalTex.getHeight(0);
        blockAtlasMipLevels = metalTex.getMipLevels();
        fallbackAtlas = false;
        lastFullReadMs = System.currentTimeMillis();
        atlasDirty = false;
    }

    public void updateBlockAtlas() {
        if (MetalRenderClient.isBackendMode()) {
            Minecraft mc = Minecraft.getInstance();
            TextureHandle atlasTexture = mc != null ? GlTextureAccess.handle(BLOCKS_ATLAS_ID) : null;
            if (atlasTexture != null && GlTextureAccess.gpuTexture(atlasTexture) instanceof MetalTexture metalTex
                    && metalTex.handle() != blockAtlasTex) {
                borrowBAtlas(metalTex);
            }
            return;
        }
        if (blockAtlasTex == 0 || fallbackAtlas)
            return;
        long t0 = System.nanoTime();
        try {
            atlasFramesSinceUpload++;
            boolean dirty = atlasDirty;
            long now = System.currentTimeMillis();
            if (dirty) {
                if (atlasFramesSinceUpload < ATLAS_MIN_UPLOAD_INTERVAL)
                    return;
            } else if (ATLAS_TIME_HEARTBEAT) {
                if (now - lastFullReadMs < 60000L)
                    return;
            } else {
                if (atlasFramesSinceUpload < ATLAS_HEARTBEAT_FRAMES)
                    return;
                long minIntervalMs = atlasBackoffActive ? ATLAS_BACKOFF_INTERVAL_MS : ATLAS_MIN_UPLOAD_INTERVAL_MS;
                if (now - lastAtlasUpMs < minIntervalMs + atlasExtraDelayMs)
                    return;
            }
            int mipLevels = currentMipmapLevels();
            if (mipLevels != blockAtlasMipLevels) {
                loadBlockAtlas();
                return;
            }
            Minecraft mc = Minecraft.getInstance();
            if (mc == null || mc.getTextureManager() == null)
                return;
            TextureHandle atlasTexture = GlTextureAccess.handle(BLOCKS_ATLAS_ID);
            if (atlasTexture == null
                    || !(GlTextureAccess
                            .gl(GlTextureAccess.gpuTexture(atlasTexture)) instanceof GlTextureAccess.Gl glTex)
                    || glTex.glId() == 0)
                return;
            if (ATLAS_RECTS && glTex.texture() != blockAtlasSource) {
                loadBlockAtlas();
                return;
            }
            int prevTex = GL11.glGetInteger(GL11.GL_TEXTURE_BINDING_2D);
            GL11.glBindTexture(GL11.GL_TEXTURE_2D, glTex.glId());
            try {
                int width = GL11.glGetTexLevelParameteri(GL11.GL_TEXTURE_2D, 0, GL11.GL_TEXTURE_WIDTH);
                int height = GL11.glGetTexLevelParameteri(GL11.GL_TEXTURE_2D, 0, GL11.GL_TEXTURE_HEIGHT);
                if (width != blockAtlasWidth || height != blockAtlasHeight) {
                    loadBlockAtlas();
                    return;
                }
                if (ATLAS_RECTS && dirty && animatedRects.length > 0 && updateAnimatedRects(glTex.glId())) {
                    atlasDirty = false;
                    atlasFramesSinceUpload = 0;
                    lastAtlasUpMs = now;
                    return;
                }
                int dataSize = width * height * 4;
                if (atlasPixelBuf == null || atlasPixelBuf.capacity() < dataSize) {
                    atlasPixelBuf = BufferUtils.createByteBuffer(dataSize);
                }
                if (atlasReadbackScratch == null || atlasReadbackScratch.length < dataSize) {
                    atlasReadbackScratch = new byte[dataSize];
                }
                atlasPixelBuf.clear();
                long syncStartNs = System.nanoTime();
                GL11.glGetTexImage(GL11.GL_TEXTURE_2D, 0, GL11.GL_RGBA, GL11.GL_UNSIGNED_BYTE, atlasPixelBuf);
                atlasPixelBuf.get(atlasReadbackScratch, 0, dataSize);
                MetalRenderProfiler.getInstance().recordAtlasSplit(System.nanoTime() - syncStartNs, 0, 0);
                uploadAtlasDiff(width, height, dataSize);
                lastFullReadMs = now;
                releaseAtlasBufs();
                trackAtlasSyncCost(syncStartNs);
                atlasDirty = false;
                atlasFramesSinceUpload = 0;
                lastAtlasUpMs = now;
            } finally {
                GL11.glBindTexture(GL11.GL_TEXTURE_2D, prevTex);
            }
        } catch (Exception e) {
            atlasDirty = true;
            MetalLogger.deepInfo("atlas update failed: %s", e.getMessage());
        } finally {
            long atlasNs = System.nanoTime() - t0;
            lastAtlasMs = atlasNs / 1_000_000.0;
            if (atlasNs > 50_000)
                MetalRenderProfiler.getInstance().recordAtlasTime(atlasNs);
        }
    }

    private void releaseAtlasBufs() {
        if (ATLAS_RECTS && ATLAS_RELEASE_BUFFERS) {
            atlasPixelBuf = null;
            atlasReadbackScratch = null;
            atlasUploadData = null;
        }
    }

    private boolean updateAnimatedRects(int glTexId) {
        long total = 0;
        for (int i = 0; i < animatedRects.length; i += 4) {
            int x = animatedRects[i], y = animatedRects[i + 1], w = animatedRects[i + 2], h = animatedRects[i + 3];
            if (x < 0 || y < 0 || w <= 0 || h <= 0 || (long) x + w > blockAtlasWidth || (long) y + h > blockAtlasHeight)
                return false;
            total += (long) w * h * 4;
            if (total > RECT_BUFFER_BYTES)
                return false;
        }
        if (readFbo == 0)
            readFbo = GL30.glGenFramebuffers();
        if (rectBytes == null)
            rectBytes = BufferUtils.createByteBuffer(RECT_BUFFER_BYTES);
        int prevRead = GL11.glGetInteger(GL30.GL_READ_FRAMEBUFFER_BINDING);
        int prevPackBuffer = GL11.glGetInteger(GL21.GL_PIXEL_PACK_BUFFER_BINDING);
        int prevAlignment = GL11.glGetInteger(GL11.GL_PACK_ALIGNMENT);
        int prevRowLength = GL11.glGetInteger(GL11.GL_PACK_ROW_LENGTH);
        int prevSkipRows = GL11.glGetInteger(GL11.GL_PACK_SKIP_ROWS);
        int prevSkipPixels = GL11.glGetInteger(GL11.GL_PACK_SKIP_PIXELS);
        long readStartNs = System.nanoTime();
        try {
            GL30.glBindFramebuffer(GL30.GL_READ_FRAMEBUFFER, readFbo);
            GL30.glFramebufferTexture2D(GL30.GL_READ_FRAMEBUFFER, GL30.GL_COLOR_ATTACHMENT0, GL11.GL_TEXTURE_2D,
                    glTexId, 0);
            if (GL30.glCheckFramebufferStatus(GL30.GL_READ_FRAMEBUFFER) != GL30.GL_FRAMEBUFFER_COMPLETE)
                return false;
            GL11.glReadBuffer(GL30.GL_COLOR_ATTACHMENT0);
            GL15.glBindBuffer(GL21.GL_PIXEL_PACK_BUFFER, 0);
            GL11.glPixelStorei(GL11.GL_PACK_ALIGNMENT, 1);
            GL11.glPixelStorei(GL11.GL_PACK_ROW_LENGTH, 0);
            GL11.glPixelStorei(GL11.GL_PACK_SKIP_ROWS, 0);
            GL11.glPixelStorei(GL11.GL_PACK_SKIP_PIXELS, 0);
            int offset = 0;
            for (int i = 0; i < animatedRects.length; i += 4) {
                int w = animatedRects[i + 2], h = animatedRects[i + 3];
                rectBytes.limit(offset + w * h * 4).position(offset);
                GL11.glReadPixels(animatedRects[i], animatedRects[i + 1], w, h, GL11.GL_RGBA, GL11.GL_UNSIGNED_BYTE,
                        rectBytes);
                offset += w * h * 4;
            }
        } finally {
            GL11.glPixelStorei(GL11.GL_PACK_ALIGNMENT, prevAlignment);
            GL11.glPixelStorei(GL11.GL_PACK_ROW_LENGTH, prevRowLength);
            GL11.glPixelStorei(GL11.GL_PACK_SKIP_ROWS, prevSkipRows);
            GL11.glPixelStorei(GL11.GL_PACK_SKIP_PIXELS, prevSkipPixels);
            GL15.glBindBuffer(GL21.GL_PIXEL_PACK_BUFFER, prevPackBuffer);
            GL30.glFramebufferTexture2D(GL30.GL_READ_FRAMEBUFFER, GL30.GL_COLOR_ATTACHMENT0, GL11.GL_TEXTURE_2D, 0, 0);
            GL30.glBindFramebuffer(GL30.GL_READ_FRAMEBUFFER, prevRead);
            MetalRenderProfiler.getInstance().recordAtlasSplit(System.nanoTime() - readStartNs, 0, 0);
        }
        rectBytes.position(0).limit((int) total);
        long uploadStartNs = System.nanoTime();
        if (ATLAS_BATCH_UPLOAD) {
            NativeBridge.nUpdateTextureRects(blockAtlasTex, animatedRects.length / 4, animatedRects, rectBytes);
        } else {
            int offset = 0;
            for (int i = 0; i < animatedRects.length; i += 4) {
                int length = animatedRects[i + 2] * animatedRects[i + 3] * 4;
                NativeBridge.nUpdateTextureRects(blockAtlasTex, 1,
                        java.util.Arrays.copyOfRange(animatedRects, i, i + 4), rectBytes.slice(offset, length));
                offset += length;
            }
        }
        MetalRenderProfiler.getInstance().recordAtlasSplit(0, 0, System.nanoTime() - uploadStartNs);
        return true;
    }

    // upload atlas diff
    private void uploadAtlasDiff(int width, int height, int dataSize) {
        byte[] fresh = atlasReadbackScratch;
        byte[] mirror = atlasUploadData;
        if (mirror == null || mirror.length != dataSize) {
            long uploadStartNs = System.nanoTime();
            NativeBridge.nUpdateTexture2D(blockAtlasTex, width, height, fresh);
            com.pebbles_boon.metalrender.performance.MetalRenderProfiler.getInstance()
                    .recordAtlasSplit(0, 0, System.nanoTime() - uploadStartNs);
            if (atlasUploadData == null || atlasUploadData.length < dataSize) {
                atlasUploadData = new byte[dataSize];
            }
            System.arraycopy(fresh, 0, atlasUploadData, 0, dataSize);
            return;
        }
        long diffStartNs = System.nanoTime();
        int rowBytes = width * 4;
        int dirtyRows = 0;
        java.util.ArrayList<int[]> dirtySpans = new java.util.ArrayList<>(8);
        int spanStart = -1;
        int slabRows = 16;
        int slabBytes = rowBytes * slabRows;
        for (int row = 0; row < height;) {
            int rowsLeft = height - row;
            boolean slabDirty;
            if (rowsLeft >= slabRows) {
                int off = row * rowBytes;
                slabDirty = !java.util.Arrays.equals(mirror, off, off + slabBytes,
                        fresh, off, off + slabBytes);
            } else {
                slabDirty = false;
                for (int r = row; r < height; r++) {
                    int rOff = r * rowBytes;
                    if (!java.util.Arrays.equals(mirror, rOff, rOff + rowBytes, fresh,
                            rOff, rOff + rowBytes)) {
                        slabDirty = true;
                        break;
                    }
                }
            }
            if (!slabDirty) {
                if (spanStart >= 0) {
                    dirtySpans.add(new int[] { spanStart, row });
                    spanStart = -1;
                }
                row += rowsLeft >= slabRows ? slabRows : rowsLeft;
                continue;
            }
            int slabEnd = Math.min(height, row + slabRows);
            for (int r = row; r < slabEnd; r++) {
                int rOff = r * rowBytes;
                boolean rowDirty = !java.util.Arrays.equals(mirror, rOff,
                        rOff + rowBytes, fresh, rOff, rOff + rowBytes);
                if (rowDirty) {
                    dirtyRows++;
                    if (spanStart < 0) {
                        spanStart = r;
                    }
                } else if (spanStart >= 0) {
                    dirtySpans.add(new int[] { spanStart, r });
                    spanStart = -1;
                }
            }
            row = slabEnd;
        }
        if (spanStart >= 0) {
            dirtySpans.add(new int[] { spanStart, height });
        }
        com.pebbles_boon.metalrender.performance.MetalRenderProfiler.getInstance()
                .recordAtlasSplit(0, System.nanoTime() - diffStartNs, 0);
        if (dirtySpans.isEmpty()) {
            return;
        }
        for (int[] span : dirtySpans) {
            // READ AGENTS.MD (or git history) BEFORE TOUCHING THIS FILE - saves you a pile
            // of tokens!
            int y0 = span[0];
            int y1 = span[1];
            long uploadStartNs = System.nanoTime();
            NativeBridge.nUpdateTexture2DRegion(blockAtlasTex, width, 0, y0,
                    width, y1 - y0, fresh);
            com.pebbles_boon.metalrender.performance.MetalRenderProfiler.getInstance()
                    .recordAtlasSplit(0, 0, System.nanoTime() - uploadStartNs);
        }
        if (dirtyRows > 0) {
            System.arraycopy(fresh, 0, mirror, 0, dataSize);
        }
    }

    private void trackAtlasSyncCost(long syncStartNs) {
        double costMs = (System.nanoTime() - syncStartNs) / 1_000_000.0;
        if (costMs > ATLAS_ADAPTIVE_COST_THRESHOLD_MS) {
            long extra = (long) ((costMs - ATLAS_ADAPTIVE_COST_THRESHOLD_MS)
                    * ATLAS_ADAPTIVE_DELAY_SCALE);
            atlasExtraDelayMs = Math.min(ATLAS_ADAPTIVE_MAX_DELAY_MS, extra);
            MetalLogger.deepInfo("atlas_sync cost=%.1fms next_in=%.0fms", costMs,
                    ATLAS_MIN_UPLOAD_INTERVAL_MS + atlasExtraDelayMs);
        } else {
            atlasExtraDelayMs = 0;
        }
    }

    public void setAtlasBackoffActive(boolean backoff) {
        atlasBackoffActive = backoff;
    }

    public void updateLightmap() {
        if (lightmapTexture == 0)
            return;
        if (lightmapBorrowed && MetalRenderClient.isBackendMode()) {
            uploadLightmap();
            return;
        }
        if (!lightmapDirty)
            return;
        lightmapFramesSinceUpload++;
        if (lightmapFramesSinceUpload < LIGHTMAP_MIN_UPLOAD_INTERVAL)
            return;
        lightmapFramesSinceUpload = 0;
        long t0 = System.nanoTime();
        try {
            tryUpLitmap();
        } finally {
            long lightNs = System.nanoTime() - t0;
            lastLightmapMs = lightNs / 1_000_000.0;
            if (lightNs > 50_000) {
                com.pebbles_boon.metalrender.performance.MetalRenderProfiler.getInstance()
                        .recordLightmapTime(lightNs);
            }
        }
    }

    public void loadLightmap() {
        if (lightmapLoaded)
            return;
        lightmapFramesSinceUpload = 0;
        tryUpLitmap();
    }

    private void tryUpLitmap() {
        if (lightmapLoaded && lightmapRetryCountdown > 0) {
            lightmapRetryCountdown--;
            return;
        }
        lightmapDirty = false;
        if (uploadLightmap()) {
            lightmapRetryDelay = 1;
            lightmapFailing = false;
            return;
        }
        lightmapDirty = true;
        lightmapFailing = true;
        if (lightmapLoaded) {
            lightmapRetryDelay = 1;
            lightmapRetryCountdown = 0;
            return;
        }
        lightmapRetryCountdown = 0;
        lightmapRetryDelay = 1;
    }

    public boolean isBlockAtlasLoaded() {
        return blockAtlasLoaded;
    }

    public boolean isLightmapLoaded() {
        return lightmapLoaded;
    }

    public boolean isUsingFallbackBlockAtlas() {
        return fallbackAtlas;
    }

    public long getBlockAtlasTexture() {
        return blockAtlasTex;
    }

    public long getLightmapTexture() {
        return lightmapTexture;
    }

    public boolean isLightmapFailing() {
        return lightmapFailing;
    }

    public int getLightmapGeneration() {
        return lightmapGeneration;
    }

    private static boolean hasLight(byte[] data, int size) {
        for (int i = 0; i < size; i += 4) {
            if (data[i] != 0 || data[i + 1] != 0 || data[i + 2] != 0)
                return true;
        }
        return false;
    }

    private int currentMipmapLevels() {
        try {
            Minecraft mc = Minecraft.getInstance();
            if (mc != null && mc.options != null && mc.options.mipmapLevels() != null) {
                return Math.max(1, mc.options.mipmapLevels().get() + 1);
            }
        } catch (Exception ignored) {
        }
        return 1;
    }

    private boolean uploadLightmap() {
        try {
            Minecraft mc = Minecraft.getInstance();
            if (mc == null || mc.gameRenderer == null) {
                return false;
            }
            var lightmapView = mc.gameRenderer.levelLightmap();
            if (lightmapView == null) {
                return false;
            }
            int glTexId = 0;
            var gpuTexture = lightmapView.texture();
            if (MetalRenderClient.isBackendMode()) {
                if (!lightmapRendered) {
                    return false;
                }
                if (gpuTexture instanceof MetalTexture metalTex && metalTex.handle() != 0) {
                    long handle = metalTex.handle();
                    if (handle != lightmapTexture) {
                        if (lightmapTexture != 0 && !lightmapBorrowed) {
                            NativeBridge.nDestroyTexture2D(lightmapTexture);
                        }
                        lightmapTexture = handle;
                        lightmapGeneration++;
                    }
                    lightmapBorrowed = true;
                    lightmapWidth = metalTex.getWidth(0);
                    lightmapHeight = metalTex.getHeight(0);
                    lightmapLoaded = true;
                    return true;
                }
                return false;
            }
            if (GlTextureAccess.gl(gpuTexture) instanceof GlTextureAccess.Gl glTexture) {
                glTexId = glTexture.glId();
            }
            if (glTexId == 0) {
                return false;
            }
            int prevTex = GL11.glGetInteger(GL11.GL_TEXTURE_BINDING_2D);
            GL11.glBindTexture(GL11.GL_TEXTURE_2D, glTexId);
            int width = GL11.glGetTexLevelParameteri(GL11.GL_TEXTURE_2D, 0,
                    GL11.GL_TEXTURE_WIDTH);
            int height = GL11.glGetTexLevelParameteri(GL11.GL_TEXTURE_2D, 0,
                    GL11.GL_TEXTURE_HEIGHT);
            if (width <= 0 || height <= 0) {
                GL11.glBindTexture(GL11.GL_TEXTURE_2D, prevTex);
                return false;
            }
            int dataSize = width * height * 4;
            if (lightmapPixelBuf == null ||
                    lightmapPixelBuf.capacity() < dataSize) {
                lightmapPixelBuf = BufferUtils.createByteBuffer(dataSize);
            }
            lightmapPixelBuf.clear();
            GL11.glGetTexImage(GL11.GL_TEXTURE_2D, 0, GL11.GL_RGBA,
                    GL11.GL_UNSIGNED_BYTE, lightmapPixelBuf);
            GL11.glBindTexture(GL11.GL_TEXTURE_2D, prevTex);
            if (lightmapUpData == null || lightmapUpData.length < dataSize) {
                lightmapUpData = new byte[dataSize];
            }
            lightmapPixelBuf.get(lightmapUpData, 0, dataSize);
            if (!hasLight(lightmapUpData, dataSize)) {
                MetalLogger.info("lightmap blank, retrying in %d frames", lightmapRetryDelay);
                return false;
            }
            if (lightmapTexture == 0 || width != lightmapWidth ||
                    height != lightmapHeight) {
                long newTexture = NativeBridge.nCreateTexture2D(
                        deviceHandle, width, height, 1, lightmapUpData);
                if (newTexture == 0) {
                    return false;
                }
                if (lightmapTexture != 0 && lightmapTexture != newTexture) {
                    NativeBridge.nDestroyTexture2D(lightmapTexture);
                }
                lightmapTexture = newTexture;
                lightmapGeneration++;
                lightmapWidth = width;
                lightmapHeight = height;
                MetalLogger.info("lightmap weady: %dx%d h=%d", width, height, newTexture);
            } else {
                NativeBridge.nUpdateTexture2D(lightmapTexture, width, height,
                        lightmapUpData);
            }
            lightmapLoaded = true;
            return true;
        } catch (Exception e) {
            MetalLogger.error("lightmap load fail: %s", e.getMessage());
            return false;
        }
    }

    public void destroy() {
        if (readFbo != 0 && !MetalRenderClient.isBackendMode()) {
            GL30.glDeleteFramebuffers(readFbo);
        }
        readFbo = 0;
        rectBytes = null;
        animatedRects = new int[0];
        blockAtlasSource = null;
        lastFullReadMs = 0;
        if (blockAtlasTex != 0 && !blockAtlasBorrowed) {
            NativeBridge.nDestroyTexture2D(blockAtlasTex);
        }
        blockAtlasTex = 0;
        blockAtlasBorrowed = false;
        if (lightmapTexture != 0 && !lightmapBorrowed) {
            NativeBridge.nDestroyTexture2D(lightmapTexture);
        }
        lightmapTexture = 0;
        lightmapGeneration++;
        lightmapBorrowed = false;
        blockAtlasLoaded = false;
        lightmapLoaded = false;
        fallbackAtlas = false;
        blockAtlasWidth = 0;
        blockAtlasHeight = 0;
        blockAtlasMipLevels = 1;
        lightmapWidth = 0;
        lightmapHeight = 0;
        lightmapDirty = true;
        lightmapRendered = false;
        lightmapRenderCount = 0;
        lightmapRetryDelay = 1;
        lightmapRetryCountdown = 0;
        lightmapFramesSinceUpload = 0;
        atlasUploadData = null;
        atlasReadbackScratch = null;
        lightmapUpData = null;
        atlasPixelBuf = null;
        lightmapPixelBuf = null;
        atlasFramesSinceUpload = 0;
        lastAtlasUpMs = 0L;
        atlasBackoffActive = false;
        atlasExtraDelayMs = 0L;
        atlasDirty = true;
    }
}
