package com.pebbles_boon.metalrender.entity;

import com.pebbles_boon.metalrender.render.GlTextureAccess;
import com.mojang.blaze3d.vertex.PoseStack;
import com.mojang.blaze3d.vertex.VertexConsumer;
import java.lang.reflect.Method;
import java.util.List;
import net.minecraft.client.Minecraft;
import net.minecraft.client.gui.Font;
import net.minecraft.client.model.Model;
import net.minecraft.client.model.geom.ModelPart;
import net.minecraft.client.renderer.OrderedSubmitNodeCollector;
import net.minecraft.client.renderer.SubmitNodeCollector;
import net.minecraft.client.renderer.block.BlockStateModelSet;
import net.minecraft.client.renderer.block.MovingBlockRenderState;
import net.minecraft.client.renderer.block.dispatch.BlockStateModel;
import net.minecraft.client.renderer.block.dispatch.BlockStateModelPart;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.client.renderer.entity.state.EntityRenderState;
import net.minecraft.client.renderer.feature.ModelFeatureRenderer;
import net.minecraft.client.renderer.item.ItemStackRenderState;
import net.minecraft.client.renderer.rendertype.RenderType;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.client.renderer.texture.TextureHandle;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.client.resources.model.ModelBakery;
import net.minecraft.network.chat.Component;
import net.minecraft.util.FormattedCharSequence;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.item.ItemDisplayContext;
import net.minecraft.world.phys.Vec3;
import org.joml.Quaternionf;
import org.joml.Vector3f;

public class MetalRenderCommandQueue implements SubmitNodeCollector {
    public static final class DrawSegment {
        public int startVertex;
        public int vertexCount;
        public int glTextureId;
        public int renderFlags;
    }

    private VertexConsumer vertexConsumer;
    private int requestedGlTexId;
    private int defaultLight;
    private final java.util.ArrayList<DrawSegment> segments = new java.util.ArrayList<>();

    public MetalRenderCommandQueue(VertexConsumer vertexConsumer, int light) {
        this.vertexConsumer = vertexConsumer;
        this.defaultLight = light;
    }

    public void reset(VertexConsumer vertexConsumer, int light) {
        this.vertexConsumer = vertexConsumer;
        this.requestedGlTexId = 0;
        this.defaultLight = light;
        this.segments.clear();
    }

    public int getRequestedGlTextureId() {
        return requestedGlTexId;
    }

    public java.util.List<DrawSegment> getSegments() {
        return segments;
    }

    @Override
    public OrderedSubmitNodeCollector order(int index) {
        return this;
    }

    private int currentVertCnt() {
        if (vertexConsumer instanceof MetalVertexConsumer mvc) {
            return mvc.getVertexCount();
        }
        return -1;
    }

    @Override
    public <S> void submitModel(Model<? super S> model, S state,
            PoseStack matrices, RenderType layer, int light,
            int overlay, int color, net.minecraft.client.renderer.texture.UvMapping uvMapping,
            int flags) {
        if (model == null) {
            return;
        }
        int start = currentVertCnt();
        invokeSetupAnim(model, state);
        VertexConsumer target = uvMapping != null ? uvMapping.wrap(vertexConsumer) : vertexConsumer;
        invokeRenderToBuf(model, matrices, target, light, overlay, color);
        int end = currentVertCnt();
        if (start >= 0 && end > start) {
            int glId = probablySpriteTex(null, layer);
            if (glId != 0) {
                requestedGlTexId = glId;
            }
            DrawSegment seg = new DrawSegment();
            seg.startVertex = start;
            seg.vertexCount = end - start;
            seg.glTextureId = glId;
            seg.renderFlags = renderFlagsFor(layer);
            segments.add(seg);
        }
    }

