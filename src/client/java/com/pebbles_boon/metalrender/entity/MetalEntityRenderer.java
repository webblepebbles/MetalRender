package com.pebbles_boon.metalrender.entity;

import com.pebbles_boon.metalrender.render.GlTextureAccess;
import com.mojang.blaze3d.vertex.PoseStack;
import com.pebbles_boon.metalrender.MetalRenderClient;
import com.pebbles_boon.metalrender.backend.MetalRenderer;
import com.pebbles_boon.metalrender.config.MetalRenderConfig;
import com.pebbles_boon.metalrender.nativebridge.NativeBridge;
import com.pebbles_boon.metalrender.nativebridge.ResidencySetManager;
import com.pebbles_boon.metalrender.render.CapturedMatrices;
import com.pebbles_boon.metalrender.util.MetalLogger;
import java.lang.reflect.Field;
import java.lang.reflect.Method;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.ArrayList;
import java.util.HashMap;
import net.minecraft.client.Camera;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.entity.EntityRenderDispatcher;
import net.minecraft.client.renderer.entity.EntityRenderer;
import net.minecraft.client.renderer.entity.LivingEntityRenderer;
import net.minecraft.client.renderer.entity.state.EntityRenderState;
import net.minecraft.client.renderer.entity.state.LivingEntityRenderState;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.client.renderer.state.level.BlockBreakingRenderState;
import net.minecraft.client.renderer.texture.AbstractTexture;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.core.BlockPos;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.resources.Identifier;
import net.minecraft.util.Mth;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.entity.LivingEntity;
import net.minecraft.world.entity.item.ItemEntity;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.phys.Vec3;
import org.joml.Matrix4f;
import org.joml.Quaternionf;
import org.joml.Vector3f;
import org.lwjgl.BufferUtils;
import org.lwjgl.opengl.GL11;

public class MetalEntityRenderer {
    private static final int ENTITY_VERTEX_STRIDE = 32;
    private static final int MAX_BATCH_VERTICES = 262144;
    private static final int MAX_ENTITIES_PER_FRAME = 512;
    private static final int SUBMERGED_HOLD_FRAMES = 20;
    private static final int TEXTURE_CACHE_SIZE = 2048;
    private static final long TEXTURE_UNCACHED = Long.MIN_VALUE;
    private static final Identifier FIRE_SPRITE_0 = Identifier.fromNamespaceAndPath("minecraft", "block/fire_0");
    private static final Identifier FIRE_SPRITE_1 = Identifier.fromNamespaceAndPath("minecraft", "block/fire_1");

    private long device;
    private boolean active;
    private int frameCount;
    private long lastEntityLogTime;
    private int captureCallsPerSec;
    private int renderCallsPerSec;
    private int entitiesCapturedPerSec;
    private final ByteBuffer vertexStagingBuffer;
    private final long[] vbufs = new long[3];
    private int vtxCount;
    private long cachedEntityPipeline;
    private boolean residencySetsInitialized;
    private final MetalVertexConsumer metalVertexConsumer;
    private final ArrayList<EntityDrawCommand> pendingDrawPool = new ArrayList<>();
    private int pendingDrawCount;
    private final ArrayList<CapturedEntity> capturedEntityPool = new ArrayList<>();
    private int count;
    private final HashMap<Integer, Integer> submergedHoldFrames = new HashMap<>();
    private final long[] textureCache = new long[TEXTURE_CACHE_SIZE];
    private final PoseStack matrixStack = new PoseStack();
    private final CameraRenderState reusableCameraRenderState = new CameraRenderState();
    private final Vector3f[] overlayCorners = { new Vector3f(), new Vector3f(),
            new Vector3f(), new Vector3f() };
    private MetalRenderCommandQueue reusableCmdQueue;

    public MetalEntityRenderer() {
        vertexStagingBuffer = ByteBuffer.allocateDirect(MAX_BATCH_VERTICES * ENTITY_VERTEX_STRIDE)
                .order(ByteOrder.nativeOrder());
        metalVertexConsumer = new MetalVertexConsumer(vertexStagingBuffer, MAX_BATCH_VERTICES);
        java.util.Arrays.fill(textureCache, TEXTURE_UNCACHED);
        MetalLogger.info("entity wendewer weady");
    }

    public void setup(long device, long pipeline) {
        this.device = device;
        if (device != 0) {
            for (int i = 0; i < 3; i++) {
                vbufs[i] = NativeBridge.nCreateBuffer(
                        device, MAX_BATCH_VERTICES * ENTITY_VERTEX_STRIDE, 0);
            }
            if (!residencySetsInitialized) {
                ResidencySetManager.initialize(device);
                residencySetsInitialized = true;
            }
            MetalLogger.info("entity wendewer: dev=%d vb0=%d vb1=%d vb2=%d",
                    device, vbufs[0], vbufs[1], vbufs[2]);
        }
    }

    public void setActive(boolean active) {
        this.active = active;
    }

    public boolean isActive() {
        return active;
    }

    public void captureEntity(Entity entity, float delta, Matrix4f model) {
        if (!active || entity == null || count >= MAX_ENTITIES_PER_FRAME) {
            return;
        }
        entitiesCapturedPerSec++;
        captureCallsPerSec++;

        CapturedEntity captured;
        if (count < capturedEntityPool.size()) {
            captured = capturedEntityPool.get(count);
        } else {
            captured = new CapturedEntity();
            capturedEntityPool.add(captured);
        }

        captured.entity = entity;
        captured.tickDelta = delta;
        captured.modelMatrix.set(model);
        captured.glTextureId = 0;
        captured.light = 0x00F000F0;
        captured.overlayStartVertex = -1;
        captured.overlayVertexCount = 0;
        captured.overlayTextureId = 0;
        captured.isHurt = entity instanceof LivingEntity living && living.hurtTime > 0;
        captured.hurtFactor = captured.isHurt ? ((LivingEntity) entity).hurtTime / 10.0f : 0.0f;

        boolean submergedNow = entity.isUnderWater() || entity.isInWater();
        int entityId = entity.getId();
        if (submergedNow) {
            submergedHoldFrames.put(entityId, SUBMERGED_HOLD_FRAMES);
            captured.isSubmerged = true;
        } else {
            Integer holdFrames = submergedHoldFrames.get(entityId);
            if (holdFrames != null && holdFrames > 0) {
                captured.isSubmerged = true;
                if (holdFrames == 1) {
                    submergedHoldFrames.remove(entityId);
                } else {
                    submergedHoldFrames.put(entityId, holdFrames - 1);
                }
            } else {
                submergedHoldFrames.remove(entityId);
                captured.isSubmerged = false;
            }
        }

        count++;
    }

    public void buildMeshes(long ctx, java.util.List<BlockBreakingRenderState> breakingStates,
            java.util.List<net.minecraft.client.renderer.blockentity.state.BlockEntityRenderState> blockEntityStates) {
        if (!active || ctx == 0 || device == 0) {
            return;
        }
        metalVertexConsumer.reset();
        vtxCount = 0;
        pendingDrawCount = 0;

        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.level == null) {
            return;
        }

        EntityRenderDispatcher renderDispatcher = mc.getEntityRenderDispatcher();
        if (renderDispatcher == null) {
            return;
        }

