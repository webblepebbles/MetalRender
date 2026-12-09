package com.pebbles_boon.metalrender.sodium.mixins;

import com.mojang.renderpearl.api.pipeline.CompiledRenderPipeline;
import com.mojang.renderpearl.api.pipeline.RenderPipeline;
import com.mojang.renderpearl.api.pipeline.ShaderSource;
import com.mojang.renderpearl.frontend.shaders.PipelineBuilder;
import com.pebbles_boon.metalrender.backend.metal.FamilyTable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.Executor;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

@Mixin(PipelineBuilder.class)
public class PipelineBuilderMixin {
    @Inject(method = "compilePipeline(Lcom/mojang/renderpearl/api/pipeline/RenderPipeline;"
            + "Lcom/mojang/renderpearl/api/pipeline/ShaderSource;Ljava/util/concurrent/Executor;)"
            + "Ljava/util/concurrent/CompletableFuture;",
            at = @At("HEAD"), require = 0)
    private void metalrender$recordPipelineAsync(RenderPipeline pipeline, ShaderSource source, Executor executor,
            CallbackInfoReturnable<CompletableFuture<CompiledRenderPipeline.Pending>> cir) {
        FamilyTable.register(pipeline);
    }
}