    public void submitModelPart(ModelPart part, PoseStack matrices, RenderType layer,
            int light, int overlay, TextureAtlasSprite sprite,
            boolean visible, boolean noCull, int color,
            ModelFeatureRenderer.CrumblingOverlay crumbling, int extra) {
        if (part != null && (visible || noCull)) {
            int start = currentVertCnt();
            VertexConsumer target = sprite != null ? sprite.wrap(vertexConsumer) : vertexConsumer;
            part.render(matrices, target, light, overlay, color);
            // READ AGENTS.MD (or git history) BEFORE TOUCHING THIS FILE - saves you a pile
            // of tokens!
            int end = currentVertCnt();
            if (start >= 0 && end > start) {
                int glId = probablySpriteTex(sprite, layer);
                if (glId != 0) {
                    requestedGlTexId = glId;
                }
                DrawSegment seg = new DrawSegment();
                seg.startVertex = start;
                seg.vertexCount = end - start;
                seg.glTextureId = glId;
                seg.renderFlags = renderFlagsFor(layer);
                segments.add(seg);
            }
        }
    }

    private static int renderFlagsFor(RenderType layer) {
        if (layer == null) {
            return 0;
        }
        try {
            String name = layer.toString();
            String lower = name != null ? name.toLowerCase(java.util.Locale.ROOT) : "";
            if (lower.contains("eyes") || lower.contains("emissive") || lower.contains("energy")
                    || lower.contains("glint") || lower.contains("swirl") || lower.contains("beam")) {
                return 0x2;
            }
        } catch (Exception ignored) {
        }
        try {
            if (layer.hasBlending()) {
                return 0x1;
            }
        } catch (Exception ignored) {
        }
        return 0;
    }

    private static int probablySpriteTex(TextureAtlasSprite sprite, RenderType layer) {
        if (sprite != null && sprite.atlasLocation() != null) {
            int glId = getTextureGlId(sprite.atlasLocation());
            if (glId != 0) {
                return glId;
            }
        }
        return resolveRenderTypeTex(layer);
    }

    // resolve render type tex
    private static int resolveRenderTypeTex(RenderType layer) {
        if (layer == null) {
            return 0;
        }
        try {
            java.lang.reflect.Field stateField = null;
            for (Class<?> c = layer.getClass(); c != null; c = c.getSuperclass()) {
                try {
                    stateField = c.getDeclaredField("state");
                    break;
                } catch (NoSuchFieldException ignored) {
                }
            }
            if (stateField == null) {
                return 0;
            }
            stateField.setAccessible(true);
            Object setup = stateField.get(layer);
            if (setup == null) {
                return 0;
            }
            java.lang.reflect.Field texturesField = null;
            for (Class<?> c = setup.getClass(); c != null; c = c.getSuperclass()) {
                try {
                    texturesField = c.getDeclaredField("textures");
                    break;
                } catch (NoSuchFieldException ignored) {
                }
            }
            if (texturesField == null) {
                return 0;
            }
            texturesField.setAccessible(true);
            Object mapObj = texturesField.get(setup);
            if (!(mapObj instanceof java.util.Map<?, ?> texMap) || texMap.isEmpty()) {
                return 0;
            }
            for (Object binding : texMap.values()) {
                if (binding == null) {
                    continue;
                }
                try {
                    java.lang.reflect.Method locMethod = null;
                    try {
                        locMethod = binding.getClass().getDeclaredMethod("location");
                    } catch (NoSuchMethodException e) {
                        locMethod = binding.getClass().getMethod("location");
                    }
                    locMethod.setAccessible(true);
                    Object idObj = locMethod.invoke(binding);
                    if (idObj instanceof net.minecraft.resources.Identifier identifier) {
                        int glId = getTextureGlId(identifier);
                        if (glId != 0) {
                            return glId;
                        }

                    }
                } catch (Exception ignored) {
                }
            }

            try {
                java.lang.reflect.Method getTextures = setup.getClass().getMethod("getTextures");
                getTextures.setAccessible(true);
                Object map2 = getTextures.invoke(setup);
                if (map2 instanceof java.util.Map<?, ?> m2) {
                    for (Object sampler : m2.values()) {
                        int glId = glIdFromTexAndSampler(sampler);
                        if (glId != 0) {
                            return glId;
                        }
                    }
                }
            } catch (Exception ignored) {
            }
        } catch (Exception ignored) {
        }
        return 0;
    }

