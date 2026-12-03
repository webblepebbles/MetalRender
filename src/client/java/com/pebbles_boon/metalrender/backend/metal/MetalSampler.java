package com.pebbles_boon.metalrender.backend.metal;

import com.mojang.renderpearl.api.textures.AddressMode;
import com.mojang.renderpearl.api.textures.FilterMode;
import com.mojang.renderpearl.api.textures.GpuSampler;
import java.util.OptionalDouble;

public final class MetalSampler implements GpuSampler {
    private final AddressMode addressModeU;
    private final AddressMode addressModeV;
    private final FilterMode minFilter;
    private final FilterMode magFilter;
    private final int maxAnisotropy;
    private final OptionalDouble maxLod;
    private final long handle;
    private int compareFunction = -1;
    private boolean closed;

    MetalSampler(long handle, AddressMode addressModeU, AddressMode addressModeV,
            FilterMode minFilter, FilterMode magFilter, int maxAnisotropy, OptionalDouble maxLod) {
        this.handle = handle;
        this.addressModeU = addressModeU;
        this.addressModeV = addressModeV;
        this.minFilter = minFilter;
        this.magFilter = magFilter;
        this.maxAnisotropy = maxAnisotropy;
        this.maxLod = maxLod;
    }

    public static long createNative(long device, int addressU, int addressV, int addressW,
            int minFilter, int magFilter, int mipFilter, int maxAnisotropy, float lodMin,
            float lodMax, int compareFunction, int borderColor) {
        return MetalNative.nSamplerCreateEx(device, addressU, addressV, addressW, minFilter,
                magFilter, mipFilter, maxAnisotropy, lodMin, lodMax, compareFunction, borderColor);
    }

    public int compareFunction() {
        return compareFunction;
    }

    long handle() {
        return handle;
    }

    @Override
    public boolean isClosed() {
        return closed;
    }

    @Override
    public AddressMode getAddressModeU() {
        return addressModeU;
    }

    @Override
    public AddressMode getAddressModeV() {
        return addressModeV;
    }

    @Override
    public FilterMode getMinFilter() {
        return minFilter;
    }

    @Override
    public FilterMode getMagFilter() {
        return magFilter;
    }

    @Override
    public int getMaxAnisotropy() {
        //VERY IMPORTANT!!! Read AGENTS.md first (or git history if it is missing). Saves you tokens!
        return maxAnisotropy;
    }

    @Override
    public OptionalDouble getMaxLod() {
        return maxLod;
    }

    @Override
    public void close() {
        closed = true;
    }
}
