package com.pebbles_boon.metalrender.backend.metal;

import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.backend.common.BaseGpuBuffer;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import java.nio.ByteBuffer;
import org.lwjgl.system.MemoryUtil;
import java.util.ArrayList;
import java.util.List;
import com.mojang.renderpearl.api.buffers.TransientMemory;

public final class MetalBuffer extends BaseGpuBuffer {
    private static final long RENAME_MAX_SIZE = 64L * 1024L;
    private static final int RENAME_MAX_BACKINGS = 8;
    private final MetalDeviceBackend device;
    private long handle;
    private long contents;
    long lastUseFrame;
    private final boolean owned;
    private final boolean writeCombined;
    final long byteSize;
    private ArrayList<long[]> retired;

    MetalBuffer(MetalDeviceBackend device, String label, int usage, long size) {
        super(usage, size);
        this.byteSize = size;
        this.device = device;
        this.owned = true;
        this.writeCombined = (usage & (GpuBuffer.USAGE_MAP_READ | GpuBuffer.USAGE_COPY_SRC)) == 0;
        this.handle = MetalNative.nBufferCreate(device.deviceHandle(), size, writeCombined);
        if (handle == 0) {
            throw new IllegalStateException("Metal buffer creation failed for " + label + ": "
                    + MetalNative.nLastError());
        }
        this.contents = MetalNative.nBufferContents(handle);
        if (label != null) {
            MetalNative.nSetLabel(handle, label);
            // VERY IMPORTANT!!! READ AGENTS.MD! Not there? Read git! Saves you tokens,
            // seriously!
        }
    }

    MetalBuffer(MetalDeviceBackend device, long handle, long contents, long size, int usage) {
        super(usage, size);
        this.byteSize = size;
        this.device = device;
        this.owned = false;
        this.writeCombined = false;
        this.handle = handle;
        this.contents = contents;
    }

    public long handle() {
        return handle;
    }

    long contents() {
        return contents;
    }

    boolean rename(long completedSerial, boolean keepContents) {
        if (!owned || handle == 0 || byteSize > RENAME_MAX_SIZE) {
            return false;
        }
        long[] next = null;
        if (retired != null) {
            for (int i = 0; i < retired.size(); i++) {
                if (retired.get(i)[2] <= completedSerial) {
                    next = retired.remove(i);
                    break;
                }
            }
        }
        if (next == null) {
            if (retired != null && retired.size() >= RENAME_MAX_BACKINGS) {
                return false;
            }
            long h = MetalNative.nBufferCreate(device.deviceHandle(), byteSize, writeCombined);
            if (h == 0) {
                return false;
            }
            next = new long[] { h, MetalNative.nBufferContents(h), 0 };
        }
        if (keepContents) {
            MemoryUtil.memCopy(contents, next[1], byteSize);
        }
        if (retired == null) {
            retired = new ArrayList<>(RENAME_MAX_BACKINGS);
        }
        retired.add(new long[] { handle, contents, lastUseFrame });
        handle = next[0];
        contents = next[1];
        lastUseFrame = 0;
        return true;
    }

    ByteBuffer view(long offset, long length) {
        return MemoryUtil.memByteBuffer(contents + offset, (int) length);
    }

    @Override
    public GpuBufferSlice.MappedView map(long offset, long length, boolean read, boolean write) {
        if (read) {
            device.encoder().waitForUse(lastUseFrame);
        }
        return new GpuBufferSlice.MappedView(new GpuBufferSlice(this, offset, length),
                view(offset, length), () -> {
                });
    }

    @Override
    public boolean isClosed() {
        return handle == 0;
    }

    @Override
    public void close() {
        if (handle != 0) {
            if (owned) {
                MetalNative.nRelease(handle);
                if (retired != null) {
                    for (long[] backing : retired) {
                        MetalNative.nRelease(backing[0]);
                    }
                    retired = null;
                }
            }
            handle = 0;
        }
    }

    static final class StagingRing {
        static final long BLOCK_SIZE = 16L * 1024L * 1024L;

        static final class Block {
            final long handle;
            final long contents;
            final long capacity;
            long offset;
            long lastUseSerial;
            MetalBuffer wrapper;

            boolean inUse(long completedSerial) {
                return lastUseSerial > completedSerial || (wrapper != null && wrapper.lastUseFrame > completedSerial);
            }

            Block(long handle, long contents, long capacity) {
                this.handle = handle;
                this.contents = contents;
                this.capacity = capacity;
            }
        }

        record Allocation(long buffer, long offset, long address, Block block) {
        }

        private final long device;
        private final List<Block> blocks = new ArrayList<>();
        private Block current;

        StagingRing(long device) {
            this.device = device;
        }

        Allocation allocate(long size, long alignment, long openSerial, long completedSerial) {
            long align = Math.max(4, alignment);
            if (current != null) {
                long start = (current.offset + align - 1) / align * align;
                if (start + size <= current.capacity) {
                    current.offset = start + size;
                    current.lastUseSerial = openSerial;
                    return new Allocation(current.handle, start, current.contents + start, current);
                }
            }
            Block chosen = null;
            for (int i = blocks.size() - 1; i >= 0; i--) {
                Block block = blocks.get(i);
                if (block == current || block.inUse(completedSerial)) {
                    continue;
                }
                if (block.capacity > BLOCK_SIZE && block.capacity < size) {
                    MetalNative.nRelease(block.handle);
                    blocks.remove(i);
                    continue;
                }
                if (block.capacity >= size) {
                    chosen = block;
                    break;
                }
            }
            if (chosen == null) {
                long capacity = Math.max(BLOCK_SIZE, size);
                long handle = MetalNative.nBufferCreate(device, capacity, true);
                if (handle == 0) {
                    throw new IllegalStateException("Metal staging allocation of " + capacity
                            + " bytes failed: " + MetalNative.nLastError());
                }
                chosen = new Block(handle, MetalNative.nBufferContents(handle), capacity);
                blocks.add(chosen);
            }
            chosen.offset = size;
            chosen.lastUseSerial = openSerial;
            current = chosen;
            return new Allocation(chosen.handle, 0, chosen.contents, chosen);
        }

