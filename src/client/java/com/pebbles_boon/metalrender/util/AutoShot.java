package com.pebbles_boon.metalrender.util;

import java.nio.file.Path;
import net.fabricmc.fabric.api.client.event.lifecycle.v1.ClientTickEvents;
import net.minecraft.client.Minecraft;
import net.minecraft.client.Screenshot;

public final class AutoShot {
    private static final String DIR = System.getenv("METALRENDER_AUTOSHOT");
    private static int ticks;
    private static boolean done;

    private AutoShot() {
    }

    public static void register() {
        if (DIR == null || DIR.isEmpty()) {
            return;
        }
        ClientTickEvents.END_CLIENT_TICK.register(AutoShot::tick);
    }

    private static void tick(Minecraft mc) {
        if (done || mc.level == null || mc.player == null) {
            return;
        }
        ticks++;
        mc.options.pauseOnLostFocus = false;
        String endCmd = System.getenv("METALRENDER_AUTOSHOT_TP");
        if (endCmd != null && !endCmd.isEmpty()) {
            if (ticks == 60) {
                mc.player.connection.sendCommand("gamemode spectator");
            }
            if (ticks == 80) {
                mc.player.connection.sendCommand(endCmd);
            }
        }
        if (ticks == 200) {
            try {
                mc.player.getInventory().setItem(0, new net.minecraft.world.item.ItemStack(net.minecraft.world.item.Items.DIAMOND_SWORD));
                mc.player.getInventory().setItem(1, new net.minecraft.world.item.ItemStack(net.minecraft.world.item.Items.GRASS_BLOCK, 16));
                mc.player.getInventory().setItem(2, new net.minecraft.world.item.ItemStack(net.minecraft.world.item.Items.APPLE, 4));
            } catch (Throwable t) {
                MetalLogger.warn("autoshot items failed: %s", t.toString());
            }
        }
        if (ticks > 380 && ticks < 430 && ticks % 10 == 0) {
            mc.setScreenAndShow(null);
        }
        if (ticks == 430) {
            try {
                Path dir = Path.of(DIR);
                java.nio.file.Files.createDirectories(dir);
                java.nio.file.Files.createDirectories(dir.resolve("atlas"));
                mc.getAtlasManager().dumpAllSprites(dir.resolve("atlas"));
                var blocks = com.pebbles_boon.metalrender.render.GlTextureAccess.atlas(net.minecraft.client.renderer.texture.TextureAtlas.LOCATION_BLOCKS);
                if (blocks != null) {
                    blocks.getTexture().dumpContents(net.minecraft.client.renderer.texture.TextureAtlas.LOCATION_BLOCKS, dir.resolve("atlas"));
                }
                var items = com.pebbles_boon.metalrender.render.GlTextureAccess.atlas(net.minecraft.client.renderer.texture.TextureAtlas.LOCATION_ITEMS);
                if (items != null) {
                    items.getTexture().dumpContents(net.minecraft.client.renderer.texture.TextureAtlas.LOCATION_ITEMS, dir.resolve("atlas"));
                }
                Screenshot.grab(mc, false);
            } catch (Throwable t) {
                MetalLogger.warn("autoshot failed: %s", t.toString());
            }
        }
        if (ticks == 480) {
            done = true;
            mc.stop();
        }
    }
}
