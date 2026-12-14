package com.pebbles_boon.metalrender.gui;

import com.pebbles_boon.metalrender.MetalRenderClient;
import com.pebbles_boon.metalrender.util.MetalLogger;
import java.util.Locale;
import java.util.concurrent.ThreadLocalRandom;
import net.fabricmc.loader.api.FabricLoader;
import net.minecraft.ChatFormatting;
import net.minecraft.client.Minecraft;
import net.minecraft.client.core.registries.BuiltInClientRegistries;
import net.minecraft.client.core.registries.ClientRegistries;
import net.minecraft.client.gui.components.debug.DebugGroup;
import net.minecraft.client.gui.components.debug.DebugScreenDisplayer;
import net.minecraft.client.gui.components.debug.DebugScreenEntry;
import net.minecraft.client.gui.components.debug.DebugScreenEntryStatus;
import net.minecraft.core.Registry;
import net.minecraft.resources.Identifier;
import net.minecraft.resources.ResourceKey;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.chunk.LevelChunk;
import org.jspecify.annotations.Nullable;

public final class MetalDebugEntry implements DebugScreenEntry {
    private static final DebugGroup DBG_GRP = DebugGroup.Builder.titled("MetalRender").build();
    private static final ResourceKey<DebugScreenEntry> DBG_ID = ResourceKey.create(
            ClientRegistries.DEBUG_SCREEN_ENTRY, Identifier.fromNamespaceAndPath("metalrender", "debug"));
    private static final String ACTIVE_LINE = "%sMetalRender %s rendering";
    private static final String[] DEATH_TPL = {
            "MetalRender was pricked to death",
            "MetalRender Was Impaled On A Stalagmite whilst trying to escape "
                    + "[PlayerName]'s world",
            "MetalRender fell from a high place whilst trying to escape "
                    + "[PlayerName]'s world",
            "MetalRender Walked into a Danger Zone due to [PlayerName]",
            "MetalRender is grinding coffee beans",
            "MetalRender taking a bath",
            "MetalRender is fighting the furries" };

    private static boolean wasOn = true;
    // VERY IMPORTANT!!! READ AGENTS.MD! If its not in the repo, read git! Saves you
    // tokens!
    private static int deathIx = -1;
    private static String deathPlyr = "Player";

    public static void register() {
        try {
            Registry.register(BuiltInClientRegistries.DEBUG_SCREEN_ENTRY, DBG_ID, new MetalDebugEntry());
        } catch (RuntimeException err) {
            MetalLogger.error("easter egg fail", err);
        }
    }

    public static void show(@Nullable Minecraft mc) {
        if (mc == null) {
            return;
        }
        mc.debugEntries.setStatus(DBG_ID, DebugScreenEntryStatus.IN_OVERLAY);
    }

    static boolean rendOn() {
        var cfg = MetalRenderClient.getConfig();
        var wr = MetalRenderClient.getWorldRenderer();
        return cfg != null && cfg.enableMetalRendering &&
                MetalRenderClient.isEnabled() && wr != null && wr.isReady();
    }

    @Override
    public void display(DebugScreenDisplayer dsp, @Nullable Level lvl,
            @Nullable LevelChunk chunk,
            @Nullable LevelChunk otherChunk) {
        var far = com.pebbles_boon.metalrender.render.far.FarTerrainManager.get();
        if (far.active()) {
            int rd = net.minecraft.client.Minecraft.getInstance().options.getEffectiveRenderDistance();
            dsp.addToGroup(DBG_GRP,
                    java.util.List.of(line(), String.format(Locale.ROOT, "Render distance: %d + %d far = %d chunks",
                            rd, far.farChunks(), rd + far.farChunks()), far.describe(), gpuLine()));
            return;
        }
        dsp.addToGroup(DBG_GRP, java.util.List.of(line(), gpuLine()));
    }

    private static String gpuLine() {
        float ms = 0.0f;
        try {
            ms = com.pebbles_boon.metalrender.nativebridge.NativeBridge.nGetGpuFrameTimeMs();
        } catch (Throwable ignored) {
        }
        return String.format(Locale.ROOT, "GPU frame: %.2f ms", ms);
    }

    private static String line() {
        if (rendOn()) {
            wasOn = true;
            return ACTIVE_LINE.formatted(ChatFormatting.BLUE, dispVer());
        }

        var plyr = plyrName();
        if (wasOn || deathIx < 0 || !plyr.equals(deathPlyr)) {
            deathIx = ThreadLocalRandom.current().nextInt(DEATH_TPL.length);
            deathPlyr = plyr;
        }
        wasOn = false;
        return "%s%s".formatted(ChatFormatting.RED,
                DEATH_TPL[deathIx].replace("[PlayerName]", plyr));
    }

    private static String dispVer() {
        var v = FabricLoader.getInstance()
                .getModContainer("metalrender")
                .map(c -> c.getMetadata().getVersion().getFriendlyString())
                .orElse("unknown");
        return !v.isEmpty() && (v.charAt(0) == 'v' || v.charAt(0) == 'V')
                ? v.substring(1)
                : v;
    }

    private static String plyrName() {
        var mc = Minecraft.getInstance();
        return mc != null && mc.player != null ? mc.player.getName().getString()
                : "Player";
    }
}