    private static int glIdFromTexAndSampler(Object textureAndSampler) {
        if (textureAndSampler == null) {
            return 0;
        }
        try {
            java.lang.reflect.Method viewMethod = null;
            try {
                viewMethod = textureAndSampler.getClass().getDeclaredMethod("textureView");
            } catch (NoSuchMethodException e) {
                viewMethod = textureAndSampler.getClass().getMethod("textureView");
            }
            viewMethod.setAccessible(true);
            Object view = viewMethod.invoke(textureAndSampler);
            if (view == null) {
                return 0;
            }

            for (Class<?> c = view.getClass(); c != null; c = c.getSuperclass()) {
                for (java.lang.reflect.Field f : c.getDeclaredFields()) {
                    try {
                        f.setAccessible(true);
                        Object v = f.get(view);
                        if (GlTextureAccess.gl(v) instanceof GlTextureAccess.Gl gl) {
                            return gl.glId();
                        }
                        if (v != null) {
                            for (Class<?> c2 = v.getClass(); c2 != null
                                    && c2 != Object.class; c2 = c2.getSuperclass()) {
                                for (java.lang.reflect.Field f2 : c2.getDeclaredFields()) {
                                    try {
                                        f2.setAccessible(true);
                                        Object v2 = f2.get(v);
                                        if (GlTextureAccess.gl(v2) instanceof GlTextureAccess.Gl gl2) {
                                            return gl2.glId();
                                        }
                                    } catch (Exception ignored) {
                                    }
                                }
                            }
                        }
                    } catch (Exception ignored) {
                    }
                }
            }
        } catch (Exception ignored) {
        }
        return 0;
    }

    private static int getTextureGlId(net.minecraft.resources.Identifier textureId) {
        try {
            Minecraft mc = Minecraft.getInstance();
            if (mc == null || mc.getTextureManager() == null) {
                return 0;
            }
            TextureHandle texture = GlTextureAccess.handle(textureId);
            if (texture != null && GlTextureAccess
                    .gl(GlTextureAccess.gpuTexture(texture)) instanceof GlTextureAccess.Gl glTexture) {
                return glTexture.glId();
            }
        } catch (Exception ignored) {
        }
        return 0;
    }

    @Override
    public void submitShadow(PoseStack matrices, float radius,
            List<EntityRenderState.ShadowPiece> pieces) {
    }

    @Override
    public void submitNameTag(PoseStack matrices, Vec3 pos, int bgColor,
            Component text, boolean seeThrough, int textColor,
            CameraRenderState camera) {
    }

    @Override
    public void submitText(PoseStack matrices, float x, float y,
            FormattedCharSequence text, boolean shadow,
            Font.DisplayMode layerType, int bgColor, int textColor,
            int light, int sortOrder) {
    }

    @Override
    public void submitTextBackground(PoseStack matrices, float x, float y, float width, float height,
            int color, Font.DisplayMode layerType, int light) {
    }

    @Override
    public void submitFlame(PoseStack matrices, EntityRenderState state,
            Quaternionf rotation) {
    }

    @Override
    public void submitLeash(PoseStack matrices,
            EntityRenderState.LeashState leashData) {
    }

    // submit moving block
    @Override
    public void submitMovingBlock(PoseStack matrices,
            MovingBlockRenderState state, int light) {
        if (state == null || state.blockState == null || vertexConsumer == null) {
            return;
        }
        if (!(vertexConsumer instanceof MetalVertexConsumer metalVertexConsumer)) {
            return;
        }
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.getModelManager() == null) {
            return;
        }
        BlockStateModelSet modelSet = mc.getModelManager().getBlockStateModelSet();
        if (modelSet == null) {
            return;
        }
        BlockStateModel model;
        try {
            model = modelSet.get(state.blockState);
        } catch (Exception ignored) {
            return;
        }
        if (model == null) {
            return;
        }

