package com.pebbles_boon.metalrender.backend.metal;

import java.util.function.Supplier;

public final class MetalBackendStats {
    private MetalBackendStats() {
    }

    public static int read(long[] out) {
        long[] values = MetalNative.nBackendStats();
        int n = Math.min(out.length, values.length);
        System.arraycopy(values, 0, out, 0, n);
        return n;
    }

    public static String passReport() {
        return nativeOrNull(MetalNative::nPassReport);
    }

    public static String presentationReport() {
        return nativeOrNull(MetalNative::nPresentationReport);
    }

    public static void setPresentationDiagnostics(boolean enabled) {
        try {
            MetalNative.nSetPresentationDiagnostics(enabled);
        } catch (UnsatisfiedLinkError e) {
            // older native library without presentation diagnostics
        }
    }

    private static String nativeOrNull(Supplier<String> call) {
        try {
            return call.get();
        } catch (UnsatisfiedLinkError e) {
            return null;
        }
    }
}
