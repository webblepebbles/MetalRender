package com.pebbles_boon.metalrender.mixins;

import com.pebbles_boon.metalrender.config.MetalRenderConfig;
import com.pebbles_boon.metalrender.render.GuiAreaIndex;
import java.util.ArrayList;
import java.util.IdentityHashMap;
import java.util.List;
import net.minecraft.client.gui.navigation.ScreenRectangle;
import net.minecraft.client.renderer.state.gui.GuiRenderState;
import net.minecraft.client.renderer.state.gui.ScreenArea;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

@Mixin(GuiRenderState.class)
public class GuiRenderStateMixin {
    @Unique
    private static final boolean metalrender$GUI_INDEX = MetalRenderConfig.getBool("metalrender.guiOverlapIndex", true);
    @Unique
    private static final int metalrender$MIN_ELEMENTS = 32;
    @Unique
    private final IdentityHashMap<List<?>, GuiAreaIndex> metalrender$indexes = new IdentityHashMap<>();
    @Unique
    private final ArrayList<GuiAreaIndex> metalrender$pool = new ArrayList<>();

    @Inject(method = "reset", at = @At("HEAD"), require = 0)
    private void metalrender$clearIndexes(CallbackInfo ci) {
        for (GuiAreaIndex index : metalrender$indexes.values()) {
            index.reset();
            metalrender$pool.add(index);
        }
        metalrender$indexes.clear();
    }

    @Inject(method = "hasIntersection", at = @At("HEAD"), cancellable = true, require = 0)
    private void metalrender$indexedIntersection(ScreenRectangle rect, List<? extends ScreenArea> elements,
            CallbackInfoReturnable<Boolean> cir) {
        if (!metalrender$GUI_INDEX || elements == null || elements.size() < metalrender$MIN_ELEMENTS) {
            return;
        }
        GuiAreaIndex index = metalrender$indexes.get(elements);
        if (index == null) {
            index = metalrender$pool.isEmpty() ? new GuiAreaIndex()
                    : metalrender$pool.remove(metalrender$pool.size() - 1);
            metalrender$indexes.put(elements, index);
        }
        Boolean hit = index.intersectsAny(rect, elements);
        if (hit != null) {
            cir.setReturnValue(hit);
        }
    }
}