        Camera camera = mc.gameRenderer.mainCamera();
        double camX;
        double camY;
        double camZ;
        if (camera != null && camera.isInitialized()) {
            Vec3 cameraPos = camera.position();
            camX = cameraPos.x;
            camY = cameraPos.y;
            camZ = cameraPos.z;
        } else if (CapturedMatrices.isValid()) {
            camX = CapturedMatrices.getCamX();
            camY = CapturedMatrices.getCamY();
            camZ = CapturedMatrices.getCamZ();
        } else {
            camX = 0.0;
            camY = 0.0;
            camZ = 0.0;
        }

        float delta = mc.getDeltaTracker().getGameTimeDeltaPartialTick(true);
        int drawn = 0;
        int modelCaptures = 0;
        int boxFallbacks = 0;

        for (int entityIndex = 0; entityIndex < count; entityIndex++) {
            CapturedEntity captured = capturedEntityPool.get(entityIndex);
            Entity entity = captured.entity;
            if (entity == null || entity.isRemoved()) {
                continue;
            }

            int startVertex = metalVertexConsumer.getVertexCount();
            boolean usedModel = false;
            try {
                usedModel = renderEntityModel(entity, captured, renderDispatcher, camX,
                        camY, camZ, delta);
            } catch (Throwable e) {
                if (frameCount < 5) {
                    MetalLogger.warn("entity wendewer fail %s: %s",
                            entity.getType().toString(), e.getMessage());
                }
            }

            if (!usedModel || metalVertexConsumer.getVertexCount() == startVertex) {
                if (entity instanceof ItemEntity itemEntity) {
                    boolean rendered = renderItemEntity(itemEntity, captured, camX, camY, camZ, delta);
                    if (rendered) {
                        if (metalVertexConsumer.getVertexCount() > startVertex) {
                            enqueueEntityDraws(startVertex, captured,
                                    captured.isHurt ? captured.hurtFactor : 0.0f);
                            drawn++;
                            modelCaptures++;
                        }
                    }
                    continue;
                }

                if (isFallingBlockEntity(entity) &&
                        renderFallingBlockFallback(entity, captured, camX, camY, camZ)) {
                    if (metalVertexConsumer.getVertexCount() > startVertex) {
                        enqueueEntityDraws(startVertex, captured, 0.0f);
                        drawn++;
                        modelCaptures++;
                    }
                    continue;
                }

                buildEntityQuads(entity, captured, camX, camY, camZ);
                int verticesAdded = metalVertexConsumer.getVertexCount() - startVertex;
                if (verticesAdded > 0) {
                    enqueueEntityDraws(startVertex, captured, captured.hurtFactor);
                    drawn++;
                    boxFallbacks++;
                }
            } else {
                int verticesAdded = metalVertexConsumer.getVertexCount() - startVertex;
                if (verticesAdded > 0) {
                    enqueueEntityDraws(startVertex, captured, captured.hurtFactor);
                    drawn++;
                    modelCaptures++;
                }
            }
        }

        int beStart = metalVertexConsumer.getVertexCount();
        for (net.minecraft.client.renderer.blockentity.state.BlockEntityRenderState beState : blockEntityStates) {
            try {
                renderBlockEntity(beState, mc, camX, camY, camZ, delta);
            } catch (Throwable e) {
                if (blockEntityFailures++ < 10) {
                    MetalLogger.warn("block entity fail: %s", e);
                }
            }
        }

        if (!blockEntityStates.isEmpty() && frameCount % 300 == 0) {
            MetalLogger.debug("[blockentity] states=%d verts=%d", blockEntityStates.size(),
                    metalVertexConsumer.getVertexCount() - beStart);
        }