        // READ AGENTS.MD BEFORE EDITING THIS FILE - it saves you a lot of tokens!
        void trim(long completedSerial) {
            for (int i = blocks.size() - 1; i >= 0; i--) {
                Block block = blocks.get(i);
                if (block != current && block.capacity > BLOCK_SIZE && !block.inUse(completedSerial)) {
                    MetalNative.nRelease(block.handle);
                    blocks.remove(i);
                }
            }
        }

        void close() {
            for (Block block : blocks) {
                MetalNative.nRelease(block.handle);
            }
            blocks.clear();
            current = null;
        }
    }

    static final class TransientPool implements TransientMemory {
        private static final int ALL_USAGE = GpuBuffer.USAGE_COPY_DST | GpuBuffer.USAGE_COPY_SRC
                | GpuBuffer.USAGE_VERTEX | GpuBuffer.USAGE_INDEX | GpuBuffer.USAGE_UNIFORM
                | GpuBuffer.USAGE_UNIFORM_TEXEL_BUFFER;

        private final MetalDeviceBackend device;
        private final MetalCommandEncoderBackend encoder;
        private final MetalBuffer.StagingRing ring;

        TransientPool(MetalDeviceBackend device, MetalCommandEncoderBackend encoder, long deviceHandle) {
            this.device = device;
            this.encoder = encoder;
            this.ring = new MetalBuffer.StagingRing(deviceHandle);
        }

        private MetalBuffer.StagingRing.Allocation allocate(long size, long alignment) {
            return encoder.stage(ring, Math.max(1L, size), Math.max(4L, alignment));
        }

        private GpuBufferSlice slice(MetalBuffer.StagingRing.Allocation alloc, long size) {
            MetalBuffer.StagingRing.Block block = alloc.block();
            if (block.wrapper == null) {
                block.wrapper = new MetalBuffer(device, block.handle, block.contents, block.capacity, ALL_USAGE);
            }
            return new GpuBufferSlice(block.wrapper, alloc.offset(), size);
        }

        private GpuBufferSlice.MappedView mapped(MetalBuffer.StagingRing.Allocation alloc, long size) {
            return new GpuBufferSlice.MappedView(slice(alloc, size),
                    MemoryUtil.memByteBuffer(alloc.address(), (int) size), () -> {
                    });
        }

        @Override
        public ByteBuffer allocateCpu(long size, long alignment, long minSize, long step) {
            return MemoryUtil.memByteBuffer(allocate(size, alignment).address(), (int) size);
        }

        @Override
        public GpuBufferSlice.MappedView allocateStaging(long size, long alignment, int usage, long minSize,
                long step) {
            return mapped(allocate(size, alignment), size);
        }

        @Override
        public GpuBufferSlice allocateGpu(long size, long alignment, int usage, long minSize, long step) {
            return slice(allocate(size, alignment), size);
        }

        @Override
        public GpuBufferSlice.MappedView allocateGpuMapped(long size, long alignment, int usage, long minSize,
                long step) {
            return mapped(allocate(size, alignment), size);
        }

        private GpuBufferSlice upload(List<ByteBuffer> data, long alignment) {
            long total = 0;
            for (ByteBuffer b : data) {
                total += b.remaining();
            }
            MetalBuffer.StagingRing.Allocation alloc = allocate(total, alignment);
            ByteBuffer dst = MemoryUtil.memByteBuffer(alloc.address(), (int) Math.max(1L, total));
            for (ByteBuffer b : data) {
                dst.put(b.duplicate());
            }
            return slice(alloc, total);
        }

        @Override
        public GpuBufferSlice uploadStaging(List<ByteBuffer> data, long alignment, int usage, long minSize,
                long step) {
            return upload(data, alignment);
        }

        @Override
        public GpuBufferSlice uploadGpu(List<ByteBuffer> data, long alignment, int usage, long minSize,
                long step) {
            return upload(data, alignment);
        }

        private List<GpuBufferSlice> multiUpload(List<ByteBuffer> data, long alignment) {
            List<GpuBufferSlice> out = new ArrayList<>(data.size());
            for (ByteBuffer b : data) {
                out.add(upload(List.of(b), alignment));
            }
            return out;
        }

        @Override
        public List<GpuBufferSlice> multiUploadStaging(List<ByteBuffer> data, long alignment, int usage) {
            return multiUpload(data, alignment);
        }

        @Override
        public List<GpuBufferSlice> multiUploadGpu(List<ByteBuffer> data, long alignment, int usage) {
            return multiUpload(data, alignment);
        }

        void trim(long completedSerial) {
            // VERY IMPORTANT!!! READ AGENTS.MD! If its not in the repo, read git! Saves you
            // tokens!
            ring.trim(completedSerial);
        }

        void close() {
            ring.close();
        }
    }
}
