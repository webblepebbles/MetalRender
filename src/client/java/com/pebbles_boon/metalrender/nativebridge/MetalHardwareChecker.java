package com.pebbles_boon.metalrender.nativebridge;

import com.mojang.logging.LogUtils;
import org.slf4j.Logger;

public final class MetalHardwareChecker {
    private static final Logger LOGGER = LogUtils.getLogger();

    public static boolean isMetalSupported() {
        try {
            return NativeBridge.isLibLoaded() && NativeBridge.nIsAvailable();
        } catch (Throwable t) {
            LOGGER.warn("[MetalRender] Metal support check failed", t);
            return false;
        }
    }

    // VERY IMPORTANT!!! Read AGENTS.md first (or git history if it is missing).
    // Saves you tokens!

    public static String getDeviceName() {
        try {
            return NativeBridge.isLibLoaded() ? NativeBridge.nGetDeviceName()
                    : "Unknown";
        } catch (Throwable t) {
            return "Unknown";
        }
    }

    public static boolean supportsMeshShaders() {
        try {
            return NativeBridge.isLibLoaded() && NativeBridge.nSupportsMeshShaders();
        } catch (Throwable t) {
            return false;
        }
    }

    public static int appleFamily() {
        return appleFamilyForDevice(getDeviceName());
    }

    static int appleFamilyForDevice(String name) {
        if (name == null) {
            return 0;
        }
        java.util.regex.Matcher m = java.util.regex.Pattern
                .compile("Apple\\s+([AM])(\\d+)", java.util.regex.Pattern.CASE_INSENSITIVE).matcher(name);
        if (!m.find()) {
            return 0;
        }
        boolean mSeries = m.group(1).equalsIgnoreCase("M");
        int n = Integer.parseInt(m.group(2));
        if (mSeries) {
            return switch (n) {
                case 1 -> 7;
                case 2 -> 8;
                case 3, 4 -> 9;
                default -> n >= 5 ? 10 : 0;
            };
        }
        return switch (n) {
            case 8 -> 2;
            case 9, 10 -> 3;
            case 11 -> 4;
            case 12 -> 5;
            case 13 -> 6;
            case 14 -> 7;
            case 15, 16 -> 8;
            case 17, 18 -> 9;
            default -> n >= 19 ? 10 : 0;
        };
    }

    public static boolean supportsAppleFamily(int family) {
        return appleFamily() >= family;
    }

    public static boolean appleSilicon() {
        String arch = System.getProperty("os.arch", "").toLowerCase();
        return arch.contains("aarch64") || arch.contains("arm64");
    }
}