        int blockAtlasTextureId = getBlockAtlasTextureId();
        if (blockAtlasTextureId == 0) {
            return;
        }

        BlockPos seedPos = state.randomSeedPos != null ? state.randomSeedPos
                : (state.blockPos != null ? state.blockPos : BlockPos.ZERO);
        RandomSource random;
        try {
            random = RandomSource.create();
            random.setSeed(state.blockState.getSeed(seedPos));
        } catch (Exception ignored) {
            random = RandomSource.create();
        }

        java.util.ArrayList<BlockStateModelPart> parts = new java.util.ArrayList<>(4);
        try {
            model.collectParts(random, parts);
        } catch (Exception ignored) {
            return;
        }
        if (parts.isEmpty()) {
            return;
        }

        light = defaultLight != 0 ? defaultLight : 0x00F000F0;
        int start = currentVertCnt();
        for (BlockStateModelPart part : parts) {
            if (part == null) {
                continue;
            }
            for (Direction dir : Direction.values()) {
                java.util.List<BakedQuad> quads;
                try {
                    quads = part.getQuads(dir);
                } catch (Exception ignored) {
                    continue;
                }
                if (quads == null || quads.isEmpty()) {
                    continue;
                }
                for (BakedQuad quad : quads) {
                    if (quad != null) {
                        emitMovingBQuad(metalVertexConsumer, matrices, quad, state, light);
                    }
                }
            }
            java.util.List<BakedQuad> unculled;
            try {
                unculled = part.getQuads(null);
            } catch (Exception ignored) {
                continue;
            }
            if (unculled == null || unculled.isEmpty()) {
                continue;
            }
            for (BakedQuad quad : unculled) {
                if (quad != null) {
                    emitMovingBQuad(metalVertexConsumer, matrices, quad, state, light);
                }
            }
        }
        int end = currentVertCnt();
        if (end > start) {
            requestedGlTexId = blockAtlasTextureId;
        }
    }

    @Override
    public void submitBlockModel(PoseStack matrices, RenderType layer,
            List<BlockStateModelPart> parts, int[] colors,
            int x, int y, int z) {
        if (matrices == null || parts == null || parts.isEmpty() || vertexConsumer == null) {
            return;
        }
        if (!(vertexConsumer instanceof MetalVertexConsumer metalVertexConsumer)) {
            return;
        }
        int blockAtlasTextureId = getBlockAtlasTextureId();
        if (blockAtlasTextureId == 0) {
            return;
        }
        int start = currentVertCnt();
        for (BlockStateModelPart part : parts) {
            if (part == null) {
                continue;
            }
            for (Direction dir : Direction.values()) {
                java.util.List<BakedQuad> quads;
                try {
                    quads = part.getQuads(dir);
                } catch (Exception ignored) {
                    continue;
                }
                if (quads == null || quads.isEmpty()) {
                    continue;
                }
                for (BakedQuad quad : quads) {
                    if (quad != null) {
                        emitBModelQuad(metalVertexConsumer, matrices, quad, colors,
                                defaultLight != 0 ? defaultLight : 0x00F000F0);
                    }
                }
            }
            java.util.List<BakedQuad> unculled;
            try {
                unculled = part.getQuads(null);
            } catch (Exception ignored) {
                continue;
            }
            if (unculled == null || unculled.isEmpty()) {
                continue;
            }
            for (BakedQuad quad : unculled) {
                if (quad != null) {
                    emitBModelQuad(metalVertexConsumer, matrices, quad, colors,
                            defaultLight != 0 ? defaultLight : 0x00F000F0);
                }
            }
        }
        int end = currentVertCnt();
        if (end > start) {
            if (requestedGlTexId == 0) {
                requestedGlTexId = blockAtlasTextureId;
            }
            DrawSegment seg = new DrawSegment();
            seg.startVertex = start;
            seg.vertexCount = end - start;
            seg.glTextureId = blockAtlasTextureId;
            seg.renderFlags = renderFlagsFor(layer);
            segments.add(seg);
        }
    }

    @Override
    public <S> void submitCrumblingOverlay(Model<? super S> model, S state, PoseStack matrices,
            RenderType layer, int light, int overlay, int color,
            ModelFeatureRenderer.CrumblingOverlay crumbling) {
    }

    private static java.util.List<?> breakingLocations() {
        try {
            java.lang.reflect.Field f = ModelBakery.class.getDeclaredField("BREAKING_LOCATIONS");
            f.setAccessible(true);
            return (java.util.List<?>) f.get(null);
        } catch (ReflectiveOperationException e) {
            return java.util.List.of();
        }
    }

    @Override
    public void submitBreakingBlockModel(PoseStack matrices,
            List<BlockStateModelPart> parts, int progress, boolean oit) {
        if (matrices == null || parts == null || progress < 0 ||
                progress >= breakingLocations().size() ||
                !(vertexConsumer instanceof MetalVertexConsumer mvc)) {
            return;
        }
        TextureHandle texture = GlTextureAccess
                .handle((net.minecraft.resources.Identifier) breakingLocations().get(progress));
        if (!(GlTextureAccess.gl(GlTextureAccess.gpuTexture(texture)) instanceof GlTextureAccess.Gl gl))
            return;
        int start = mvc.getVertexCount();
        for (BlockStateModelPart part : parts) {
            for (Direction face : Direction.values()) {
                emitBreakingQuads(mvc, matrices, part.getQuads(face));
            }
            emitBreakingQuads(mvc, matrices, part.getQuads(null));
        }
        int end = mvc.getVertexCount();
        if (end > start) {
            DrawSegment segment = new DrawSegment();
            segment.startVertex = start;
            segment.vertexCount = end - start;
            segment.glTextureId = gl.glId();
            segment.renderFlags = 0x10;
            segments.add(segment);
        }
    }

    private void emitBreakingQuads(MetalVertexConsumer mvc, PoseStack matrices, List<BakedQuad> quads) {
        for (BakedQuad quad : quads) {
            Direction face = quad.direction();
            for (int i = 0; i < 4; i++) {
                var local = quad.position(i);
                float u = switch (face) {
                    case DOWN, UP, SOUTH -> local.x();
                    case NORTH -> 1 - local.x();
                    case WEST -> local.z();
                    case EAST -> 1 - local.z();
                };
                float v = switch (face) {
                    case DOWN -> 1 - local.z();
                    case UP -> local.z();
                    default -> 1 - local.y();
                };
                Vector3f position = matrices.last().pose().transformPosition(new Vector3f(local));
                mvc.vertex(position.x, position.y, position.z, 0xFFFFFFFF, u, v, 0,
                        0x00F000F0, face.getStepX(), face.getStepY(), face.getStepZ());
            }
        }
    }

    @Override
    public void submitItem(PoseStack matrices, ItemDisplayContext context,
            int light, int overlay, int color, int[] tintColors,
            net.minecraft.client.resources.model.geometry.ItemQuads itemQuads,
            ItemStackRenderState.FoilType foilType) {
        if (matrices == null || itemQuads == null || itemQuads.isEmpty() || vertexConsumer == null) {
            return;
        }
        if (!(vertexConsumer instanceof MetalVertexConsumer metalVertexConsumer)) {
            return;
        }
        List<BakedQuad> quads = itemQuads.all();
        int start = currentVertCnt();
        int actualLight = light != 0 ? light : (defaultLight != 0 ? defaultLight : 0x00F000F0);
        for (BakedQuad quad : quads) {
            if (quad == null) {
                continue;
            }
            int tintIndex;
            boolean shade;
            int emission;
            try {
                tintIndex = quad.materialInfo().tintIndex();
                shade = true;
                emission = quad.materialInfo().lightEmission();
            } catch (Exception ignored) {
                tintIndex = -1;
                shade = true;
                emission = 0;
            }
            int baseColor = color != 0 ? color : 0xFFFFFFFF;
            if ((baseColor & 0xFF000000) == 0) {
                baseColor |= 0xFF000000;
            }
            if (tintIndex >= 0 && tintColors != null && tintIndex < tintColors.length) {
                int tint = tintColors[tintIndex];
                if (tint != -1 && tint != 0) {
                    if ((tint & 0xFF000000) == 0) {
                        tint |= 0xFF000000;
                    }
                    int r1 = ((baseColor >> 16) & 0xFF) * ((tint >> 16) & 0xFF) / 255;
                    int g1 = ((baseColor >> 8) & 0xFF) * ((tint >> 8) & 0xFF) / 255;
                    int b1 = (baseColor & 0xFF) * (tint & 0xFF) / 255;
                    baseColor = (0xFF << 24) | (r1 << 16) | (g1 << 8) | b1;
                }
            }
            float shadeFactor = 1.0f;
            if (shade) {
                shadeFactor = diffuseShade(null, quad.direction());
            }
            if (shadeFactor != 1.0f) {
                int r = Math.min(255, (int) (((baseColor >> 16) & 0xFF) * shadeFactor));
                int g = Math.min(255, (int) (((baseColor >> 8) & 0xFF) * shadeFactor));
                int b = Math.min(255, (int) ((baseColor & 0xFF) * shadeFactor));
                baseColor = (baseColor & 0xFF000000) | (r << 16) | (g << 8) | b;
            }
            int quadLight = emission > 0 ? 0x00F000F0 : actualLight;
            emitBakedQuadVerts(metalVertexConsumer, matrices, quad, baseColor, quadLight);
        }
        int end = currentVertCnt();
        if (end > start) {
            int texId = resolveItemTex(quads);
            if (texId == 0) {
                texId = getBlockAtlasTextureId();
            }
            if (texId == 0) {
                texId = getItemsAtlasTexId();
            }
            if (texId != 0) {
                requestedGlTexId = texId;
            }
            DrawSegment seg = new DrawSegment();
            seg.startVertex = start;
            seg.vertexCount = end - start;
            seg.glTextureId = texId;
            seg.renderFlags = 0;
            segments.add(seg);
        }
    }

    @Override
    public void submitCustomGeometry(PoseStack matrices, RenderType layer,
            SubmitNodeCollector.CustomGeometryRenderer custom) {
        if (custom != null) {
            int start = currentVertCnt();
            custom.render(matrices.last(), vertexConsumer);
            int end = currentVertCnt();
            if (start >= 0 && end > start) {
                int glId = resolveRenderTypeTex(layer);
                if (glId != 0) {
                    requestedGlTexId = glId;
                }
                DrawSegment seg = new DrawSegment();
                seg.startVertex = start;
                seg.vertexCount = end - start;
                seg.glTextureId = glId;
                seg.renderFlags = renderFlagsFor(layer);
                segments.add(seg);
            }
        }
    }

    @Override
    public void submitShapeOutline(PoseStack matrices, net.minecraft.world.phys.shapes.VoxelShape shape,
            RenderType layer, int color, float lineWidth, boolean depthTest) {
    }

    @Override
    public void submitQuadParticleGroup(net.minecraft.client.renderer.state.level.QuadParticleRenderState state) {
    }

    @Override
    public void submitGizmoPrimitives(net.minecraft.client.renderer.gizmos.DrawableGizmoPrimitives.Group group,
            CameraRenderState camera, boolean depthTest) {
    }

    private static void invokeSetupAnim(Model<?> model, Object state) {
        try {
            Method method = model.getClass().getMethod("setupAnim", Object.class);
            method.invoke(model, state);
        } catch (ReflectiveOperationException ignored) {
        }
    }

    private void invokeRenderToBuf(Model<?> model, PoseStack matrices, VertexConsumer vertexConsumer,
            int light, int overlay, int color) {
        try {
            Method method = model.getClass().getMethod(
                    "renderToBuffer", PoseStack.class, VertexConsumer.class, int.class,
                    int.class, int.class);
            method.invoke(model, matrices, vertexConsumer, light, overlay, color);
        } catch (ReflectiveOperationException ignored) {
            try {
                Method rootMethod = model.getClass().getMethod("root");
                Object root = rootMethod.invoke(model);
                if (root instanceof ModelPart modelPart) {
                    modelPart.render(matrices, vertexConsumer, light, overlay, color);
                }
            } catch (ReflectiveOperationException ignoredAgain) {
            }
        }
    }

    private void emitMovingBQuad(MetalVertexConsumer mvc, PoseStack matrices,
            BakedQuad quad, MovingBlockRenderState state, int light) {
        int tintIndex;
        boolean shade;
        int emission;
        try {
            tintIndex = quad.materialInfo().tintIndex();
            shade = true;
            emission = quad.materialInfo().lightEmission();
        } catch (Exception ignored) {
            tintIndex = -1;
            shade = true;
            emission = 0;
        }
        int baseColor = 0xFFFFFFFF;
        if (tintIndex >= 0) {
            baseColor = resolveBTint(state.blockState, state,
                    state.blockPos != null ? state.blockPos : BlockPos.ZERO, tintIndex);
        }
        float shadeFactor = 1.0f;
        if (shade) {
            shadeFactor = diffuseShade(state, quad.direction());
        }
        if (shadeFactor != 1.0f) {
            int r = Math.min(255, (int) (((baseColor >> 16) & 0xFF) * shadeFactor));
            int g = Math.min(255, (int) (((baseColor >> 8) & 0xFF) * shadeFactor));
            int b = Math.min(255, (int) ((baseColor & 0xFF) * shadeFactor));
            baseColor = (baseColor & 0xFF000000) | (r << 16) | (g << 8) | b;
        }
        if (emission > 0) {
            light = 0x00F000F0;
        }
        emitBakedQuadVerts(mvc, matrices, quad, baseColor, light);
    }

    private void emitBModelQuad(MetalVertexConsumer mvc, PoseStack matrices,
            BakedQuad quad, int[] colors, int light) {
        int tintIndex;
        boolean shade;
        int emission;
        try {
            tintIndex = quad.materialInfo().tintIndex();
            shade = true;
            emission = quad.materialInfo().lightEmission();
        } catch (Exception ignored) {
            tintIndex = -1;
            shade = true;
            emission = 0;
        }
        int baseColor = 0xFFFFFFFF;
        if (tintIndex >= 0 && colors != null && tintIndex < colors.length) {
            int c = colors[tintIndex];
            if ((c & 0xFF000000) == 0) {
                c |= 0xFF000000;
            }
            baseColor = c;
        }
        float shadeFactor = 1.0f;
        if (shade) {
            shadeFactor = diffuseShade(null, quad.direction());
        }
        if (shadeFactor != 1.0f) {
            int r = Math.min(255, (int) (((baseColor >> 16) & 0xFF) * shadeFactor));
            int g = Math.min(255, (int) (((baseColor >> 8) & 0xFF) * shadeFactor));
            int b = Math.min(255, (int) ((baseColor & 0xFF) * shadeFactor));
            baseColor = (baseColor & 0xFF000000) | (r << 16) | (g << 8) | b;
        }
        if (emission > 0) {
            light = 0x00F000F0;
        }
        emitBakedQuadVerts(mvc, matrices, quad, baseColor, light);
    }

    private static float diffuseShade(MovingBlockRenderState state, Direction dir) {
        if (dir == null) {
            return 1.0f;
        }
        if (state != null) {
            try {
                if (state.cardinalLighting() != null) {
                    return state.cardinalLighting().byFace(dir);
                }
            } catch (Exception ignored) {
            }
        }
        return switch (dir) {
            case DOWN -> 0.5f;
            case UP -> 1.0f;
            case NORTH, SOUTH -> 0.8f;
            case WEST, EAST -> 0.6f;
        };
    }

    private static final float ENTITY_SHADER_LX = 0.2f;
    private static final float ENTITY_SHADER_LY = 1.0f;
    private static final float ENTITY_SHADER_LZ = 0.5f;

    private void emitBakedQuadVerts(MetalVertexConsumer mvc, PoseStack matrices,
            BakedQuad quad, int color, int light) {
        float invLen = 1.0f / (float) Math.sqrt(
                ENTITY_SHADER_LX * ENTITY_SHADER_LX + ENTITY_SHADER_LY * ENTITY_SHADER_LY
                        + ENTITY_SHADER_LZ * ENTITY_SHADER_LZ);
        float nnx = ENTITY_SHADER_LX * invLen;
        float nny = ENTITY_SHADER_LY * invLen;
        float nnz = ENTITY_SHADER_LZ * invLen;
        for (int i = 0; i < 4; i++) {
            org.joml.Vector3fc pos;
            long packed;
            try {
                pos = quad.position(i);
                packed = quad.packedUV(i);
            } catch (Exception ignored) {
                return;
            }
            float u = Float.intBitsToFloat((int) packed);
            float v = Float.intBitsToFloat((int) (packed >> 32));
            Vector3f p = new Vector3f(pos.x(), pos.y(), pos.z());
            try {
                matrices.last().pose().transformPosition(p);
            } catch (Exception ignored) {
            }
            mvc.vertex(p.x, p.y, p.z, color, u, v, 0, light, nnx, nny, nnz);
        }
    }

    private static int resolveBTint(BlockState blockState,
            net.minecraft.client.renderer.block.BlockAndTintGetter level,
            BlockPos pos, int tintIndex) {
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
            if (level != null && pos != null) {
                rgb = source.colorInWorld(blockState, level, pos);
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

    private void emitVertex(MetalVertexConsumer metalVertexConsumer,
            PoseStack matrices, float x, float y, float z,
            float u, float v, int color, int light,
            Vector3f normal) {
        Vector3f position = new Vector3f(x, y, z);
        matrices.last().pose().transformPosition(position);
        metalVertexConsumer.vertex(position.x, position.y, position.z, color, u, v,
                0, light, normal.x, normal.y, normal.z);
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
                    if (!isCompatibleParameter(parameterTypes[index], args[index])) {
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

    private boolean isCompatibleParameter(Class<?> parameterType, Object arg) {
        if (arg == null) {
            return !parameterType.isPrimitive();
        }
        if (parameterType.isInstance(arg)) {
            return true;
        }
        if (parameterType == boolean.class && arg instanceof Boolean) {
            return true;
        }
        return false;
    }

    private int getBlockAtlasTextureId() {
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.getTextureManager() == null) {
            return 0;
        }
        TextureHandle atlasTexture = GlTextureAccess.handle(TextureAtlas.LOCATION_BLOCKS);
        if (atlasTexture != null && GlTextureAccess
                .gl(GlTextureAccess.gpuTexture(atlasTexture)) instanceof GlTextureAccess.Gl glTexture) {
            return glTexture.glId();
        }
        return 0;
    }

    private int getItemsAtlasTexId() {
        Minecraft mc = Minecraft.getInstance();
        if (mc == null || mc.getTextureManager() == null) {
            return 0;
        }
        TextureHandle atlasTexture = GlTextureAccess.handle(TextureAtlas.LOCATION_ITEMS);
        if (atlasTexture != null && GlTextureAccess
                .gl(GlTextureAccess.gpuTexture(atlasTexture)) instanceof GlTextureAccess.Gl glTexture) {
            return glTexture.glId();
        }
        return 0;
    }

    private int resolveItemTex(List<BakedQuad> quads) {
        if (quads != null) {
            for (BakedQuad quad : quads) {
                if (quad == null) {
                    continue;
                }
                try {
                    TextureAtlasSprite sprite = quad.materialInfo().sprite();
                    if (sprite != null && sprite.atlasLocation() != null) {
                        int glId = getTextureGlId(sprite.atlasLocation());
                        if (glId != 0) {
                            return glId;
                        }
                    }
                } catch (Exception ignored) {
                }
            }
        }
        int blockId = getBlockAtlasTextureId();
        if (blockId != 0) {
            return blockId;
        }
        return getItemsAtlasTexId();
    }
}