        for (BlockBreakingRenderState breaking : breakingStates) {
            if (breaking.blockState().getRenderShape() != net.minecraft.world.level.block.RenderShape.MODEL) {
                continue;
            }
            matrixStack.setIdentity();
            matrixStack.translate(breaking.blockPos().getX() - camX,
                    breaking.blockPos().getY() - camY, breaking.blockPos().getZ() - camZ);
            if (reusableCmdQueue == null) {
                reusableCmdQueue = new MetalRenderCommandQueue(metalVertexConsumer, 0x00F000F0);
            } else {
                reusableCmdQueue.reset(metalVertexConsumer, 0x00F000F0);
            }
            java.util.ArrayList<net.minecraft.client.renderer.block.dispatch.BlockStateModelPart> breakingParts = new java.util.ArrayList<>();
            mc.getModelManager().getBlockStateModelSet().get(breaking.blockState()).collectParts(
                    net.minecraft.util.RandomSource.create(breaking.blockState().getSeed(breaking.blockPos())),
                    breakingParts);
            reusableCmdQueue.submitBreakingBlockModel(matrixStack, breakingParts, breaking.progress(), false);
            for (MetalRenderCommandQueue.DrawSegment segment : reusableCmdQueue.getSegments()) {
                enqueueDraw(segment.startVertex, segment.vertexCount, 0,
                        segment.glTextureId, segment.renderFlags);
            }
        }
        vtxCount = metalVertexConsumer.getVertexCount();
        if (frameCount < 3 && drawn > 0) {
            MetalLogger.info(
                    "build meshes: %d ent (m=%d box=%d) -> %d verts", drawn,
                    modelCaptures, boxFallbacks, vtxCount);
        }
    }

    private int blockEntityFailures;

    private void renderBlockEntity(net.minecraft.client.renderer.blockentity.state.BlockEntityRenderState state,
            Minecraft mc, double camX, double camY, double camZ, float tickDelta) {
        if (state == null || state.blockPos == null) {
            return;
        }
        int light = state.lightCoords != 0 ? state.lightCoords : 0x00F000F0;
        if (reusableCmdQueue == null) {
            reusableCmdQueue = new MetalRenderCommandQueue(metalVertexConsumer, light);
        } else {
            reusableCmdQueue.reset(metalVertexConsumer, light);
        }
        matrixStack.setIdentity();
        matrixStack.translate(state.blockPos.getX() - camX, state.blockPos.getY() - camY,
                state.blockPos.getZ() - camZ);
        Camera camera = mc.gameRenderer.mainCamera();
        if (camera != null && camera.isInitialized()) {
            camera.extractRenderState(reusableCameraRenderState, mc.getDeltaTracker());
        }
        mc.getBlockEntityRenderDispatcher().submit(state, matrixStack, reusableCmdQueue,
                reusableCameraRenderState);
        for (MetalRenderCommandQueue.DrawSegment segment : reusableCmdQueue.getSegments()) {
            enqueueDraw(segment.startVertex, segment.vertexCount, 0,
                    segment.glTextureId, segment.renderFlags);
        }
    }

    private EntityDrawCommand getOrCreateDrawCommand() {
        if (pendingDrawCount < pendingDrawPool.size()) {
            return pendingDrawPool.get(pendingDrawCount);
        }
        EntityDrawCommand drawCommand = new EntityDrawCommand();
        pendingDrawPool.add(drawCommand);
        return drawCommand;
    }

    private void enqueueEntityDraws(int startVertex, CapturedEntity captured,
            float hurtFactor) {
        if (reusableCmdQueue != null) {
            java.util.List<MetalRenderCommandQueue.DrawSegment> segs = reusableCmdQueue.getSegments();
            if (segs != null && !segs.isEmpty()) {
                for (MetalRenderCommandQueue.DrawSegment seg : segs) {
                    if (seg.vertexCount <= 0) {
                        continue;
                    }
                    int tex = seg.glTextureId != 0 ? seg.glTextureId : captured.glTextureId;
                    if (tex == 0) {
                        continue;
                    }
                    enqueueDraw(seg.startVertex, seg.vertexCount, hurtFactor, tex,
                            seg.renderFlags);
                }
                if (captured.overlayVertexCount > 0 && captured.overlayTextureId != 0) {
                    enqueueDraw(captured.overlayStartVertex, captured.overlayVertexCount,
                            0.0f, captured.overlayTextureId, 0);
                }
                return;
            }
        }

        int endVertex = metalVertexConsumer.getVertexCount();
        int totalVertexCount = endVertex - startVertex;
        if (totalVertexCount <= 0) {
            return;
        }

        int mainVertexCount = totalVertexCount;
        if (captured.overlayVertexCount > 0 &&
                captured.overlayStartVertex >= startVertex) {
            mainVertexCount = captured.overlayStartVertex - startVertex;
        }

        if (mainVertexCount > 0) {
            enqueueDraw(startVertex, mainVertexCount, hurtFactor,
                    captured.glTextureId, 0);
        }
        if (captured.overlayVertexCount > 0 && captured.overlayTextureId != 0) {
            enqueueDraw(captured.overlayStartVertex, captured.overlayVertexCount,
                    0.0f, captured.overlayTextureId, 0);
        }
    }

    private void enqueueDraw(int startVertex, int vertexCount, float hurtFactor,
            int glTextureId) {
        enqueueDraw(startVertex, vertexCount, hurtFactor, glTextureId, 0);
    }

    private void enqueueDraw(int startVertex, int vertexCount, float hurtFactor,
            int glTextureId, int renderFlags) {
        EntityDrawCommand drawCommand = getOrCreateDrawCommand();
        drawCommand.startVertex = startVertex;
        drawCommand.vertexCount = vertexCount;
        drawCommand.hurtFactor = hurtFactor;
        drawCommand.whiteFlash = 0.0f;
        drawCommand.renderFlags = renderFlags;
        drawCommand.glTextureId = glTextureId;
        pendingDrawCount++;
    }

    @SuppressWarnings({ "rawtypes", "unchecked" })
    private boolean renderEntityModel(Entity entity, CapturedEntity captured,
            EntityRenderDispatcher renderDispatcher,
            double camX, double camY, double camZ,
            float tickDelta) {
        EntityRenderer renderer;
        try {
            renderer = renderDispatcher.getRenderer(entity);
        } catch (RuntimeException ignored) {
            return false;
        }
        if (renderer == null) {
            return false;
        }
        EntityRenderState state;
        try {
            state = (EntityRenderState) renderer.createRenderState(entity, tickDelta);
        } catch (Throwable e) {
            return false;
        }
        if (state == null) {
            return false;
        }

        matrixStack.setIdentity();
        Vec3 lerpedPos = entity.getPosition(tickDelta);
        double ex = lerpedPos.x - camX;
        double ey = lerpedPos.y - camY;
        double ez = lerpedPos.z - camZ;
        Vec3 offset = renderer.getRenderOffset(state);
        ex += offset.x;
        ey += offset.y;
        ez += offset.z;
        matrixStack.translate(ex, ey, ez);

        if (MetalRenderConfig.isDeepDebugActive() && frameCount % 3000 == 1
                && state instanceof LivingEntityRenderState livingState) {
            MetalLogger.info(
                    "[entity_diag] ent=%s body=%.1f sc=%.2f living=true",
                    entity.getType().toString(), livingState.bodyRot, livingState.scale);
        }

        int light = state.lightCoords != 0 ? state.lightCoords : 0x00F000F0;
        captured.light = light;
        if (reusableCmdQueue == null) {
            reusableCmdQueue = new MetalRenderCommandQueue(metalVertexConsumer, light);
        } else {
            reusableCmdQueue.reset(metalVertexConsumer, light);
        }

        Minecraft mc = Minecraft.getInstance();
        Camera camera = mc != null ? mc.gameRenderer.mainCamera() : null;
        if (camera != null && camera.isInitialized()) {
            camera.extractRenderState(reusableCameraRenderState, mc.getDeltaTracker());
        } else {
            reusableCameraRenderState.pos = new Vec3(0.0, 0.0, 0.0);
            reusableCameraRenderState.blockPos = BlockPos.ZERO;
            reusableCameraRenderState.xRot = 0.0f;
            reusableCameraRenderState.yRot = 0.0f;
            reusableCameraRenderState.initialized = false;
        }

        try {
            renderer.submit(state, matrixStack, reusableCmdQueue,
                    reusableCameraRenderState);
            if (hasFireRenderState(state) &&
                    reusableCameraRenderState.orientation != null) {
                Quaternionf flameRotation = net.minecraft.util.Mth.rotationAroundAxis(
                        net.minecraft.util.Mth.Y_AXIS,
                        reusableCameraRenderState.orientation, new Quaternionf());
                appendFireOverlay(captured, state, ex, ey, ez, flameRotation);
            }
        } catch (Throwable e) {
            return false;
        }

        try {
            if (renderer instanceof LivingEntityRenderer livingRenderer &&
                    state instanceof LivingEntityRenderState livingState) {
                LivingEntityRenderer<?, LivingEntityRenderState, ?> typedRenderer = (LivingEntityRenderer<?, LivingEntityRenderState, ?>) livingRenderer;
                Identifier textureId = typedRenderer.getTextureLocation(livingState);
                if (textureId != null) {
                    AbstractTexture mcTexture = GlTextureAccess.handle(
                            textureId);
                    if (mcTexture != null && GlTextureAccess.gl(GlTextureAccess.gpuTexture(mcTexture)) instanceof GlTextureAccess.Gl glTexture) {
                        captured.glTextureId = glTexture.glId();
                    }
                }
            }
        } catch (Exception ignored) {
        }
        if (captured.glTextureId == 0) {
            captured.glTextureId = resolveGenericRendererTexture(renderer, state);
        }
        if (captured.glTextureId == 0 && reusableCmdQueue != null) {
            captured.glTextureId = reusableCmdQueue.getRequestedGlTextureId();
        }
        return true;
    }

    private int resolveGenericRendererTexture(EntityRenderer<?, ?> renderer,
            EntityRenderState state) {
        try {
            for (Method method : renderer.getClass().getMethods()) {
                if (!method.getName().equals("getTextureLocation") &&
                        !method.getName().equals("getTexture")) {
                    continue;
                }
                if (method.getParameterCount() != 1) {
                    continue;
                }

                Object rawTextureId = method.invoke(renderer, state);
                if (rawTextureId instanceof Identifier textureId) {
                    return getTextureGlId(textureId);
                }
            }
        } catch (Exception ignored) {
        }
        return 0;
    }

    private int getTextureGlId(Identifier textureId) {
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.getTextureManager() == null) {
            return 0;
        }
        AbstractTexture texture = GlTextureAccess.handle(textureId);
        if (texture != null && GlTextureAccess.gl(GlTextureAccess.gpuTexture(texture)) instanceof GlTextureAccess.Gl glTexture) {
            return glTexture.glId();
        }
        return 0;
    }

    private void appendFireOverlay(CapturedEntity captured,
            EntityRenderState state, double ex, double ey,
            double ez, Quaternionf cameraOrientation) {
        TextureAtlasSprite fire0 = getBlockAtlasSprite(FIRE_SPRITE_0);
        TextureAtlasSprite fire1 = getBlockAtlasSprite(FIRE_SPRITE_1);
        int blockAtlasTextureId = getBlockAtlasTextureId();
        if (blockAtlasTextureId == 0 || (fire0 == null && fire1 == null)) {
            return;
        }

        int startVertex = metalVertexConsumer.getVertexCount();
        float width = getFloatField(state, "boundingBoxWidth",
                getFloatField(state, "width", 0.6f));
        float height = getFloatField(state, "boundingBoxHeight",
                getFloatField(state, "height", 1.8f));
        float scale = width * 1.4f;
        if (!(scale > 0.0f)) {
            return;
        }
        float sliceHalfWidth = 0.5f;
        float normalizedHeight = height / scale;
        float verticalOffset = 0.0f;
        float depthOffset = 0.0f;
        float baseDepth = 0.3f - (float) ((int) normalizedHeight) * 0.02f;
        int sliceIndex = 0;
        int entityLight = captured.light != 0 ? captured.light
                : net.minecraft.util.LightCoordsUtil.FULL_BRIGHT;
        int fireLight;
        try {
            fireLight = net.minecraft.util.LightCoordsUtil.withBlock(entityLight, 15);
        } catch (Exception ignored) {
            fireLight = 0x00F000F0;
        }

        while (normalizedHeight > 0.0f) {
            TextureAtlasSprite sprite = (sliceIndex & 1) == 0 ? fire0 : fire1;
            if (sprite == null) {
                sprite = fire0 != null ? fire0 : fire1;
            }
            float minU = sprite.getU0();
            float minV = sprite.getV0();
            float maxU = sprite.getU1();
            float maxV = sprite.getV1();
            if (((sliceIndex / 2) & 1) == 0) {
                float swap = maxU;
                maxU = minU;
                minU = swap;
            }

            emitFireSlice(ex, ey, ez, cameraOrientation, scale, sliceHalfWidth,
                    verticalOffset, baseDepth + depthOffset, minU, minV, maxU,
                    maxV, fireLight);

            normalizedHeight -= 0.45f;
            verticalOffset -= 0.45f;
            sliceHalfWidth *= 0.9f;
            depthOffset -= 0.03f;
            sliceIndex++;
        }

        int overlayVertexCount = metalVertexConsumer.getVertexCount() - startVertex;
        if (overlayVertexCount > 0) {
            captured.overlayStartVertex = startVertex;
            captured.overlayVertexCount = overlayVertexCount;
            captured.overlayTextureId = blockAtlasTextureId;
        }
    }

    private void emitFireSlice(double ex, double ey, double ez,
            Quaternionf rotation, float scale, float halfWidth,
            float verticalOffset, float depthOffset,
            float minU, float minV, float maxU, float maxV, int light) {
        setOverlayCorner(rotation, ex, ey, ez, -halfWidth * scale,
                (-verticalOffset) * scale, depthOffset * scale, 0);
        setOverlayCorner(rotation, ex, ey, ez, halfWidth * scale,
                (-verticalOffset) * scale, depthOffset * scale, 1);
        setOverlayCorner(rotation, ex, ey, ez, halfWidth * scale,
                (1.4f - verticalOffset) * scale, depthOffset * scale, 2);
        setOverlayCorner(rotation, ex, ey, ez, -halfWidth * scale,
                (1.4f - verticalOffset) * scale, depthOffset * scale, 3);

        int color = 0xFFFFFFFF;
        metalVertexConsumer.vertex(overlayCorners[0].x, overlayCorners[0].y,
                overlayCorners[0].z, color, maxU, maxV, 0,
                light, 0.0f, 1.0f, 0.0f);
        metalVertexConsumer.vertex(overlayCorners[1].x, overlayCorners[1].y,
                overlayCorners[1].z, color, minU, maxV, 0,
                light, 0.0f, 1.0f, 0.0f);
        metalVertexConsumer.vertex(overlayCorners[2].x, overlayCorners[2].y,
                overlayCorners[2].z, color, minU, minV, 0,
                light, 0.0f, 1.0f, 0.0f);
        metalVertexConsumer.vertex(overlayCorners[3].x, overlayCorners[3].y,
                overlayCorners[3].z, color, maxU, minV, 0,
                light, 0.0f, 1.0f, 0.0f);
    }

    private void setOverlayCorner(Quaternionf rotation, double ex, double ey,
            double ez, float localX, float localY,
            float localZ, int index) {
        Vector3f corner = overlayCorners[index];
        corner.set(localX, localY, localZ);
        rotation.transform(corner);
        corner.add((float) ex, (float) ey, (float) ez);
    }

    private TextureAtlasSprite getBlockAtlasSprite(Identifier spriteId) {
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.getTextureManager() == null) {
            return null;
        }
        AbstractTexture atlasTexture = GlTextureAccess.handle(TextureAtlas.LOCATION_BLOCKS);
        if (GlTextureAccess.atlasOf(atlasTexture) instanceof TextureAtlas atlas) {
            return atlas.getSprite(spriteId);
        }
        return null;
    }

    private int getBlockAtlasTextureId() {
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.getTextureManager() == null) {
            return 0;
        }
        AbstractTexture atlasTexture = GlTextureAccess.handle(TextureAtlas.LOCATION_BLOCKS);
        if (atlasTexture != null && GlTextureAccess.gl(GlTextureAccess.gpuTexture(atlasTexture)) instanceof GlTextureAccess.Gl glTexture) {
            return glTexture.glId();
        }
        return 0;
    }

    private boolean renderFallingBlockFallback(Entity entity,
            CapturedEntity captured,
            double camX, double camY,
            double camZ) {
        Object blockStateObj = invokeNamedMethod(entity, new String[] { "getBlockState" });
        if (!(blockStateObj instanceof net.minecraft.world.level.block.state.BlockState blockState)) {
            return false;
        }
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.getModelManager() == null) {
            return false;
        }
        net.minecraft.client.renderer.block.BlockStateModelSet modelSet;
        try {
            modelSet = mc.getModelManager().getBlockStateModelSet();
        } catch (Exception ignored) {
            return false;
        }
        if (modelSet == null) {
            return false;
        }
        net.minecraft.client.renderer.block.dispatch.BlockStateModel model;
        try {
            model = modelSet.get(blockState);
        } catch (Exception ignored) {
            return false;
        }
        if (model == null) {
            return false;
        }
        int blockAtlasTextureId = getBlockAtlasTextureId();
        if (blockAtlasTextureId == 0) {
            return false;
        }

        Vec3 position = entity.getPosition(captured.tickDelta);
        float ox = (float) (position.x - camX) - 0.5f;
        float oy = (float) (position.y - camY);
        float oz = (float) (position.z - camZ) - 0.5f;
        int light = captured.light != 0 ? captured.light : 0x00F000F0;

        net.minecraft.util.RandomSource random = net.minecraft.util.RandomSource.create();
        //READ AGENTS.MD BEFORE EDITING THIS FILE - it saves you a lot of tokens!
        try {
            net.minecraft.core.BlockPos seedPos = entity.blockPosition();
            random.setSeed(blockState.getSeed(seedPos));
        } catch (Exception ignored) {
        }
        java.util.ArrayList<net.minecraft.client.renderer.block.dispatch.BlockStateModelPart> parts = new java.util.ArrayList<>(
                4);
        try {
            model.collectParts(random, parts);
        } catch (Exception ignored) {
            return false;
        }
        if (parts.isEmpty()) {
            return false;
        }

        net.minecraft.core.BlockPos tintPos;
        try {
            tintPos = net.minecraft.core.BlockPos.containing(position.x, position.y, position.z);
        } catch (Exception ignored) {
            tintPos = net.minecraft.core.BlockPos.ZERO;
        }
        net.minecraft.client.renderer.block.BlockAndTintGetter tintLevel = null;
        try {
            if (mc.level != null) {
                tintLevel = mc.level;
            }
        } catch (Exception ignored) {
        }

        int emitted = 0;
        for (net.minecraft.client.renderer.block.dispatch.BlockStateModelPart part : parts) {
            if (part == null) {
                continue;
            }
            for (net.minecraft.core.Direction dir : net.minecraft.core.Direction.values()) {
                java.util.List<net.minecraft.client.resources.model.geometry.BakedQuad> quads;
                try {
                    quads = part.getQuads(dir);
                } catch (Exception ignored) {
                    continue;
                }
                if (quads == null) {
                    continue;
                }
                for (net.minecraft.client.resources.model.geometry.BakedQuad quad : quads) {
                    if (quad == null) {
                        continue;
                    }
                    emitFallbackBakedQuad(quad, blockState, tintLevel, tintPos, ox, oy, oz, light);
                    emitted++;
                }
            }
            java.util.List<net.minecraft.client.resources.model.geometry.BakedQuad> unculled;
            try {
                unculled = part.getQuads(null);
            } catch (Exception ignored) {
                continue;
            }
            if (unculled == null) {
                continue;
            }
            for (net.minecraft.client.resources.model.geometry.BakedQuad quad : unculled) {
                if (quad == null) {
                    continue;
                }
                emitFallbackBakedQuad(quad, blockState, tintLevel, tintPos, ox, oy, oz, light);
                emitted++;
            }
        }
        if (emitted == 0) {
            return false;
        }
        captured.glTextureId = blockAtlasTextureId;
        return true;
    }

    private void emitFallbackBakedQuad(
            net.minecraft.client.resources.model.geometry.BakedQuad quad,
            net.minecraft.world.level.block.state.BlockState blockState,
            net.minecraft.client.renderer.block.BlockAndTintGetter tintLevel,
            net.minecraft.core.BlockPos tintPos,
            float ox, float oy, float oz, int light) {
        int tintIndex = -1;
        boolean shade = true;
        int emission = 0;
        try {
            tintIndex = quad.materialInfo().tintIndex();
            shade = true;
            emission = quad.materialInfo().lightEmission();
        } catch (Exception ignored) {
        }
        int color = 0xFFFFFFFF;
        if (tintIndex >= 0) {
            color = resolveFallbackTint(blockState, tintLevel, tintPos, tintIndex);
        }
        float shadeFactor = 1.0f;
        if (shade) {
            net.minecraft.core.Direction dir = null;
            try {
                dir = quad.direction();
            } catch (Exception ignored) {
            }
            if (dir != null) {
                shadeFactor = switch (dir) {
                    case DOWN -> 0.5f;
                    case UP -> 1.0f;
                    case NORTH, SOUTH -> 0.8f;
                    case WEST, EAST -> 0.6f;
                };
            }
        }
        if (shadeFactor != 1.0f) {
            int r = Math.min(255, (int) (((color >> 16) & 0xFF) * shadeFactor));
            int g = Math.min(255, (int) (((color >> 8) & 0xFF) * shadeFactor));
            int b = Math.min(255, (int) ((color & 0xFF) * shadeFactor));
            color = (color & 0xFF000000) | (r << 16) | (g << 8) | b;
        }
        if (emission > 0) {
            light = 0x00F000F0;
        }
        float invLen = 1.0f / (float) Math.sqrt(0.2f * 0.2f + 1.0f + 0.5f * 0.5f);
        float nx = 0.2f * invLen;
        float ny = 1.0f * invLen;
        float nz = 0.5f * invLen;
        for (int i = 0; i < 4; i++) {
            org.joml.Vector3fc pos;
            long packed;
            try {
                pos = quad.position(i);
                packed = quad.packedUV(i);
            } catch (Exception ignored) {
                return;
            }
            float u = net.minecraft.client.model.geom.builders.UVPair.unpackU(packed);
            float v = net.minecraft.client.model.geom.builders.UVPair.unpackV(packed);
            metalVertexConsumer.vertex(ox + pos.x(), oy + pos.y(), oz + pos.z(),
                    color, u, v, 0, light, nx, ny, nz);
        }
    }

    private static int resolveFallbackTint(
            net.minecraft.world.level.block.state.BlockState blockState,
            net.minecraft.client.renderer.block.BlockAndTintGetter tintLevel,
            net.minecraft.core.BlockPos tintPos, int tintIndex) {
        if (tintIndex < 0 || blockState == null) {
            return 0xFFFFFFFF;
        }
        try {
            Minecraft mc = Minecraft.getInstance();
            if (mc == null || mc.getBlockColors() == null) {
                return 0xFFFFFFFF;
            }
            net.minecraft.client.color.block.BlockTintSource source = mc.getBlockColors().getTintSource(blockState,
                    tintIndex);
            if (source == null) {
                return 0xFFFFFFFF;
            }
            int rgb;
            if (tintLevel != null && tintPos != null) {
                rgb = source.colorInWorld(blockState, tintLevel, tintPos);
            } else {
                rgb = source.color(blockState);
            }
            if (rgb == -1) {
                return 0xFFFFFFFF;
            }
            return 0xFF000000 | (rgb & 0x00FFFFFF);
        } catch (Exception ignored) {
            return 0xFFFFFFFF;
        }
    }

    private TextureAtlasSprite resolveFallingBlockSprite(Entity entity) {
        Object blockState = invokeNamedMethod(entity, new String[] { "getBlockState" });
        if (blockState == null) {
            return null;
        }

        Minecraft mc = Minecraft.getInstance();
        if (mc == null) {
            return null;
        }

        Object blockRenderer = invokeNamedMethod(
                mc, new String[] { "getBlockRenderer", "getBlockRenderDispatcher",
                        "getBlockRenderManager" });
        if (blockRenderer != null) {
            Object model = invokeNamedMethod(
                    blockRenderer, new String[] { "getBlockModel", "getModel" },
                    blockState);
            if (model != null) {
                Object particleMaterial = invokeNamedMethod(
                        model, new String[] { "particleMaterial", "getParticleIcon",
                                "getParticleTexture" });
                if (particleMaterial instanceof TextureAtlasSprite sprite) {
                    return sprite;
                }
                Object sprite = invokeNamedMethod(particleMaterial,
                        new String[] { "sprite", "getSprite" });
                if (sprite instanceof TextureAtlasSprite textureAtlasSprite) {
                    return textureAtlasSprite;
                }
            }
        }

        Object block = invokeNamedMethod(blockState, new String[] { "getBlock" });
        Object blockId = invokeNamedMethod(BuiltInRegistries.BLOCK,
                new String[] { "getKey" }, block);
        if (blockId instanceof Identifier identifier) {
            return getBlockAtlasSprite(Identifier.fromNamespaceAndPath(
                    identifier.getNamespace(), "block/" + identifier.getPath()));
        }
        return null;
    }

    private Object invokeNamedMethod(Object target, String[] methodNames,
            Object... args) {
        if (target == null) {
            return null;
        }
        Class<?> targetClass = target.getClass();
        for (String methodName : methodNames) {
            Method method = findCompatibleMethod(targetClass, methodName, args);
            if (method == null) {
                continue;
            }
            try {
                method.setAccessible(true);
                return method.invoke(target, args);
            } catch (ReflectiveOperationException ignored) {
            }
        }
        return null;
    }

    private Method findCompatibleMethod(Class<?> targetClass, String methodName,
            Object[] args) {
        for (Class<?> current = targetClass; current != null; current = current.getSuperclass()) {
            for (Method method : current.getDeclaredMethods()) {
                if (!method.getName().equals(methodName) ||
                        method.getParameterCount() != args.length) {
                    continue;
                }
                Class<?>[] parameterTypes = method.getParameterTypes();
                boolean compatible = true;
                for (int index = 0; index < parameterTypes.length; index++) {
                    Object arg = args[index];
                    if (arg == null) {
                        if (parameterTypes[index].isPrimitive()) {
                            compatible = false;
                            break;
                        }
                        continue;
                    }
                    if (!parameterTypes[index].isInstance(arg)) {
                        compatible = false;
                        break;
                    }
                }
                if (compatible) {
                    return method;
                }
            }
        }
        return null;
    }

    private boolean isFallingBlockEntity(Entity entity) {
        return entity != null &&
                entity.getClass().getSimpleName().equals("FallingBlockEntity");
    }

    private static boolean hasFireRenderState(EntityRenderState state) {
        return getBooleanField(state, "onFire") ||
                getBooleanField(state, "displayFireAnimation");
    }

    private static float getFloatField(EntityRenderState state, String fieldName,
            float fallback) {
        try {
            Field field = state.getClass().getField(fieldName);
            return field.getFloat(state);
        } catch (ReflectiveOperationException ignored) {
            return fallback;
        }
    }

    private static boolean getBooleanField(EntityRenderState state,
            String fieldName) {
        try {
            Field field = state.getClass().getField(fieldName);
            return field.getBoolean(state);
        } catch (ReflectiveOperationException ignored) {
            return false;
        }
    }

    private boolean renderItemEntity(ItemEntity entity, CapturedEntity captured,
            double camX, double camY, double camZ,
            float tickDelta) {
        try {
            ItemStack stack = entity.getItem();
            if (stack == null || stack.isEmpty()) {
                return false;
            }

            Minecraft mc = Minecraft.getInstance();
            if (mc == null) {
                return false;
            }

            Identifier itemId = BuiltInRegistries.ITEM.getKey(stack.getItem());
            TextureAtlasSprite sprite = null;
            AbstractTexture itemsTexture = GlTextureAccess.handle(TextureAtlas.LOCATION_ITEMS);
            if (GlTextureAccess.atlasOf(itemsTexture) instanceof TextureAtlas itemsAtlas) {
                sprite = itemsAtlas.getSprite(Identifier.fromNamespaceAndPath(
                        itemId.getNamespace(), "item/" + itemId.getPath()));
            }

            if (itemsTexture != null && GlTextureAccess.gl(GlTextureAccess.gpuTexture(itemsTexture)) instanceof GlTextureAccess.Gl glTexture) {
                captured.glTextureId = glTexture.glId();
            }

            float ex = (float) (Mth.lerp(tickDelta, entity.xOld, entity.getX()) - camX);
            float ey = (float) (Mth.lerp(tickDelta, entity.yOld, entity.getY()) - camY);
            float ez = (float) (Mth.lerp(tickDelta, entity.zOld, entity.getZ()) - camZ);

            float age = entity.getAge() + tickDelta;
            float spinAngle = age / 20.0f * 57.2957795f;
            float bobY = (float) (Math.sin(age / 10.0f) * 0.1f + 0.1f);
            ey += bobY;
            float sinSpin = (float) Math.sin(Math.toRadians(spinAngle));
            float cosSpin = (float) Math.cos(Math.toRadians(spinAngle));
            float halfWidth = 0.25f;
            int light = 0x00F000F0;
            int color = 0xFFFFFFFF;

            float u0 = sprite != null ? sprite.getU0() : 0.0f;
            float u1 = sprite != null ? sprite.getU1() : 0.0625f;
            float v0 = sprite != null ? sprite.getV0() : 0.0f;
            float v1 = sprite != null ? sprite.getV1() : 0.0625f;
            float nx = sinSpin;
            float nz = cosSpin;

            float x0 = ex + cosSpin * (-halfWidth);
            float z0 = ez + sinSpin * (-halfWidth);
            float x1 = ex + cosSpin * halfWidth;
            float z1 = ez + sinSpin * halfWidth;
            float y0 = ey;
            float y1 = ey + halfWidth * 2.0f;

            metalVertexConsumer.vertex(x0, y0, z0, color, u0, v1, 0, light, nx, 0.0f,
                    nz);
            metalVertexConsumer.vertex(x1, y0, z1, color, u1, v1, 0, light, nx, 0.0f,
                    nz);
            metalVertexConsumer.vertex(x1, y1, z1, color, u1, v0, 0, light, nx, 0.0f,
                    nz);
            metalVertexConsumer.vertex(x0, y1, z0, color, u0, v0, 0, light, nx, 0.0f,
                    nz);

            metalVertexConsumer.vertex(x1, y0, z1, color, u1, v1, 0, light, -nx, 0.0f,
                    -nz);
            metalVertexConsumer.vertex(x0, y0, z0, color, u0, v1, 0, light, -nx, 0.0f,
                    -nz);
            metalVertexConsumer.vertex(x0, y1, z0, color, u0, v0, 0, light, -nx, 0.0f,
                    -nz);
            metalVertexConsumer.vertex(x1, y1, z1, color, u1, v0, 0, light, -nx, 0.0f,
                    -nz);
            float cosSpin2 = -sinSpin;
            float sinSpin2 = cosSpin;
            float nx2 = sinSpin2;
            float nz2 = cosSpin2;
            float xa0 = ex + cosSpin2 * (-halfWidth);
            float za0 = ez + sinSpin2 * (-halfWidth);
            float xa1 = ex + cosSpin2 * halfWidth;
            float za1 = ez + sinSpin2 * halfWidth;
            metalVertexConsumer.vertex(xa0, y0, za0, color, u0, v1, 0, light, nx2, 0.0f, nz2);
            metalVertexConsumer.vertex(xa1, y0, za1, color, u1, v1, 0, light, nx2, 0.0f, nz2);
            metalVertexConsumer.vertex(xa1, y1, za1, color, u1, v0, 0, light, nx2, 0.0f, nz2);
            metalVertexConsumer.vertex(xa0, y1, za0, color, u0, v0, 0, light, nx2, 0.0f, nz2);
            metalVertexConsumer.vertex(xa1, y0, za1, color, u1, v1, 0, light, -nx2, 0.0f, -nz2);
            metalVertexConsumer.vertex(xa0, y0, za0, color, u0, v1, 0, light, -nx2, 0.0f, -nz2);
            metalVertexConsumer.vertex(xa0, y1, za0, color, u0, v0, 0, light, -nx2, 0.0f, -nz2);
            metalVertexConsumer.vertex(xa1, y1, za1, color, u1, v0, 0, light, -nx2, 0.0f, -nz2);
            return true;
        } catch (Exception e) {
            if (frameCount < 5) {
                MetalLogger.warn("item entity fail: %s", e.getMessage());
            }
            return false;
        }
    }

    private void buildEntityQuads(Entity entity, CapturedEntity captured,
            double camX, double camY, double camZ) {
        float tickDelta = captured.tickDelta;
        Vec3 position = entity.getPosition(tickDelta);
        float ex = (float) (position.x - camX);
        float ey = (float) (position.y - camY);
        float ez = (float) (position.z - camZ);
        float halfWidth = entity.getBbWidth() * 0.5f;
        float height = entity.getBbHeight();
        float x0 = ex - halfWidth;
        float y0 = ey;
        float z0 = ez - halfWidth;
        float x1 = ex + halfWidth;
        float y1 = ey + height;
        float z1 = ez + halfWidth;
        int color = 0xFFFFFFFF;
        if (captured.isHurt) {
            int gb = (int) (255 * (1.0f - captured.hurtFactor * 0.6f));
            color = (255 << 24) | (255 << 16) | (gb << 8) | gb;
        }
        int light = 0x00F000F0;

        emitQuad(x0, y0, z1, x1, y0, z1, x1, y1, z1, x0, y1, z1, 0, 0, 1, color,
                light);
        emitQuad(x1, y0, z0, x0, y0, z0, x0, y1, z0, x1, y1, z0, 0, 0, -1, color,
                light);
        emitQuad(x0, y1, z0, x0, y1, z1, x1, y1, z1, x1, y1, z0, 0, 1, 0, color,
                light);
        emitQuad(x0, y0, z1, x0, y0, z0, x1, y0, z0, x1, y0, z1, 0, -1, 0, color,
                light);
        emitQuad(x1, y0, z1, x1, y0, z0, x1, y1, z0, x1, y1, z1, 1, 0, 0, color,
                light);
        emitQuad(x0, y0, z0, x0, y0, z1, x0, y1, z1, x0, y1, z0, -1, 0, 0, color,
                light);
    }

    private void emitQuad(float x0, float y0, float z0, float x1, float y1,
            float z1, float x2, float y2, float z2, float x3,
            float y3, float z3, float nx, float ny, float nz,
            int color, int light) {
        metalVertexConsumer.vertex(x0, y0, z0, color, 0, 0, 0, light, nx, ny, nz);
        metalVertexConsumer.vertex(x1, y1, z1, color, 1, 0, 0, light, nx, ny, nz);
        metalVertexConsumer.vertex(x2, y2, z2, color, 1, 1, 0, light, nx, ny, nz);
        metalVertexConsumer.vertex(x3, y3, z3, color, 0, 1, 0, light, nx, ny, nz);
    }

    private void emitTexturedQuad(float x0, float y0, float z0, float x1,
            float y1, float z1, float x2, float y2,
            float z2, float x3, float y3, float z3,
            float nx, float ny, float nz, float u0,
            float u1, float v0, float v1, int color,
            int light) {
        metalVertexConsumer.vertex(x0, y0, z0, color, u0, v1, 0, light, nx, ny, nz);
        metalVertexConsumer.vertex(x1, y1, z1, color, u1, v1, 0, light, nx, ny, nz);
        metalVertexConsumer.vertex(x2, y2, z2, color, u1, v0, 0, light, nx, ny, nz);
        metalVertexConsumer.vertex(x3, y3, z3, color, u0, v0, 0, light, nx, ny, nz);
    }

    public void renderCapturedEntities(long ctx, boolean inWater,
            java.util.List<BlockBreakingRenderState> breakingStates,
            java.util.List<net.minecraft.client.renderer.blockentity.state.BlockEntityRenderState> blockEntityStates) {
        if (!active || ctx == 0 || device == 0) {
            return;
        }
        renderCallsPerSec++;
        long now = System.currentTimeMillis();
        if (MetalRenderConfig.isDeepDebugActive() &&
                now - lastEntityLogTime >= 10000) {
            MetalLogger.info(
                    "entity stats: cap=%d/10s wendew=%d/10s ent=%d/10s",
                    captureCallsPerSec, renderCallsPerSec, entitiesCapturedPerSec);
            captureCallsPerSec = 0;
            renderCallsPerSec = 0;
            entitiesCapturedPerSec = 0;
            lastEntityLogTime = now;
        } else if (now - lastEntityLogTime >= 10000) {
            captureCallsPerSec = 0;
            renderCallsPerSec = 0;
            entitiesCapturedPerSec = 0;
            lastEntityLogTime = now;
        }

        buildMeshes(ctx, breakingStates, blockEntityStates);
        if (vtxCount == 0 || pendingDrawCount == 0) {
            return;
        }

        vertexStagingBuffer.flip();
        int uploadSize = vtxCount * ENTITY_VERTEX_STRIDE;
        long activeVertexBuffer = vbufs[frameCount % 3];
        if (activeVertexBuffer != 0 && uploadSize > 0) {
            NativeBridge.nUploadBufferDataDirect(activeVertexBuffer,
                    vertexStagingBuffer, 0, uploadSize);
        }

        MetalRenderer renderer = MetalRenderClient.getRenderer();
        if (renderer == null) {
            if (frameCount < 5) {
                MetalLogger.warn("entity wendewer: wendewer null");
            }
            return;
        }

        long entityPipeline = cachedEntityPipeline;
        if (entityPipeline == 0) {
            entityPipeline = NativeBridge.nGetEntityPipelineHandle(renderer.getHandle());
            if (entityPipeline != 0) {
                cachedEntityPipeline = entityPipeline;
            }
        }

        if (entityPipeline != 0) {
            NativeBridge.nSetPipelineState(ctx, entityPipeline);
        } else {
            long inhousePipeline = renderer.getBackend().getInhousePipelineHandle();
            if (inhousePipeline == 0) {
                if (frameCount < 5) {
                    MetalLogger.warn("entity wendewer: no pipe");
                }
            } else {
                NativeBridge.nSetPipelineState(ctx, inhousePipeline);
            }
        }

        NativeBridge.nSetChunkOffset(ctx, 0.0f, 0.0f, 0.0f);
        int drawsDone = 0;
        float lastHurt = -1.0f;
        float lastFlash = -1.0f;
        float lastWaterFog = -1.0f;
        long lastBoundTexture = -1;
        for (int drawIndex = 0; drawIndex < pendingDrawCount; drawIndex++) {
            EntityDrawCommand drawCommand = pendingDrawPool.get(drawIndex);
            if (drawCommand.vertexCount <= 0) {
                continue;
            }
            int renderFlags = drawCommand.renderFlags;
            if (drawCommand.hurtFactor != lastHurt ||
                    drawCommand.whiteFlash != lastFlash) {
                NativeBridge.nSetEntityOverlay(ctx, drawCommand.hurtFactor,
                        drawCommand.whiteFlash, 1.0f);
                lastHurt = drawCommand.hurtFactor;
                lastFlash = drawCommand.whiteFlash;
            }
            float waterFog = inWater ? 1.0f : 0.0f;
            if (waterFog != lastWaterFog) {
                NativeBridge.nSetWaterFog(ctx, waterFog);
                lastWaterFog = waterFog;
            }
            if (drawCommand.glTextureId != 0) {
                long metalTexture = getOrCreateMetalTexture(drawCommand.glTextureId);
                if (metalTexture != 0 && metalTexture != lastBoundTexture) {
                    NativeBridge.nBindEntityTexture(ctx, metalTexture);
                    lastBoundTexture = metalTexture;
                    if (ResidencySetManager.isAvailable() && ResidencySetManager.getEntityAtlasSet() != 0) {
                        NativeBridge.nUpdateResidencySet(ResidencySetManager.getEntityAtlasSet(),
                                new long[] { metalTexture });
                    }
                }
            }
            NativeBridge.nDrawEntityBuffer(ctx, activeVertexBuffer,
                    drawCommand.vertexCount,
                    drawCommand.startVertex, renderFlags);
            drawsDone++;
        }

        frameCount++;
        if (MetalRenderConfig.isDeepDebugActive() &&
                (frameCount <= 5 || frameCount % 3000 == 0)) {
            MetalLogger.info(
                    "entity wendewer: f=%d ent=%d v=%d d=%d",
                    frameCount, pendingDrawCount, vtxCount, drawsDone);
        }

        pendingDrawCount = 0;
        for (int entityIndex = 0; entityIndex < count; entityIndex++) {
            capturedEntityPool.get(entityIndex).entity = null;
        }
        count = 0;
    }

    private long getOrCreateMetalTexture(int glTextureId) {
        if (MetalRenderClient.isBackendMode() || glTextureId == 0 || device == 0) {
            return 0;
        }
        long liveAtlas = getLiveBlockAtlasTexture(glTextureId);
        if (liveAtlas != 0) {
            return liveAtlas;
        }
        if (glTextureId >= 0 && glTextureId < TEXTURE_CACHE_SIZE) {
            long cached = textureCache[glTextureId];
            if (cached != TEXTURE_UNCACHED) {
                return cached;
            }
        }
        try {
            int previousTexture = GL11.glGetInteger(GL11.GL_TEXTURE_BINDING_2D);
            GL11.glBindTexture(GL11.GL_TEXTURE_2D, glTextureId);
            int width = GL11.glGetTexLevelParameteri(GL11.GL_TEXTURE_2D, 0,
                    GL11.GL_TEXTURE_WIDTH);
            int height = GL11.glGetTexLevelParameteri(GL11.GL_TEXTURE_2D, 0,
                    GL11.GL_TEXTURE_HEIGHT);
            if (width <= 0 || height <= 0 || width > 4096 || height > 4096) {
                GL11.glBindTexture(GL11.GL_TEXTURE_2D, previousTexture);
                if (glTextureId >= 0 && glTextureId < TEXTURE_CACHE_SIZE) {
                    textureCache[glTextureId] = 0L;
                }
                return 0;
            }

            ByteBuffer pixels = BufferUtils.createByteBuffer(width * height * 4);
            GL11.glGetTexImage(GL11.GL_TEXTURE_2D, 0, GL11.GL_RGBA,
                    GL11.GL_UNSIGNED_BYTE, pixels);
            GL11.glBindTexture(GL11.GL_TEXTURE_2D, previousTexture);
            byte[] pixelData = new byte[width * height * 4];
            pixels.get(pixelData);

            long metalTexture = NativeBridge.nCreateTexture2D(device, width, height, 1, pixelData);
            if (glTextureId >= 0 && glTextureId < TEXTURE_CACHE_SIZE) {
                textureCache[glTextureId] = metalTexture;
            }
            return metalTexture;
        } catch (Exception e) {
            MetalLogger.error("entity tex create fail gl=%d: %s",
                    glTextureId, e.getMessage());
            if (glTextureId >= 0 && glTextureId < TEXTURE_CACHE_SIZE) {
                textureCache[glTextureId] = 0L;
            }
            return 0;
        }
    }

    private long getLiveBlockAtlasTexture(int glTextureId) {
        try {
            Minecraft mc = Minecraft.getInstance();
            if (mc == null || mc.getTextureManager() == null) {
                return 0;
            }
            AbstractTexture atlasTexture = GlTextureAccess.handle(TextureAtlas.LOCATION_BLOCKS);
            if (!(atlasTexture != null
                    && GlTextureAccess.gl(GlTextureAccess.gpuTexture(atlasTexture)) instanceof GlTextureAccess.Gl glTexture)
                    || glTexture.glId() != glTextureId) {
                return 0;
            }
            com.pebbles_boon.metalrender.render.MetalWorldRenderer worldRenderer = MetalRenderClient.getWorldRenderer();
            if (worldRenderer == null || worldRenderer.getTextureManager() == null) {
                return 0;
            }
            return worldRenderer.getTextureManager().getBlockAtlasTexture();
        } catch (Exception ignored) {
            return 0;
        }
    }

    public void invalidateTextureCache() {
        for (int textureIndex = 0; textureIndex < TEXTURE_CACHE_SIZE; textureIndex++) {
            long handle = textureCache[textureIndex];
            if (handle > 0) {
                NativeBridge.nDestroyTexture2D(handle);
            }
        }
        java.util.Arrays.fill(textureCache, TEXTURE_UNCACHED);
        MetalLogger.info("entity tex cache cleared");
    }

    public void shutdown() {
        active = false;
        cachedEntityPipeline = 0;
        count = 0;
        pendingDrawCount = 0;
        for (int textureIndex = 0; textureIndex < TEXTURE_CACHE_SIZE; textureIndex++) {
            long handle = textureCache[textureIndex];
            if (handle > 0) {
                NativeBridge.nDestroyTexture2D(handle);
            }
        }
        java.util.Arrays.fill(textureCache, TEXTURE_UNCACHED);
        for (int i = 0; i < 3; i++) {
            if (vbufs[i] != 0) {
                NativeBridge.nDestroyBuffer(vbufs[i]);
                vbufs[i] = 0;
            }
        }
        ResidencySetManager.shutdown();
        residencySetsInitialized = false;
        device = 0;
        MetalLogger.info("entity wendewer shut down");
    }

    private static class CapturedEntity {
        Entity entity;
        float tickDelta;
        final Matrix4f modelMatrix = new Matrix4f();
        boolean isHurt;
        float hurtFactor;
        int glTextureId;
        int light;
        int overlayStartVertex;
        int overlayVertexCount;
        int overlayTextureId;
        boolean isSubmerged;
    }

    private static class EntityDrawCommand {
        int startVertex;
        int vertexCount;
        float hurtFactor;
        float whiteFlash;
        int renderFlags;
        int glTextureId;
    }
}
