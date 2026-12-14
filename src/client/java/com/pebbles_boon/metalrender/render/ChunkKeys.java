package com.pebbles_boon.metalrender.render;

final class ChunkKeys {
    private ChunkKeys() {
    }

    static long packChunkKey(int cx, int cy, int cz) {
        return ((long) (cx & 0x3FFFFF) << 42) | ((long) (cy & 0xFFFFF) << 22) |
                (cz & 0x3FFFFF);
    }

    static int unpackChunkX(long key) {
        int chunkX = (int) ((key >> 42) & 0x3FFFFF);
        if ((chunkX & 0x200000) != 0) {
            chunkX |= ~0x3FFFFF;
        }
        return chunkX;
    }

    static int unpackChunkY(long key) {
        int chunkY = (int) ((key >> 22) & 0xFFFFF);
        if ((chunkY & 0x80000) != 0) {
            chunkY |= ~0xFFFFF;
        }
        return chunkY;
    }

    static int unpackChunkZ(long key) {
        int chunkZ = (int) (key & 0x3FFFFF);
        if ((chunkZ & 0x200000) != 0) {
            chunkZ |= ~0x3FFFFF;
        }
        return chunkZ;
    }
}
