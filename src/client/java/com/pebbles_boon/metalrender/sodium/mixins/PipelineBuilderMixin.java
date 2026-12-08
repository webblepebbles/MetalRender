package com.pebbles_boon.metalrender.sodium.mixins;

import com.mojang.blaze3d.pipeline.PipelineBuilder;
import com.mojang.blaze3d.pipeline.RenderPipeline;
import com.pebbles_boon.metalrender.backend.metal.FamilyTable;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

@Mixin(PipelineBuilder.class)
public class PipelineBuilderMixin {
    @Inject(method = "compilePipeline(Lcom/mojang/blaze3d/pipeline/RenderPipeline;"
            + "Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout$Subpass;"
            + "Lcom/mojang/blaze3d/pipeline/ShaderSource;)"
            + "Lcom/mojang/renderpearl/api/pipeline/CompiledRenderPipeline$Pending;",
            at = @At("HEAD"), require = 0)
    private void metalrender$recordPipeline(RenderPipeline pipeline,
            com.mojang.renderpearl.api.pipeline.RenderPassLayout.Subpass subpass,
            com.mojang.blaze3d.pipeline.ShaderSource source,
            CallbackInfoReturnable<com.mojang.renderpearl.api.pipeline.CompiledRenderPipeline.Pending> cir) {
        FamilyTable.register(pipeline);
    }

    @Inject(method = "compilePipeline(Lcom/mojang/blaze3d/pipeline/RenderPipeline;"
            + "Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout$Subpass;"
            + "Lcom/mojang/blaze3d/pipeline/ShaderSource;Ljava/util/concurrent/Executor;)"
            + "Ljava/util/concurrent/CompletableFuture;",
            at = @At("HEAD"), require = 0)
    private void metalrender$recordPipelineAsync(RenderPipeline pipeline,
            com.mojang.renderpearl.api.pipeline.RenderPassLayout.Subpass subpass,
            com.mojang.blaze3d.pipeline.ShaderSource source, java.util.concurrent.Executor executor,
            CallbackInfoReturnable<java.util.concurrent.CompletableFuture<com.mojang.renderpearl.api.pipeline.CompiledRenderPipeline.Pending>> cir) {
        FamilyTable.register(pipeline);
    }
}
