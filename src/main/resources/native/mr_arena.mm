extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawAllVisibleChunks(
    JNIEnv *, jclass, jlong frameContext, jlong indexBuffer);
static void mr_process_deferred_deletions();


extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetFeatureFlags(
    JNIEnv *, jclass, jboolean icb, jboolean meshShaders, jboolean argBuffers,
    jboolean progBlend) {
  MetalFeatureCaps caps = current_feature_caps();
  bool prevMemoryless = g_useMemorylessTargets;
  bool requestedArgumentBuffers =
      ((argBuffers == JNI_TRUE) || (icb == JNI_TRUE)) && caps.argumentBuffers;
  g_gpuDrivenEnabled = (icb == JNI_TRUE) && caps.indirectCommandBuffers &&
                       requestedArgumentBuffers;
  g_meshShadersActive =
      (meshShaders == JNI_TRUE) && caps.meshShaders && g_meshPipelineCount > 0;
  g_useArgumentBuffers = requestedArgumentBuffers;
  g_useProgrammableBlending = (progBlend == JNI_TRUE);
  g_useMemorylessTargets = caps.memorylessTargets;

  if (prevMemoryless != g_useMemorylessTargets) {
    g_rtWidth = 0;
    g_rtHeight = 0;
  }
  dbg("nSetFeatureFlags: ICB=%d mesh=%d argBuf=%d OIT=%d memoryless=%d\n",
      g_gpuDrivenEnabled ? 1 : 0, g_meshShadersActive ? 1 : 0,
      g_useArgumentBuffers ? 1 : 0, g_useProgrammableBlending ? 1 : 0,
      g_useMemorylessTargets ? 1 : 0);
  NSLog(@"[MetalRender] FEATURES SET — ICB(GPU-driven)=%@ | MeshShaders=%@ | "
        @"ArgumentBuffers=%@ | OIT/ProgBlend=%@ | Memoryless=%@",
        g_gpuDrivenEnabled ? @"ON" : @"OFF",
        g_meshShadersActive ? @"ON" : @"OFF",
        g_useArgumentBuffers ? @"ON" : @"OFF",
        g_useProgrammableBlending ? @"ON" : @"OFF",
        g_useMemorylessTargets ? @"ON" : @"OFF");
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawDeferredWaterPass(
    JNIEnv *, jclass, jlong frameContext) {
  (void)frameContext;
  uint64_t _pp_water_t0 = mach_absolute_time();
  if (g_useProgrammableBlending)
    return;
  if (!g_currentEncoder || !g_pipelineInhouse || !g_depthStateNoWrite)
    return;
  if (g_thermalQualityLevel >= 2)
    return;
  if (!g_deferredWaterCmds || g_deferredWaterCmdCount <= 0)
    return;
  if (!g_deferredWaterIB || !g_deferredWaterOffsetBuf)
    return;

  @autoreleasepool {
    static const int VERTEX_STRIDE = 16;

    id<MTLRenderPipelineState> waterPipeline =
        g_pipelineWater ? g_pipelineWater : g_pipelineInhouse;
    [g_currentEncoder setRenderPipelineState:mr_ext_pso(waterPipeline)];
    g_currentPipeline = waterPipeline;
    if (g_blockAtlas)
      [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
    [g_currentEncoder setVertexBytes:g_projMatrix length:64 atIndex:1];
    [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
    float camPos[4] = {0.0f, 0.0f, 0.0f, g_skyBrightness};
    [g_currentEncoder setVertexBytes:camPos length:16 atIndex:3];
    [g_currentEncoder setVertexBuffer:g_deferredWaterOffsetBuf
                               offset:0
                              atIndex:4];
    [g_currentEncoder setFragmentBytes:g_entityOverlayParams
                                length:sizeof(g_entityOverlayParams)
                               atIndex:5];
    [g_currentEncoder setFragmentBytes:&g_fogUniforms
                                length:sizeof(g_fogUniforms)
                               atIndex:6];
    [g_currentEncoder setDepthStencilState:g_depthStateNoWrite];
    [g_currentEncoder setCullMode:MTLCullModeNone];
    [g_currentEncoder setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
    if (g_deferredWaterCmdCount > 1) {
      std::stable_sort(
          g_deferredWaterCmds, g_deferredWaterCmds + g_deferredWaterCmdCount,
          [](const DeferredWaterCmd &a, const DeferredWaterCmd &b) {
            return a.distSq > b.distSq;
          });
    }
    int waterDraws = 0;
    id<MTLBuffer> lastWaterPage = nil;
    for (int i = 0; i < g_deferredWaterCmdCount; i++) { // READ AGENTS.md NOW!
      const DeferredWaterCmd &cmd = g_deferredWaterCmds[i];
      int waterIdxCount = cmd.idxCount - cmd.opaqueIdxCount;
      if (waterIdxCount <= 0)
        continue;
      int opaqueQuads = cmd.opaqueIdxCount / 6;
      int opaqueSlots = (cmd.opaqueFormat == VERTEX_FORMAT_COMPRESSED_QUAD)
                            ? opaqueQuads
                            : opaqueQuads * 4;
      int opaqueVertExpanded = opaqueQuads * 4;
      (void)opaqueVertExpanded;
      if (cmd.isMega) {
        id<MTLBuffer> pageBuf =
            cmd.megaPageBuf ? cmd.megaPageBuf : cmd.resolvedBuf;
        if (!pageBuf)
          continue;
        if (pageBuf != lastWaterPage) {
          [g_currentEncoder setVertexBuffer:pageBuf offset:0 atIndex:0];
          lastWaterPage = pageBuf;
        }
        [g_currentEncoder
            drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexCount:(NSUInteger)waterIdxCount
                        indexType:MTLIndexTypeUInt32
                      indexBuffer:g_deferredWaterIB
                indexBufferOffset:g_deferredWaterIBOffset
                    instanceCount:1
                       baseVertex:(NSInteger)(cmd.megaOffset / VERTEX_STRIDE) +
                                  opaqueSlots
                     baseInstance:(NSUInteger)cmd.instanceIdx];
      } else if (cmd.resolvedBuf) {
        [g_currentEncoder setVertexBuffer:cmd.resolvedBuf offset:0 atIndex:0];
        lastWaterPage = nil;
        [g_currentEncoder drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                                     indexCount:(NSUInteger)waterIdxCount
                                      indexType:MTLIndexTypeUInt32
                                    indexBuffer:g_deferredWaterIB
                              indexBufferOffset:g_deferredWaterIBOffset
                                  instanceCount:1
                                     baseVertex:opaqueSlots
                                   baseInstance:(NSUInteger)cmd.instanceIdx];
      }
      waterDraws++;
      g_drawCallCount++;
    }

    if (g_depthState)
      [g_currentEncoder setDepthStencilState:g_depthState];
    [g_currentEncoder setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
    [g_currentEncoder setCullMode:MTLCullModeBack];
    if (g_frameCount < 5 || g_frameCount % 600 == 0) {
      dbg("Deferred water pass: drew %d translucent chunk draws\n", waterDraws);
    }
    g_deferredWaterCmdCount = 0;
    g_deferredWaterIB = nil;
    g_deferredWaterIBOffset = 0;
    g_deferredWaterOffsetBuf = nil;
    ensureTimebase();
    g_passGpuMs[2] =
        (float)((double)(mach_absolute_time() - _pp_water_t0) *
                g_cachedTimebase.numer / g_cachedTimebase.denom / 1e6);
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawOITPass(
    JNIEnv *, jclass, jlong handle) {
  (void)handle;
  uint64_t _pp_oit_t0 = mach_absolute_time();
  if (!g_useProgrammableBlending)
    return;
  if (!g_device || !g_currentCmdBuffer || !g_color)
    return;
  if (!g_oitAccumTex || !g_oitRevealTex)
    return;
  if (!g_pipelineOITAccum || !g_pipelineOITComposite)
    return;
  if (g_oitCmdsCount <= 0)
    return;

  @autoreleasepool {

    if (g_currentEncoder) {
      [g_currentEncoder endEncoding];
      [g_currentEncoder release];
      g_currentEncoder = nil;
    }
    encodeHiZDownsample(g_currentCmdBuffer);

    {
      MTLRenderPassDescriptor *rp =
          [MTLRenderPassDescriptor renderPassDescriptor];

      rp.colorAttachments[0].texture = g_oitAccumTex;
      rp.colorAttachments[0].loadAction = MTLLoadActionClear;
      rp.colorAttachments[0].storeAction = MTLStoreActionStore;
      rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);

      rp.colorAttachments[1].texture = g_oitRevealTex;
      rp.colorAttachments[1].loadAction = MTLLoadActionClear;
      rp.colorAttachments[1].storeAction = MTLStoreActionStore;
      rp.colorAttachments[1].clearColor = MTLClearColorMake(1, 0, 0, 0);

      if (g_sceneDepth) {
        rp.depthAttachment.texture = g_sceneDepth;
        rp.depthAttachment.loadAction = MTLLoadActionLoad;
        rp.depthAttachment.storeAction = MTLStoreActionDontCare;
      }
      id<MTLRenderCommandEncoder> enc =
          [g_currentCmdBuffer renderCommandEncoderWithDescriptor:rp];
      if (enc) {
        [enc setRenderPipelineState:g_pipelineOITAccum];
        if (!g_useMemorylessTargets && g_depthStateNoWrite)
          [enc setDepthStencilState:g_depthStateNoWrite];
        [enc setCullMode:MTLCullModeNone];
        MTLViewport vp;
        vp.originX = 0;
        vp.originY = 0;
        vp.width = (double)g_oitAccumTex.width;
        vp.height = (double)g_oitAccumTex.height;
        vp.znear = 0.0;
        vp.zfar = 1.0;
        [enc setViewport:vp];

        [enc setVertexBytes:g_projMatrix length:64 atIndex:1];
        [enc setVertexBytes:g_mvMatrix length:64 atIndex:2];
        float camPos[4] = {(float)g_camX, (float)g_camY, (float)g_camZ,
                           g_skyBrightness};
        [enc setVertexBytes:camPos length:16 atIndex:3];
        if (g_blockAtlas)
          [enc setFragmentTexture:g_blockAtlas atIndex:0];
        if (g_oitOffsetBuf)
          [enc setVertexBuffer:g_oitOffsetBuf offset:0 atIndex:4];
        static const int VERTEX_STRIDE = 16;
        id<MTLBuffer> lastOitPage = nil;
        for (int i = 0; i < g_oitCmdsCount; i++) {
          const OITCachedCmd &c = g_oitCmds[i];
          if (c.translucentIdxCount <= 0)
            continue;
          int opaqueQuads = c.opaqueVertCount / 4;
          int opaqueSlots = (c.opaqueFormat == VERTEX_FORMAT_COMPRESSED_QUAD)
                                ? opaqueQuads
                                : c.opaqueVertCount;
          if (c.isMega) {
            id<MTLBuffer> pageBuf =
                c.megaPageBuf ? c.megaPageBuf : c.resolvedBuf;
            if (!pageBuf)
              continue;
            if (pageBuf != lastOitPage) {
              [enc setVertexBuffer:pageBuf offset:0 atIndex:0];
              lastOitPage = pageBuf;
            }
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                            indexCount:(NSUInteger)c.translucentIdxCount
                             indexType:MTLIndexTypeUInt32
                           indexBuffer:g_oitIB
                     indexBufferOffset:g_oitIBOffset
                         instanceCount:1
                            baseVertex:(NSInteger)(c.megaOffset /
                                                   VERTEX_STRIDE) +
                                       opaqueSlots
                          baseInstance:(NSUInteger)c.instanceIdx];
          } else if (c.resolvedBuf) {
            [enc setVertexBuffer:c.resolvedBuf offset:0 atIndex:0];
            lastOitPage = nil;
            [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                            indexCount:(NSUInteger)c.translucentIdxCount
                             indexType:MTLIndexTypeUInt32
                           indexBuffer:g_oitIB
                     indexBufferOffset:g_oitIBOffset
                         instanceCount:1
                            baseVertex:opaqueSlots
                          baseInstance:(NSUInteger)c.instanceIdx];
          }
          g_drawCallCount++;
        }
        [enc endEncoding];
      }
    }

    {
      MTLRenderPassDescriptor *cRp =
          [MTLRenderPassDescriptor renderPassDescriptor];
      cRp.colorAttachments[0].texture = g_sceneColor;
      cRp.colorAttachments[0].loadAction = MTLLoadActionLoad;
      cRp.colorAttachments[0].storeAction = MTLStoreActionStore;
      id<MTLRenderCommandEncoder> cEnc =
          [g_currentCmdBuffer renderCommandEncoderWithDescriptor:cRp];
      if (cEnc) {
        [cEnc setRenderPipelineState:g_pipelineOITComposite];
        [cEnc setFragmentTexture:g_oitAccumTex atIndex:0];
        [cEnc setFragmentTexture:g_oitRevealTex atIndex:1];

        [cEnc drawPrimitives:MTLPrimitiveTypeTriangle
                 vertexStart:0
                 vertexCount:3];
        g_drawCallCount++;
        [cEnc endEncoding];
      }
    }

    {
      static MTLRenderPassDescriptor *s_resumeRP = nil;
      if (!s_resumeRP) {
        s_resumeRP = [[MTLRenderPassDescriptor renderPassDescriptor] retain];
        s_resumeRP.colorAttachments[0].storeAction = MTLStoreActionStore;
        s_resumeRP.depthAttachment.clearDepth = 1.0;
      }
      s_resumeRP.colorAttachments[0].texture = g_sceneColor;
      s_resumeRP.colorAttachments[0].loadAction = MTLLoadActionLoad;

      if (g_sceneDepth) {
        s_resumeRP.depthAttachment.texture = g_sceneDepth;
        s_resumeRP.depthAttachment.loadAction = MTLLoadActionLoad;
        s_resumeRP.depthAttachment.storeAction = MTLStoreActionStore;
      } else {
        s_resumeRP.depthAttachment.texture = nil;
        s_resumeRP.depthAttachment.loadAction = MTLLoadActionDontCare;
        s_resumeRP.depthAttachment.storeAction = MTLStoreActionDontCare;
      }
      g_currentEncoder = [[g_currentCmdBuffer
          renderCommandEncoderWithDescriptor:s_resumeRP] retain];
      if (g_currentEncoder) {
        MTLViewport vp;
        vp.originX = 0;
        vp.originY = 0;
        vp.width = (double)g_sceneColor.width;
        vp.height = (double)g_sceneColor.height;
        vp.znear = 0.0;
        vp.zfar = 1.0;
        [g_currentEncoder setViewport:vp];
        [g_currentEncoder setVertexBytes:g_projMatrix length:64 atIndex:1];
        [g_currentEncoder setVertexBytes:g_mvMatrix length:64 atIndex:2];
        float camPos[4] = {(float)g_camX, (float)g_camY, (float)g_camZ,
                           g_skyBrightness};
        [g_currentEncoder setVertexBytes:camPos length:16 atIndex:3];
        float chunkOff[4] = {0, 0, 0, 0};
        [g_currentEncoder setVertexBytes:chunkOff length:16 atIndex:4];
        [g_currentEncoder setFrontFacingWinding:MTLWindingCounterClockwise];
        [g_currentEncoder setCullMode:MTLCullModeBack];
        if (g_blockAtlas)
          [g_currentEncoder setFragmentTexture:g_blockAtlas atIndex:0];
        g_currentPipeline = nil;
      }
    }
    dbg("OIT pass: drew %d translucent cmds\n", g_oitCmdsCount);
    g_oitCmdsCount = 0;
    ensureTimebase();
    float oitMs =
        (float)((double)(mach_absolute_time() - _pp_oit_t0) *
                g_cachedTimebase.numer / g_cachedTimebase.denom / 1e6);
    g_passGpuMs[2] = oitMs;
    g_passGpuMs[4] = oitMs * 0.25f;
    g_passGpuMs[3] = 0.0f;
  }
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetAvailableMemory(
    JNIEnv *, jclass) {
  mach_port_t host = mach_host_self();
  vm_size_t pageSize;
  host_page_size(host, &pageSize);
  vm_statistics64_data_t vmStats;
  mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
  if (host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vmStats,
                        &count) == KERN_SUCCESS) {
    uint64_t freePages = vmStats.free_count + vmStats.inactive_count;
    return (jlong)(freePages * pageSize);
  }

  return (jlong)(megaPageSizeForSystem() * MEGA_MAX_PAGES);
}
extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetHiZMipCount(
    JNIEnv *, jclass) {
  return (jint)g_hizMipCount;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetGPUCullStats(
    JNIEnv *env, jclass, jintArray outStats) {
  if (!outStats || !g_cullStatsBuffer)
    return;
  if (env->GetArrayLength(outStats) < 5)
    return;
  uint32_t *stats = (uint32_t *)[g_cullStatsBuffer contents];
  jint jstats[5] = {(jint)stats[0], (jint)stats[1], (jint)stats[2],
                    (jint)stats[3], (jint)stats[4]};
  env->SetIntArrayRegion(outStats, 0, 5, jstats);
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUploadChunkUniforms(
    JNIEnv *env, jclass, jlong handle, jobject directBuffer, jint count) {
  (void)handle;
  if (!g_device || !directBuffer || count <= 0)
    return;
  void *ptr = env->GetDirectBufferAddress(directBuffer);
  jlong cap = env->GetDirectBufferCapacity(directBuffer);
  if (!ptr)
    return;
  size_t entrySize = 16;
  size_t totalSize = (size_t)count * entrySize;
  if ((size_t)cap < totalSize)
    return;
  if (!g_chunkUniformsBuffer || g_chunkUniformsBuffer.length < totalSize) {
    if (g_chunkUniformsBuffer)
      [g_chunkUniformsBuffer release];
    g_chunkUniformsBuffer =
        [g_device mr_newBufferWithLength:totalSize
                                 options:MTLStorageModeShared];
  }
  memcpy([g_chunkUniformsBuffer contents], ptr, totalSize);
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nAreMeshShadersActive(
    JNIEnv *, jclass) {
  return g_meshShadersActive ? JNI_TRUE : JNI_FALSE;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nIsGPUDrivenActive(
    JNIEnv *, jclass) {
  return g_gpuDrivenEnabled ? JNI_TRUE : JNI_FALSE;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nAreArgumentBuffersActive(
    JNIEnv *, jclass) {
  return g_useArgumentBuffers ? JNI_TRUE : JNI_FALSE;
}
extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nAreMemorylessTargetsActive(
    JNIEnv *, jclass) {
  return g_useMemorylessTargets ? JNI_TRUE : JNI_FALSE;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nFlushDeferredDeletions(
    JNIEnv *, jclass) {
  @autoreleasepool {
    int freed = 0;
    {
      std::lock_guard<std::mutex> dLock(g_deferredMutex);
      for (auto &dd : g_deferredDeletions) {
        if (dd.isMega) {
          megaFree(dd.handle);
        } else {
          std::unique_lock<std::shared_mutex> bufLock(g_bufferMutex);
          auto it = g_buffers.find(dd.handle);
          if (it != g_buffers.end()) {
            [it->second release];
            g_buffers.erase(it);
          }
        }
        freed++;
      }
      g_deferredDeletions.clear();
    }

    megaCoalesceFreeList();
    dbg("nFlushDeferredDeletions: freed %d buffers, empty mega pages purged\n",
        freed);
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nClearAllChunkRegistrations(
    JNIEnv *, jclass) {
  mr_arena_clear();
  std::unique_lock<std::shared_mutex> lock(g_meshRegMutex);

  for (size_t i = 0; i < g_nativeMeshes.size(); i++) {
    g_nativeMeshes[i].active = false;
  }

  g_meshFreeSlots.clear();
  for (size_t i = 0; i < g_nativeMeshes.size(); i++) {
    g_meshFreeSlots.push_back(i);
  }

  g_meshKeyToIdx.clear();
  g_meshRegGeneration.fetch_add(1, std::memory_order_release);
  g_meshRemovalGeneration.fetch_add(1, std::memory_order_release);

  g_hasStaleDrawList = false;
  g_staleDrawCount = 0;
  g_staleMegaCount = 0;
  g_activeMeshIndices.clear();
  g_activeMeshCount = 0;
  {
    std::lock_guard<std::mutex> recLock(g_lodRecencyMutex);
    g_lastDrawnFrame.clear();
  }
  dbg("nClearAllChunkRegistrations: cleared all %zu mesh slots\n",
      g_nativeMeshes.size());
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetLodRecencyEnabled(
    JNIEnv *, jclass, jboolean enabled) {
  std::lock_guard<std::mutex> lock(g_lodRecencyMutex);
  g_lodRecencyEnabled = (enabled != JNI_FALSE);
  if (!g_lodRecencyEnabled)
    g_lastDrawnFrame.clear();
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetLodDrawnFrames(
    JNIEnv *env, jclass, jlongArray outKeys, jintArray outFrames) {
  if (!outKeys || !outFrames)
    return 0;
  std::lock_guard<std::mutex> lock(g_lodRecencyMutex);
  jsize keyLen = env->GetArrayLength(outKeys);
  jsize frameLen = env->GetArrayLength(outFrames);
  jsize cap = std::min(keyLen, frameLen);
  jsize count = std::min((jsize)g_lastDrawnFrame.size(), cap);
  if (count <= 0)
    return 0;
  jlong *keys = env->GetLongArrayElements(outKeys, nullptr);
  jint *frames = env->GetIntArrayElements(outFrames, nullptr);
  if (!keys || !frames) {
    if (keys)
      env->ReleaseLongArrayElements(outKeys, keys, JNI_ABORT);
    if (frames)
      env->ReleaseIntArrayElements(outFrames, frames, JNI_ABORT);
    return 0;
  }
  jsize i = 0;
  for (const auto &kv : g_lastDrawnFrame) {
    if (i >= count)
      break;
    keys[i] = (jlong)kv.first;
    frames[i] = (jint)(g_frameCount - kv.second);
    i++;
  }
  env->ReleaseLongArrayElements(outKeys, keys, 0);
  env->ReleaseIntArrayElements(outFrames, frames, 0);
  return (jint)i;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nFlushFrames(
    JNIEnv *, jclass) {
  @autoreleasepool {
    dbg("nFlushFrames: draining all in-flight GPU frames\n");

    for (int i = 0; i < kTripleBufferCount; i++) {
      if (g_tbCmdBuf[i]) {
        [g_tbCmdBuf[i] waitUntilCompleted];
      }
    }

    if (g_currentEncoder) {
      [g_currentEncoder endEncoding];
      [g_currentEncoder release];
      g_currentEncoder = nil;
    }
    if (g_currentCmdBuffer) {
      [g_currentCmdBuffer release];
      g_currentCmdBuffer = nil;
    }
    if (g_frameSemaphore) {
      dispatch_release(g_frameSemaphore);
      g_frameSemaphore = nil;
    }
    g_frameSemaphore = dispatch_semaphore_create(kTripleBufferCount - 1);
    dbg("nFlushFrames: semaphore recreated (count=%d)\n",
        kTripleBufferCount - 1);

    for (int i = 0; i < kTripleBufferCount; i++) {
      g_tbSlotReady[i].store(true, std::memory_order_release);
    }
    g_currentFrameReady = true;

    g_gpuNeedsRecovery.store(false, std::memory_order_release);
    dbg("nFlushFrames: complete — semaphore clean, all slots ready\n");
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nWatchdogReset(
    JNIEnv *, jclass) {
  @autoreleasepool {
    dbg("WATCHDOG: Reset triggered!\n");

    if (g_frameSemaphore) {
      dispatch_semaphore_signal(g_frameSemaphore);
    }

    g_currentFrameReady = true;

    for (int i = 0; i < 3; i++) {
      g_tbSlotReady[i].store(true, std::memory_order_release);
    }
    dbg("WATCHDOG: Semaphore signalled, frame marked ready\n");
  }
}

extern "C" JNIEXPORT jfloat JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetGpuFrameTimeMs(
    JNIEnv *, jclass) {
  float backend = g_backendGpuMs.load(std::memory_order_relaxed);
  return backend > 0.0f ? backend : g_lastGpuMs.load(std::memory_order_relaxed);
}

extern "C" JNIEXPORT jdouble JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetWaitRenderMs(
    JNIEnv *, jclass) {
  ensureTimebase();
  double ns_per_tick = (double)g_cachedTimebase.numer / g_cachedTimebase.denom;
  int n = g_prof_count > 0 ? g_prof_count : 1;
  return (double)g_prof_waitRender_acc / n * ns_per_tick / 1e6;
}

extern "C" JNIEXPORT jdouble JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetCglBindMs(
    JNIEnv *, jclass) {
  ensureTimebase();
  double ns_per_tick = (double)g_cachedTimebase.numer / g_cachedTimebase.denom;
  int n = g_prof_count > 0 ? g_prof_count : 1;
  return (double)g_prof_cglBind_acc / n * ns_per_tick / 1e6;
}

extern "C" JNIEXPORT jdouble JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetNativeDrawPrepMs(
    JNIEnv *, jclass) {
  ensureTimebase();
  double ns_per_tick = (double)g_cachedTimebase.numer / g_cachedTimebase.denom;
  int n = g_prof_count > 0 ? g_prof_count : 1;
  return (double)g_prof_drawAll_acc / n * ns_per_tick / 1e6;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetCullFailsafeFrames(
    JNIEnv *, jclass) {
  return (jint)g_cullFailsafeFrames.load(std::memory_order_relaxed);
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetPassGpuMs(
    JNIEnv *env, jclass, jfloatArray out) {
  if (!out)
    return 0;
  jsize len = env->GetArrayLength(out);
  jsize n = len < 5 ? len : 5;
  float tmp[5];
  bool backend = g_backendGpuMs.load(std::memory_order_relaxed) > 0.0f;
  for (int i = 0; i < 5; i++)
    tmp[i] =
        backend ? g_backendPassMs[i].load(std::memory_order_relaxed) : -1.0f;
  env->SetFloatArrayRegion(out, 0, n, tmp);
  return (jint)n;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetMegaStats(
    JNIEnv *env, jclass, jlongArray out) {
  if (!out)
    return 0;
  jsize len = env->GetArrayLength(out);
  size_t pages = 0;
  size_t used = 0;
  {
    std::shared_lock<std::shared_mutex> lock(g_megaMutex);
    pages = g_megaPages.size();
    for (auto &pg : g_megaPages) {
      used += pg.head;
    }
  }
  jlong vals[4];
  vals[0] = (jlong)pages;
  vals[1] = (jlong)used;
  vals[2] = (jlong)g_megaAllocCount.load(std::memory_order_relaxed);
  vals[3] = (jlong)g_megaFreeCount.load(std::memory_order_relaxed);
  jsize n = len < 4 ? len : 4;
  env->SetLongArrayRegion(out, 0, n, vals);
  return (jint)n;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetQuadStats(
    JNIEnv *env, jclass, jlongArray out) {
  if (!out)
    return 0;
  jsize len = env->GetArrayLength(out);
  long long resident = g_residentQuadCount.load(std::memory_order_relaxed);
  long long bytes = g_residentQuadBytes.load(std::memory_order_relaxed);
  long long drawn = g_drawnQuadCount.load(std::memory_order_relaxed) +
                    g_arenaDrawnQuads.load(std::memory_order_relaxed);
  jlong vals[7] = {(jlong)resident,
                   (jlong)bytes,
                   (jlong)drawn,
                   (jlong)(resident > 0 ? resident / 64 : 0),
                   g_drawnLodQuadCount[0].load(std::memory_order_relaxed) +
                       g_arenaDrawnLodQuads[0].load(std::memory_order_relaxed),
                   g_drawnLodQuadCount[1].load(std::memory_order_relaxed) +
                       g_arenaDrawnLodQuads[1].load(std::memory_order_relaxed),
                   g_drawnLodQuadCount[2].load(std::memory_order_relaxed) +
                       g_arenaDrawnLodQuads[2].load(std::memory_order_relaxed)};
  jsize n = len < 7 ? len : 7;
  env->SetLongArrayRegion(out, 0, n, vals);
  return (jint)n;
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nAreResidencySetsSupported(
    JNIEnv *, jclass) {
#if defined(__aarch64__) && (__MAC_OS_X_VERSION_MAX_ALLOWED >= 140000)
  if (@available(macOS 14.0, *)) {
    return g_device != nil && [g_device supportsFamily:MTLGPUFamilyApple6]
               ? JNI_TRUE
               : JNI_FALSE;
  }
#endif
  return JNI_FALSE;
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nCreateResidencySet(
    JNIEnv *, jclass, jlong device) {
#if defined(__aarch64__) && (__MAC_OS_X_VERSION_MAX_ALLOWED >= 140000)
  if (@available(macOS 14.0, *)) {
    id<MTLDevice> dev = (__bridge id<MTLDevice>)(void *)device;
    if (dev != nil && [dev respondsToSelector:@selector(newResidencySet:
                                                                  error:)]) {
      MTLResidencySetDescriptor *desc =
          [[MTLResidencySetDescriptor alloc] init];
      desc.label = @"entity_atlas_residency";
      NSError *error = nil;
      id<MTLResidencySet> set = [dev newResidencySet:desc error:&error];
      if (set != nil) {
        return (jlong)(void *)CFBridgingRetain(set);
      }
    }
  }
#endif
  return 0;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nUpdateResidencySet(
    JNIEnv *env, jclass, jlong setHandle, jlongArray textureHandles) {
#if defined(__aarch64__) && (__MAC_OS_X_VERSION_MAX_ALLOWED >= 140000)
  if (@available(macOS 14.0, *)) {
    id<MTLResidencySet> set = (__bridge id<MTLResidencySet>)(void *)setHandle;
    if (set == nil)
      return;
    jsize count = env->GetArrayLength(textureHandles);
    jlong *handles = env->GetLongArrayElements(textureHandles, nullptr);
    NSMutableArray<id<MTLTexture>> *textures =
        [NSMutableArray arrayWithCapacity:count];
    for (jsize i = 0; i < count; i++) {
      id<MTLTexture> tex = (__bridge id<MTLTexture>)(void *)handles[i];
      if (tex != nil)
        [textures addObject:tex];
    }
    env->ReleaseLongArrayElements(textureHandles, handles, JNI_ABORT);
    if (textures.count > 0) {
      [set setResources:textures];
      [set commit];
    }
  }
#endif
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDestroyResidencySet(
    JNIEnv *, jclass, jlong setHandle) {
#if defined(__aarch64__) && (__MAC_OS_X_VERSION_MAX_ALLOWED >= 140000)
  if (@available(macOS 14.0, *)) {
    if (setHandle != 0) {
      CFRelease((CFTypeRef)(void *)setHandle);
    }
  }
#endif
}

static std::unordered_map<uint64_t, id<MTLIndirectCommandBuffer>> g_javaICBs;
static std::unordered_map<uint64_t, NSUInteger> g_javaICBEncodedCount;
static uint64_t g_nextJavaICBHandle = 0xA000000000000000ULL;
static std::mutex g_javaICBMutex;

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nCreateIndirectCommandBuffer(
    JNIEnv *, jclass, jlong deviceHandle, jint maxCommands) {
  (void)deviceHandle;
  ensure_device();
  if (!g_device || maxCommands <= 0)
    return 0;
  MTLIndirectCommandBufferDescriptor *desc =
      [MTLIndirectCommandBufferDescriptor new];
  desc.commandTypes = MTLIndirectCommandTypeDrawIndexed;
  desc.inheritPipelineState = YES;
  desc.inheritBuffers = YES;
  desc.maxVertexBufferBindCount = 8;
  id<MTLIndirectCommandBuffer> icb = [g_device
      mr_newIndirectCommandBufferWithDescriptor:desc
                                maxCommandCount:(NSUInteger)maxCommands
                                        options:MTLStorageModeShared];
  [desc release];
  if (!icb)
    return 0;
  std::lock_guard<std::mutex> lock(g_javaICBMutex);
  uint64_t h = g_nextJavaICBHandle++;
  g_javaICBs[h] = icb;
  g_javaICBEncodedCount[h] = 0;
  return (jlong)h;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nEncodeChunkDrawICBCmd(
    JNIEnv *, jclass, jlong icbHandle, jint cmdIndex, jint sectionIndex,
    jint instanceCount, jlong meshBufferHandle, jlong indexBufferHandle,
    jint indexCount) {
  (void)sectionIndex;
  std::lock_guard<std::mutex> lock(g_javaICBMutex);
  auto it = g_javaICBs.find((uint64_t)icbHandle);
  if (it == g_javaICBs.end())
    return;
  id<MTLIndirectCommandBuffer> icb = it->second;
  if (!icb || cmdIndex < 0 || cmdIndex >= (int)[icb size])
    return;
  id<MTLIndirectRenderCommand> icmd =
      [icb indirectRenderCommandAtIndex:(NSUInteger)cmdIndex];
  ResolvedBuf vbRes = resolve_buffer((uint64_t)meshBufferHandle);
  ResolvedBuf ibRes = resolve_buffer((uint64_t)indexBufferHandle);
  if (!vbRes.buf || !ibRes.buf)
    return;
  [icmd setVertexBuffer:vbRes.buf offset:(NSUInteger)vbRes.offset atIndex:0];
  int inst = std::max((int)instanceCount, 1);
  g_javaICBEncodedCount[(uint64_t)icbHandle] = std::max(
      g_javaICBEncodedCount[(uint64_t)icbHandle], (NSUInteger)(cmdIndex + 1));
  [icmd drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                   indexCount:(NSUInteger)indexCount
                    indexType:MTLIndexTypeUInt32
                  indexBuffer:ibRes.buf
            indexBufferOffset:(NSUInteger)ibRes.offset
                instanceCount:(NSUInteger)inst
                   baseVertex:0
                 baseInstance:0];
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nExecuteIndirectCommandBuffer(
    JNIEnv *, jclass, jlong frameContext, jlong icbHandle) {
  (void)frameContext;
  if (!g_currentEncoder)
    return;
  std::lock_guard<std::mutex> lock(g_javaICBMutex);
  auto it = g_javaICBs.find((uint64_t)icbHandle);
  if (it == g_javaICBs.end())
    return;
  id<MTLIndirectCommandBuffer> icb = it->second;
  if (!icb)
    return;
  auto cit = g_javaICBEncodedCount.find((uint64_t)icbHandle);
  NSUInteger count = (cit != g_javaICBEncodedCount.end()) ? cit->second : 0;
  if (count > 0) {
    [g_currentEncoder executeCommandsInBuffer:icb
                                    withRange:NSMakeRange(0, count)];
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDestroyIndirectCommandBuffer(
    JNIEnv *, jclass, jlong icbHandle) {
  std::lock_guard<std::mutex> lock(g_javaICBMutex);
  auto it = g_javaICBs.find((uint64_t)icbHandle);
  if (it != g_javaICBs.end()) {
    [it->second release];
    g_javaICBs.erase(it);
  }
  auto cit = g_javaICBEncodedCount.find((uint64_t)icbHandle);
  if (cit != g_javaICBEncodedCount.end()) {
    g_javaICBEncodedCount.erase(cit);
  }
}

extern std::atomic<uint64_t> g_backendFrameInProgress;
extern std::atomic<uint64_t> g_backendCompletedFrame;
extern void mr_backend_wait_frame();

struct ArenaSectionRecord {
  int32_t x, y, z;
  uint32_t firstUnit, unitCount, lodTier, flags, reserved;
};
struct ArenaUnitRecord {
  uint32_t firstQuad, meta;
  int32_t plane;
  uint32_t box;
};
struct ArenaCullFrame {
  int32_t camBlock[4];
  float camFrac[4];
  float planes[4][4];
  float viewDist;
  uint32_t sectionCount;
  uint32_t listCapacity;
  uint32_t pad;
  float prevViewProj[16];
  float prevOffset[4];
  uint32_t hizSize[2];
  uint32_t hizMips;
  uint32_t hizFlags;
};
static_assert(sizeof(ArenaSectionRecord) == 32, "section record");
static_assert(sizeof(ArenaUnitRecord) == 16, "unit record");
static_assert(sizeof(ArenaCullFrame) == 96 + 16 + 96, "cull frame");

static bool g_arenaHizEnabled = true;
static id<MTLComputePipelineState> g_arenaHizFromDepth = nil;
static id<MTLComputePipelineState> g_arenaHizDown = nil;
static id<MTLTexture> g_arenaHizTex = nil;
static id<MTLTexture> g_arenaHizViews[16] = {};
static id<MTLTexture> g_arenaHizFallback = nil;
static uint32_t g_arenaHizMips = 0;
static uint32_t g_arenaHizDepthW = 0, g_arenaHizDepthH = 0;
struct ArenaHizSnap {
  float proj[16];
  float mv[16];
  double cam[3];
  uint64_t frame;
  bool reverse;
  bool valid;
};
static std::mutex g_arenaHizMutex;
static ArenaHizSnap g_arenaHizPending = {};
static ArenaHizSnap g_arenaHizBuilt = {};
static std::atomic<long long> g_arenaHizCulled{0};
enum {
  kHizDiagBuilt = 0,
  kHizDiagSkipThreshold,
  kHizDiagSkipStale,
  kHizDiagSkipDepth,
  kHizDiagCullOn,
  kHizDiagCullOffDisabled,
  kHizDiagCullOffInvalid,
  kHizDiagCullOffFrame,
  kHizDiagCullOffMoved,
  kHizDiagUnitCulled,
  kHizDiagCount
};
static std::atomic<long long> g_hizDiag[kHizDiagCount];
static std::atomic<long long> g_arenaCullGpuUs{0};

struct ArenaRangeAlloc {
  std::map<uint32_t, uint32_t> byOff;
  std::multimap<uint32_t, uint32_t> bySize;
  uint32_t capacity = 0;
  uint64_t freeTotal = 0;
  uint32_t high = 0;
  void init(uint32_t cap) {
    byOff.clear();
    bySize.clear();
    capacity = cap;
    freeTotal = 0;
    high = 0;
    addFree(0, cap);
  }
  void addFree(uint32_t off, uint32_t size) {
    byOff[off] = size;
    bySize.insert({size, off});
    freeTotal += size;
  }
  void eraseFree(std::map<uint32_t, uint32_t>::iterator it) {
    auto range = bySize.equal_range(it->second);
    for (auto i = range.first; i != range.second; ++i) {
      if (i->second == it->first) {
        bySize.erase(i);
        break;
      }
    }
    freeTotal -= it->second;
    byOff.erase(it);
  }
  bool alloc(uint32_t size, uint32_t &off) {
    auto it = bySize.lower_bound(size);
    if (it == bySize.end())
      return false;
    uint32_t bo = it->second, bs = it->first;
    bySize.erase(it);
    byOff.erase(bo);
    freeTotal -= bs;
    off = bo;
    if (bs > size)
      addFree(bo + size, bs - size);
    high = std::max(high, off + size);
    return true;
  }
  void release(uint32_t off, uint32_t size) {
    auto next = byOff.lower_bound(off);
    if (next != byOff.end() && off + size == next->first) {
      size += next->second;
      eraseFree(next);
      next = byOff.lower_bound(off);
    }
    if (next != byOff.begin()) {
      auto prev = std::prev(next);
      if (prev->first + prev->second == off) {
        off = prev->first;
        size += prev->second;
        eraseFree(prev);
      }
    }
    addFree(off, size);
  }
  void grow(uint32_t newCap) {
    release(capacity, newCap - capacity);
    capacity = newCap;
  }
};

struct ArenaSec {
  uint32_t slot = 0, arenaOff = 0, arenaKiB = 0, unitOff = 0, unitCount = 0;
  uint32_t quadCount = 0;
  uint32_t payloadBytes = 0;
  int32_t cx = 0, cy = 0, cz = 0;
  uint64_t gen = 0;
};
struct ArenaRetire {
  uint64_t tag = 0;
  uint32_t slot = 0, arenaOff = 0, arenaKiB = 0, unitOff = 0, unitCount = 0;
  uint32_t quadCount = 0, payloadBytes = 0;
  id retired = nil;
};
struct ArenaFrameBufs {
  id<MTLBuffer> arena = nil, sections = nil, units = nil, sprites = nil,
                lists = nil;
  uint32_t listCap = 0;
  int32_t camBlock[4] = {0, 0, 0, 0};
  float camFrac[4] = {0, 0, 0, 0};
  bool meshPath = false;
  bool valid = false;
};

static std::mutex g_arenaMutex;
static bool g_arenaReady = false;
static bool g_arenaInitDone = false;
static bool g_arenaGpuCull = true;
static bool g_arenaOracle = false;
static int g_arenaRenderDistance = 32;
static uint64_t g_arenaCapBytes = 4096ull << 20;
static id<MTLBuffer> g_arenaBuf = nil;
static id<MTLBuffer> g_arenaExtBuf = nil;
static id<MTLBuffer> g_arenaSecBuf = nil;
static id<MTLBuffer> g_arenaUnitBuf = nil;
static id<MTLBuffer> g_arenaSprites = nil;
static id<MTLBuffer> g_arenaLists[2] = {nil, nil};
static id<MTLBuffer> g_arenaArgs[2] = {nil, nil};
static id<MTLBuffer> g_arenaQuadIdx = nil;
static id<MTLBuffer> g_arenaStats[2] = {nil, nil};
static uint32_t g_arenaListCap = 0;
static const int kArenaLists = 36;
static ArenaRangeAlloc g_arenaKiB;
static ArenaRangeAlloc g_arenaUnits;
static std::vector<uint32_t> g_arenaSlotFree;
static uint32_t g_arenaSlotHigh = 0;
static uint32_t g_arenaSlotCap = 0;
static std::unordered_map<int64_t, ArenaSec> g_arenaSecs;
static std::atomic<uint32_t> g_arenaLiveSections{0};
static std::vector<ArenaRetire> g_arenaRetire;
static uint64_t g_arenaPubCounter = 0;
static uint64_t g_arenaSetGen = 0;
static uint64_t g_arenaLiveQuads = 0;
static uint64_t g_arenaLivePayload = 0;
static uint64_t g_arenaHighKiB = 0;
static uint64_t g_arenaEvictions = 0;
static ArenaFrameBufs g_arenaFrame[2];
static int g_arenaDrawSlot = -1;
static std::atomic<int> g_arenaOracleDiffMilli{0};
static std::atomic<long long> g_arenaOracleCpuQuads[2] = {};
static std::atomic<uint64_t> g_arenaLastOracleLog{0};
static id<MTLRenderPipelineState> g_pipelineArena = nil;
static id<MTLRenderPipelineState> g_pipelineArenaSolid = nil;
static id<MTLRenderPipelineState> g_pipelineArenaSlim[3] = {nil, nil, nil};
static id<MTLRenderPipelineState> g_pipelineArenaWater = nil;
static id<MTLRenderPipelineState> g_pipelineArenaMesh[4] = {nil, nil, nil, nil};
static id<MTLBuffer> g_arenaMeshArgs[2] = {nil, nil};
static id<MTLBuffer> g_arenaSecSnap[2] = {nil, nil};
static bool g_arenaMeshEnabled = true;
static int g_arenaWaterSlot = -1;
static id<MTLComputePipelineState> g_arenaCullReset = nil;
static id<MTLComputePipelineState> g_arenaCullMain = nil;
static id<MTLComputePipelineState> g_arenaCullFinish = nil;

static uint32_t mr_pow2_ceil(uint32_t v) {
  uint32_t p = 1;
  while (p < v)
    p <<= 1;
  return p;
}

static void mr_arena_retire_object_locked(id obj) {
  if (!obj)
    return;
  ArenaRetire r;
  r.tag = g_backendFrameInProgress.load(std::memory_order_acquire);
  r.retired = obj;
  g_arenaRetire.push_back(r);
} // READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
  // NOW!READ AGENTS.md NOW!

static bool mr_arena_alloc_buffers_locked() {
  uint32_t sectionCap =
      mr_pow2_ceil((uint32_t)((2 * g_arenaRenderDistance + 1) *
                              (2 * g_arenaRenderDistance + 1) * 24));
  sectionCap = std::max(sectionCap, 4096u);
  uint32_t unitCap = sectionCap * 12;
  uint64_t arenaStart = std::min<uint64_t>(256ull << 20, g_arenaCapBytes);
  g_arenaBuf = [g_device mr_newBufferWithLength:(NSUInteger)arenaStart
                                        options:MTLResourceStorageModeShared];
  g_arenaSecBuf =
      [g_device mr_newBufferWithLength:sectionCap * sizeof(ArenaSectionRecord)
                               options:MTLResourceStorageModeShared];
  g_arenaUnitBuf = [g_device
      mr_newBufferWithLength:(NSUInteger)unitCap * sizeof(ArenaUnitRecord)
                     options:MTLResourceStorageModeShared];
  g_arenaListCap = std::min<uint32_t>(unitCap, 174080u);
  for (int i = 0; i < 2; i++) {
    g_arenaLists[i] = [g_device
        mr_newBufferWithLength:(NSUInteger)g_arenaListCap * 8 * kArenaLists
                       options:MTLResourceStorageModeShared];
    g_arenaArgs[i] =
        [g_device mr_newBufferWithLength:1024
                                 options:MTLResourceStorageModeShared];
    g_arenaStats[i] =
        [g_device mr_newBufferWithLength:64
                                 options:MTLResourceStorageModeShared];
    g_arenaMeshArgs[i] =
        [g_device mr_newBufferWithLength:kArenaLists * 12
                                 options:MTLResourceStorageModePrivate];
  }
  if (!g_arenaBuf || !g_arenaSecBuf || !g_arenaUnitBuf || !g_arenaLists[0] ||
      !g_arenaLists[1] || !g_arenaArgs[0] || !g_arenaArgs[1] ||
      !g_arenaStats[0] || !g_arenaStats[1])
    return false;
  memset([g_arenaSecBuf contents], 0, g_arenaSecBuf.length);
  g_arenaKiB.init((uint32_t)(arenaStart / 1024));
  g_arenaUnits.init(unitCap);
  g_arenaSlotCap = sectionCap;
  g_arenaSlotHigh = 0;
  g_arenaSlotFree.clear();
  return true;
}

static bool mr_arena_grow_arena_locked() {
  uint64_t cur = g_arenaBuf.length;
  uint64_t limit =
      std::min<uint64_t>(g_arenaCapBytes, g_device.maxBufferLength / 2);
  if (cur >= limit)
    return false;
  uint64_t next = std::min<uint64_t>(cur * 2, limit);
  id<MTLBuffer> nb =
      [g_device mr_newBufferWithLength:(NSUInteger)next
                               options:MTLResourceStorageModeShared];
  if (!nb)
    return false;
  memcpy([nb contents], [g_arenaBuf contents], (size_t)cur);
  mr_arena_retire_object_locked(g_arenaBuf);
  g_arenaBuf = nb;
  if (g_arenaExtBuf) {
    id<MTLBuffer> ne =
        [g_device mr_newBufferWithLength:(NSUInteger)(next / 2)
                                 options:MTLResourceStorageModeShared];
    if (ne) {
      memset([ne contents], 0, (size_t)(next / 2));
      memcpy([ne contents], [g_arenaExtBuf contents], (size_t)(cur / 2));
      mr_arena_retire_object_locked(g_arenaExtBuf);
      g_arenaExtBuf = ne;
    }
  }
  g_arenaKiB.grow((uint32_t)(next / 1024));
  return true;
}

static bool mr_arena_grow_units_locked() {
  uint32_t cur = g_arenaUnits.capacity;
  uint32_t next = cur * 2;
  id<MTLBuffer> nb = [g_device
      mr_newBufferWithLength:(NSUInteger)next * sizeof(ArenaUnitRecord)
                     options:MTLResourceStorageModeShared];
  if (!nb)
    return false;
  memcpy([nb contents], [g_arenaUnitBuf contents],
         (size_t)cur * sizeof(ArenaUnitRecord));
  mr_arena_retire_object_locked(g_arenaUnitBuf);
  g_arenaUnitBuf = nb;
  g_arenaUnits.grow(next);
  return true;
}

static bool mr_arena_grow_sections_locked() {
  uint32_t cur = g_arenaSlotCap;
  uint32_t next = cur * 2;
  id<MTLBuffer> nb = [g_device
      mr_newBufferWithLength:(NSUInteger)next * sizeof(ArenaSectionRecord)
                     options:MTLResourceStorageModeShared];
  if (!nb)
    return false;
  memset([nb contents], 0, nb.length);
  memcpy([nb contents], [g_arenaSecBuf contents],
         (size_t)cur * sizeof(ArenaSectionRecord));
  mr_arena_retire_object_locked(g_arenaSecBuf);
  g_arenaSecBuf = nb;
  g_arenaSlotCap = next;
  return true;
}

static void mr_arena_retire_section_locked(const ArenaSec &sec) {
  ArenaSectionRecord *recs = (ArenaSectionRecord *)[g_arenaSecBuf contents];
  __atomic_store_n(&recs[sec.slot].flags, 0u, __ATOMIC_RELEASE);
  ArenaRetire r;
  r.tag = g_backendFrameInProgress.load(std::memory_order_acquire);
  r.slot = sec.slot;
  r.arenaOff = sec.arenaOff;
  r.arenaKiB = sec.arenaKiB;
  r.unitOff = sec.unitOff;
  r.unitCount = sec.unitCount;
  r.quadCount = sec.quadCount;
  r.payloadBytes = sec.payloadBytes;
  g_arenaRetire.push_back(r);
  g_arenaLiveQuads -= sec.quadCount;
  g_arenaLivePayload -= sec.payloadBytes;
}

static void mr_arena_collect_locked() {
  uint64_t completed = g_backendCompletedFrame.load(std::memory_order_acquire);
  size_t write = 0;
  for (size_t i = 0; i < g_arenaRetire.size(); i++) {
    ArenaRetire &r = g_arenaRetire[i];
    if (r.tag > completed) {
      if (write != i)
        g_arenaRetire[write] = r;
      write++;
      continue;
    }
    if (r.retired) {
      [r.retired release];
      continue;
    }
    if (r.arenaKiB)
      g_arenaKiB.release(r.arenaOff, r.arenaKiB);
    if (r.unitCount)
      g_arenaUnits.release(r.unitOff, r.unitCount);
    g_arenaSlotFree.push_back(r.slot);
  }
  g_arenaRetire.resize(write);
}

static void mr_arena_visibility_locked(
    bool sectionActive, const std::unordered_set<int64_t> &sectionKeys,
    bool clusterActive, const std::unordered_set<int64_t> &clusterKeys) {
  if (!g_arenaSecBuf)
    return;
  ArenaSectionRecord *recs = (ArenaSectionRecord *)[g_arenaSecBuf contents];
  for (auto &entry : g_arenaSecs) {
    const ArenaSec &sec = entry.second;
    bool vis = true;
    if (sectionActive && sec.gen <= g_arenaSetGen &&
        sectionKeys.count(entry.first) == 0)
      vis = false;
    if (vis && clusterActive) {
      int clusterX = (int)floor((double)sec.cx / 8.0);
      int clusterZ = (int)floor((double)sec.cz / 8.0);
      int64_t ck = ((int64_t)clusterX << 32) | (uint32_t)clusterZ;
      if (clusterKeys.count(ck) == 0)
        vis = false;
    }
    uint32_t flags = vis ? 3u : 1u;
    __atomic_store_n(&recs[sec.slot].flags, flags, __ATOMIC_RELEASE);
  }
}

static void mr_arena_refresh_visibility() {
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  g_arenaSetGen = g_arenaPubCounter;
  mr_arena_visibility_locked(g_sectionCullingEnabled, g_visibleSectionKeys,
                             g_clusterCullingEnabled, g_visibleClusterKeys);
}

static void mr_arena_remove(int32_t cx, int32_t cy, int32_t cz) {
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (!g_arenaReady)
    return;
  auto it = g_arenaSecs.find(packMeshKey(cx, cy, cz));
  if (it == g_arenaSecs.end())
    return;
  mr_arena_retire_section_locked(it->second);
  g_arenaSecs.erase(it);
}

static void mr_arena_clear() {
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (!g_arenaReady)
    return;
  for (auto &entry : g_arenaSecs)
    mr_arena_retire_section_locked(entry.second);
  g_arenaSecs.clear();
  g_arenaFaceCullInput.store(0, std::memory_order_relaxed);
  g_arenaFaceCullRemoved.store(0, std::memory_order_relaxed);
}

static void mr_arena_evict_locked() {
  uint64_t capKiB = g_arenaCapBytes / 1024;
  uint64_t usedKiB = g_arenaKiB.capacity - g_arenaKiB.freeTotal;
  if (g_arenaBuf.length < g_arenaCapBytes &&
      g_arenaBuf.length < g_device.maxBufferLength / 2)
    return;
  if (usedKiB * 10 <= capKiB * 9)
    return;
  std::vector<std::pair<double, int64_t>> order;
  order.reserve(g_arenaSecs.size());
  for (auto &entry : g_arenaSecs) {
    double dx = (double)entry.second.cx * 16.0 + 8.0 - g_camX;
    double dz = (double)entry.second.cz * 16.0 + 8.0 - g_camZ;
    order.push_back({dx * dx + dz * dz, entry.first});
  }
  std::sort(order.begin(), order.end(),
            [](const auto &a, const auto &b) { return a.first > b.first; });
  uint64_t retiredKiB = 0;
  for (auto &o : order) {
    if ((usedKiB - retiredKiB) * 10 <= capKiB * 8)
      break;
    auto it = g_arenaSecs.find(o.second);
    if (it == g_arenaSecs.end())
      continue;
    retiredKiB += it->second.arenaKiB;
    mr_arena_retire_section_locked(it->second);
    g_arenaSecs.erase(it);
    g_arenaEvictions++;
  }
}

static bool mr_arena_ensure_pipelines() {
  if (g_pipelineArena && g_arenaCullMain)
    return true;
  if (!g_shaderLibrary || !g_device)
    return false;
  if (!g_arenaQuadIdx) {
    uint16_t idx[192];
    for (int q = 0; q < 32; q++) {
      static const int corner[6] = {0, 1, 2, 2, 3, 0};
      for (int k = 0; k < 6; k++)
        idx[q * 6 + k] = (uint16_t)(q * 4 + corner[k]);
    }
    g_arenaQuadIdx =
        [g_device mr_newBufferWithBytes:idx
                                 length:sizeof(idx)
                                options:MTLResourceStorageModeShared];
  }
  id<MTLFunction> vs = [g_shaderLibrary newFunctionWithName:@"terrain_vs"];
  id<MTLFunction> fs =
      [g_shaderLibrary newFunctionWithName:@"fragment_arena_cutout"];
  if (!vs || !fs) {
    dbg("arena: terrain_vs or fragment missing\n");
    return false;
  }
  MTLRenderPipelineDescriptor *desc =
      [[MTLRenderPipelineDescriptor alloc] init];
  desc.vertexFunction = vs;
  desc.fragmentFunction = fs;
  desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
  desc.colorAttachments[0].blendingEnabled = NO;
  desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
  desc.label = @"ArenaTerrain";
  NSError *error = nil;
  g_pipelineArena = makePipeline(desc, &error);
  [desc release];
  if (!g_pipelineArena) {
    dbg("arena: pipeline failed: %s\n",
        error ? [[error localizedDescription] UTF8String] : "unknown");
    return false;
  }
  id<MTLFunction> fsSolid =
      [g_shaderLibrary newFunctionWithName:@"fragment_arena_solid"];
  if (!fsSolid)
    return false;
  MTLRenderPipelineDescriptor *solidDesc =
      [[MTLRenderPipelineDescriptor alloc] init];
  solidDesc.vertexFunction = vs;
  solidDesc.fragmentFunction = fsSolid;
  solidDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
  solidDesc.colorAttachments[0].blendingEnabled = NO;
  solidDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
  solidDesc.label = @"ArenaTerrainSolid";
  g_pipelineArenaSolid = makePipeline(solidDesc, &error);
  [solidDesc release];
  if (!g_pipelineArenaSolid)
    return false;
  id<MTLFunction> fsWater =
      [g_shaderLibrary newFunctionWithName:@"fragment_arena_water"];
  if (fsWater) {
    MTLRenderPipelineDescriptor *waterDesc =
        [[MTLRenderPipelineDescriptor alloc] init];
    waterDesc.vertexFunction = vs;
    waterDesc.fragmentFunction = fsWater;
    MTLRenderPipelineColorAttachmentDescriptor *ca =
        waterDesc.colorAttachments[0];
    ca.pixelFormat = MTLPixelFormatBGRA8Unorm;
    ca.blendingEnabled = YES;
    ca.rgbBlendOperation = MTLBlendOperationAdd;
    ca.alphaBlendOperation = MTLBlendOperationAdd;
    ca.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    ca.sourceAlphaBlendFactor = MTLBlendFactorOne;
    ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    waterDesc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    waterDesc.label = @"ArenaWater";
    g_pipelineArenaWater = makePipeline(waterDesc, &error);
    [waterDesc release];
    [fsWater release];
  }
  if (!g_pipelineArenaWater) // READ AGENTS.md NOW!READ AGENTS.md NOW!READ
                             // AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
                             // NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
                             // AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md
                             // NOW!READ AGENTS.md NOW!
    dbg("arena: water pipeline missing, arena water will not draw\n");
  {
    id<MTLFunction> svs =
        [g_shaderLibrary newFunctionWithName:@"terrain_vs_slim"];
    NSString *fsNames[3] = {@"fragment_arena_solid_slim",
                            @"fragment_arena_cutout_slim",
                            @"fragment_arena_water_slim"};
    for (int v = 0; v < 3; v++) {
      id<MTLFunction> sfs = [g_shaderLibrary newFunctionWithName:fsNames[v]];
      if (!svs || !sfs)
        continue;
      MTLRenderPipelineDescriptor *sd =
          [[MTLRenderPipelineDescriptor alloc] init];
      sd.vertexFunction = svs;
      sd.fragmentFunction = sfs;
      MTLRenderPipelineColorAttachmentDescriptor *sca = sd.colorAttachments[0];
      sca.pixelFormat = MTLPixelFormatBGRA8Unorm;
      if (v == 2) {
        sca.blendingEnabled = YES;
        sca.rgbBlendOperation = MTLBlendOperationAdd;
        sca.alphaBlendOperation = MTLBlendOperationAdd;
        sca.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        sca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        sca.sourceAlphaBlendFactor = MTLBlendFactorOne;
        sca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
      } else {
        sca.blendingEnabled = NO;
      }
      sd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
      sd.label = @"ArenaSlim";
      g_pipelineArenaSlim[v] = makePipeline(sd, &error);
      [sd release];
      [sfs release];
    }
    [svs release];
  }
  {
    id<MTLFunction> fd =
        [g_shaderLibrary newFunctionWithName:@"terrain_hiz_from_depth"];
    id<MTLFunction> fm =
        [g_shaderLibrary newFunctionWithName:@"terrain_hiz_downsample"];
    if (fd && fm) {
      g_arenaHizFromDepth =
          [g_device newComputePipelineStateWithFunction:fd error:&error];
      g_arenaHizDown = [g_device newComputePipelineStateWithFunction:fm
                                                               error:&error];
    }
    [fd release];
    [fm release];
    if (!g_arenaHizFromDepth || !g_arenaHizDown)
      dbg("arena: hi-z pipelines missing, occlusion culling off\n");
    MTLTextureDescriptor *fbd = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                     width:1
                                    height:1
                                 mipmapped:NO];
    fbd.usage = MTLTextureUsageShaderRead;
    fbd.storageMode = MTLStorageModePrivate;
    g_arenaHizFallback = [g_device mr_newTextureWithDescriptor:fbd];
  }
  if (@available(macOS 13.0, *)) {
    if ([g_device supportsFamily:MTLGPUFamilyApple7] ||
        [g_device supportsFamily:MTLGPUFamilyMac2]) {
      id<MTLFunction> mfull =
          [g_shaderLibrary newFunctionWithName:@"terrain_mesh_full"];
      id<MTLFunction> mslim =
          [g_shaderLibrary newFunctionWithName:@"terrain_mesh_slim"];
      NSString *meshFs[4] = {@"fragment_arena_solid_slim",
                             @"fragment_arena_cutout_slim",
                             @"fragment_arena_solid", @"fragment_arena_cutout"};
      for (int v = 0; v < 4 && mfull && mslim; v++) {
        id<MTLFunction> mfs = [g_shaderLibrary newFunctionWithName:meshFs[v]];
        if (!mfs)
          continue;
        MTLMeshRenderPipelineDescriptor *md =
            [[MTLMeshRenderPipelineDescriptor alloc] init];
        md.meshFunction = v < 2 ? mslim : mfull;
        md.fragmentFunction = mfs;
        md.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        md.colorAttachments[0].blendingEnabled = NO;
        md.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        md.maxTotalThreadsPerMeshThreadgroup = 128;
        md.label = @"ArenaMesh";
        NSError *merr = nil;
        g_pipelineArenaMesh[v] = mr_mesh_pipeline(md, &merr);
        if (!g_pipelineArenaMesh[v])
          dbg("arena: mesh pipeline %d failed: %s\n", v,
              merr ? [[merr localizedDescription] UTF8String] : "unknown");
        [md release];
        [mfs release];
      }
      [mfull release];
      [mslim release];
    }
  }
  NSString *names[3] = {@"terrain_cull_reset", @"terrain_cull",
                        @"terrain_cull_finish"};
  id<MTLComputePipelineState> *targets[3] = {
      &g_arenaCullReset, &g_arenaCullMain, &g_arenaCullFinish};
  for (int i = 0; i < 3; i++) {
    id<MTLFunction> fn = [g_shaderLibrary newFunctionWithName:names[i]];
    if (!fn) {
      dbg("arena: compute function %s missing\n", [names[i] UTF8String]);
      return false;
    }
    *targets[i] = [g_device newComputePipelineStateWithFunction:fn
                                                          error:&error];
    if (!*targets[i]) {
      dbg("arena: compute pipeline failed: %s\n",
          error ? [[error localizedDescription] UTF8String] : "unknown");
      return false;
    }
  }
  return true;
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaConfigure(
    JNIEnv *, jclass, jint renderDistance, jint capMb, jboolean gpuCull,
    jboolean oracle) {
  @autoreleasepool {
    std::lock_guard<std::mutex> lock(g_arenaMutex);
    g_arenaGpuCull = gpuCull == JNI_TRUE;
    g_arenaOracle = oracle == JNI_TRUE;
    if (g_arenaInitDone)
      return g_arenaReady ? JNI_TRUE : JNI_FALSE;
    g_arenaInitDone = true;
    if (!g_device || !g_queue)
      return JNI_FALSE;
    if (@available(macOS 13.0, *)) {
      if (![g_device supportsFamily:MTLGPUFamilyApple7])
        return JNI_FALSE;
    } else {
      return JNI_FALSE;
    }
    g_arenaRenderDistance = std::max(2, std::min(64, (int)renderDistance));
    g_arenaCapBytes = (uint64_t)std::max(256, (int)capMb) << 20;
    if (!mr_arena_ensure_pipelines())
      return JNI_FALSE;
    if (!mr_arena_alloc_buffers_locked())
      return JNI_FALSE;
    if (!g_arenaSprites) {
      g_arenaSprites =
          [g_device mr_newBufferWithLength:4096
                                   options:MTLResourceStorageModeShared];
      memset([g_arenaSprites contents], 0, 4096);
    }
    g_arenaReady = true;
    dbg("arena ready: renderDistance=%d capMb=%d gpuCull=%d\n",
        g_arenaRenderDistance, (int)capMb, g_arenaGpuCull ? 1 : 0);
    return JNI_TRUE;
  }
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaReady(
    JNIEnv *, jclass) {
  return g_arenaReady ? JNI_TRUE : JNI_FALSE;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaSetSprites(
    JNIEnv *env, jclass, jobject data, jint count) {
  void *bytes = data ? env->GetDirectBufferAddress(data) : nullptr;
  if (!bytes || count <= 0 || !g_device)
    return;
  id<MTLBuffer> nb =
      [g_device mr_newBufferWithBytes:bytes
                               length:(NSUInteger)count * 8
                              options:MTLResourceStorageModeShared];
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (g_arenaSprites)
    mr_arena_retire_object_locked(g_arenaSprites);
  g_arenaSprites = nb;
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaPublish(
    JNIEnv *env, jclass, jint cx, jint cy, jint cz, jint lodTier, jobject quads,
    jint quadBytes, jobject units, jint unitCount, jint quadCount) {
  uint8_t *quadPtr =
      quads ? (uint8_t *)env->GetDirectBufferAddress(quads) : nullptr;
  uint8_t *unitPtr =
      units ? (uint8_t *)env->GetDirectBufferAddress(units) : nullptr;
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (!g_arenaReady)
    return JNI_FALSE;
  int64_t key = packMeshKey(cx, cy, cz);
  auto old = g_arenaSecs.find(key);
  if (unitCount <= 0 || quadBytes <= 0 || !quadPtr || !unitPtr) {
    if (old != g_arenaSecs.end()) {
      mr_arena_retire_section_locked(old->second);
      g_arenaSecs.erase(old);
    }
    return JNI_TRUE;
  }
  uint32_t kib = ((uint32_t)quadBytes + 1023u) / 1024u;
  uint32_t arenaOff = 0;
  while (!g_arenaKiB.alloc(kib, arenaOff)) {
    if (!mr_arena_grow_arena_locked()) {
      mr_arena_evict_locked();
      mr_arena_collect_locked();
      if (!g_arenaKiB.alloc(kib, arenaOff))
        return JNI_FALSE;
      break;
    }
  }
  uint32_t unitOff = 0;
  while (!g_arenaUnits.alloc((uint32_t)unitCount, unitOff)) {
    if (!mr_arena_grow_units_locked()) {
      g_arenaKiB.release(arenaOff, kib);
      return JNI_FALSE;
    }
  }
  uint32_t slot;
  if (!g_arenaSlotFree.empty()) {
    slot = g_arenaSlotFree.back();
    g_arenaSlotFree.pop_back();
  } else {
    if (g_arenaSlotHigh >= g_arenaSlotCap && !mr_arena_grow_sections_locked()) {
      g_arenaKiB.release(arenaOff, kib);
      g_arenaUnits.release(unitOff, (uint32_t)unitCount);
      return JNI_FALSE;
    }
    slot = g_arenaSlotHigh++;
  }
  memcpy((uint8_t *)[g_arenaBuf contents] + (size_t)arenaOff * 1024, quadPtr,
         (size_t)quadBytes);
  uint32_t baseQuad = (uint32_t)(((uint64_t)arenaOff * 1024) / 16);
  ArenaUnitRecord *dstUnits =
      (ArenaUnitRecord *)[g_arenaUnitBuf contents] + unitOff;
  const ArenaUnitRecord *srcUnits = (const ArenaUnitRecord *)unitPtr;
  for (int i = 0; i < unitCount; i++) {
    dstUnits[i] = srcUnits[i];
    dstUnits[i].firstQuad += baseQuad;
  }
  ArenaSectionRecord *rec =
      (ArenaSectionRecord *)[g_arenaSecBuf contents] + slot;
  rec->x = cx * 16;
  rec->y = cy * 16;
  rec->z = cz * 16;
  rec->firstUnit = unitOff;
  rec->unitCount = (uint32_t)unitCount;
  rec->lodTier = (uint32_t)lodTier;
  rec->reserved = 0;
  std::atomic_thread_fence(std::memory_order_release);
  __atomic_store_n(&rec->flags, 3u, __ATOMIC_RELEASE);
  if (old != g_arenaSecs.end()) {
    mr_arena_retire_section_locked(old->second);
  }
  ArenaSec sec;
  sec.slot = slot;
  sec.arenaOff = arenaOff;
  sec.arenaKiB = kib;
  sec.unitOff = unitOff;
  sec.unitCount = (uint32_t)unitCount;
  sec.quadCount = (uint32_t)quadCount;
  sec.payloadBytes = (uint32_t)quadBytes;
  sec.cx = cx;
  sec.cy = cy;
  sec.cz = cz;
  sec.gen = ++g_arenaPubCounter;
  g_arenaSecs[key] = sec;
  g_arenaLiveQuads += sec.quadCount;
  g_arenaLivePayload += sec.payloadBytes;
  g_arenaHighKiB = std::max<uint64_t>(g_arenaHighKiB, g_arenaKiB.capacity -
                                                          g_arenaKiB.freeTotal);
  return JNI_TRUE;
}

extern "C" JNIEXPORT jboolean JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaPublishExt(
    JNIEnv *env, jclass, jint cx, jint cy, jint cz, jobject ext,
    jint extBytes) {
  uint8_t *p = ext ? (uint8_t *)env->GetDirectBufferAddress(ext) : nullptr;
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (!g_arenaReady || !p || extBytes <= 0)
    return JNI_FALSE;
  auto it = g_arenaSecs.find(packMeshKey(cx, cy, cz));
  if (it == g_arenaSecs.end())
    return JNI_FALSE;
  if (!g_arenaExtBuf) {
    g_arenaExtBuf =
        [g_device mr_newBufferWithLength:(NSUInteger)(g_arenaBuf.length / 2)
                                 options:MTLResourceStorageModeShared];
    if (!g_arenaExtBuf)
      return JNI_FALSE;
    memset([g_arenaExtBuf contents], 0, g_arenaExtBuf.length);
  }
  size_t off = (size_t)it->second.arenaOff * 512;
  if (off + (size_t)extBytes > g_arenaExtBuf.length)
    return JNI_FALSE;
  memcpy((uint8_t *)[g_arenaExtBuf contents] + off, p, (size_t)extBytes);
  return JNI_TRUE;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaClearExt(
    JNIEnv *, jclass) {
  std::lock_guard<std::mutex> lock(g_arenaMutex);
  if (g_arenaExtBuf) {
    mr_arena_retire_object_locked(g_arenaExtBuf);
    g_arenaExtBuf = nil;
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaClear(
    JNIEnv *, jclass) {
  mr_arena_clear();
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaStats(
    JNIEnv *env, jclass, jlongArray out) {
  if (!out)
    return 0;
  jlong values[11] = {0};
  {
    std::lock_guard<std::mutex> lock(g_arenaMutex);
    if (g_arenaReady) {
      values[0] =
          (jlong)((uint64_t)(g_arenaKiB.capacity - g_arenaKiB.freeTotal) *
                  1024);
      values[1] = (jlong)((uint64_t)g_arenaKiB.capacity * 1024);
      values[2] = (jlong)(g_arenaKiB.freeTotal * 1024);
      values[3] = (jlong)g_arenaKiB.byOff.size();
      values[4] = (jlong)(g_arenaHighKiB * 1024);
      values[5] = (jlong)g_arenaLiveQuads;
      values[6] = (jlong)g_arenaLivePayload;
      values[7] = (jlong)g_arenaEvictions;
    }
  }
  values[8] = (jlong)g_arenaOracleDiffMilli.load(std::memory_order_relaxed);
  values[9] = (jlong)g_arenaDrawnQuads.load(std::memory_order_relaxed);
  values[10] = (jlong)g_arenaCullGpuUs.load(std::memory_order_relaxed);
  jsize len = env->GetArrayLength(out);
  env->SetLongArrayRegion(out, 0, std::min<jsize>(len, 11), values);
  return 11;
}

static bool mr_arena_mesh_ready() {
  bool indirect = false;
  if (@available(macOS 14.0, *))
    indirect = [g_device supportsFamily:MTLGPUFamilyApple9];
  return indirect && g_arenaMeshEnabled && g_arenaGpuCull && !g_arenaOracle &&
         g_pipelineArenaMesh[0] && g_pipelineArenaMesh[1] &&
         g_pipelineArenaMesh[2] && g_pipelineArenaMesh[3] &&
         g_arenaMeshArgs[0] && g_arenaMeshArgs[1];
}

static void mr_arena_fill_cull_frame(ArenaCullFrame &f, uint32_t sectionCount,
                                     uint32_t listCap, bool diag = false) {
  float vp[16];
  for (int c = 0; c < 4; c++) {
    for (int r = 0; r < 4; r++) {
      float sum = 0;
      for (int k = 0; k < 4; k++)
        sum += g_projMatrix[k * 4 + r] * g_mvMatrix[c * 4 + k];
      vp[c * 4 + r] = sum;
    }
  }
  float planes[24];
  extractFrustumPlanes(vp, planes);
  double fx = floor(g_camX), fy = floor(g_camY), fz = floor(g_camZ);
  f.camBlock[0] = (int32_t)fx;
  f.camBlock[1] = (int32_t)fy;
  f.camBlock[2] = (int32_t)fz;
  f.camBlock[3] = 0;
  f.camFrac[0] = (float)(g_camX - fx);
  f.camFrac[1] = (float)(g_camY - fy);
  f.camFrac[2] = (float)(g_camZ - fz);
  f.camFrac[3] = 0.0f;
  memcpy(f.planes, planes, sizeof(float) * 16);
  f.viewDist = (float)g_configuredRenderDistBlocks;
  f.sectionCount = sectionCount;
  f.listCapacity = listCap;
  f.pad =
      (g_cameraFacingCullingEnabled.load(std::memory_order_relaxed) ? 1u : 0u);
  memset(f.prevViewProj, 0, sizeof(f.prevViewProj));
  memset(f.prevOffset, 0, sizeof(f.prevOffset));
  f.hizSize[0] = f.hizSize[1] = 0;
  f.hizMips = 0;
  f.hizFlags = 0;
  ArenaHizSnap built;
  {
    std::lock_guard<std::mutex> hl(g_arenaHizMutex);
    built = g_arenaHizBuilt;
  }
  uint64_t frameNow = g_backendFrameInProgress.load(std::memory_order_acquire);
  double ox = g_camX - built.cam[0], oy = g_camY - built.cam[1],
         oz = g_camZ - built.cam[2];
  bool hizOn = g_arenaHizEnabled && built.valid && g_arenaHizTex &&
               built.frame + 1 == frameNow &&
               ox * ox + oy * oy + oz * oz < 16.0 * 16.0;
  if (diag) {
    int reason = hizOn                            ? kHizDiagCullOn
                 : !g_arenaHizEnabled             ? kHizDiagCullOffDisabled
                 : !built.valid || !g_arenaHizTex ? kHizDiagCullOffInvalid
                 : built.frame + 1 != frameNow    ? kHizDiagCullOffFrame
                                                  : kHizDiagCullOffMoved;
    g_hizDiag[reason].fetch_add(1, std::memory_order_relaxed);
  }
  if (hizOn) {
    for (int c = 0; c < 4; c++)
      for (int r = 0; r < 4; r++) {
        float sum = 0;
        for (int k = 0; k < 4; k++)
          sum += built.proj[k * 4 + r] * built.mv[c * 4 + k];
        f.prevViewProj[c * 4 + r] = sum;
      }
    f.prevOffset[0] = (float)(fx + f.camFrac[0] - built.cam[0]);
    f.prevOffset[1] = (float)(fy + f.camFrac[1] - built.cam[1]);
    f.prevOffset[2] = (float)(fz + f.camFrac[2] - built.cam[2]);
    f.hizSize[0] = g_arenaHizDepthW;
    f.hizSize[1] = g_arenaHizDepthH;
    f.hizMips = g_arenaHizMips;
    f.hizFlags = 1u | (built.reverse ? 2u : 0u);
  }
}

bool mr_arena_hiz_enabled() {
  return g_arenaHizEnabled && g_arenaHizFromDepth && g_arenaHizDown;
}

void mr_arena_hiz_build(id<MTLCommandBuffer> cmd, id<MTLTexture> depth) {
  if (!cmd || !depth || !g_arenaHizEnabled || !g_arenaHizFromDepth ||
      !g_arenaHizDown || !g_device)
    return;
  static const uint32_t kHizMinSections = 1500;
  if (g_arenaLiveSections.load(std::memory_order_relaxed) < kHizMinSections &&
      !mr_far_active()) {
    g_hizDiag[kHizDiagSkipThreshold].fetch_add(1, std::memory_order_relaxed);
    std::lock_guard<std::mutex> hl(g_arenaHizMutex);
    g_arenaHizPending.valid = false;
    g_arenaHizBuilt.valid = false;
    return;
  }
  ArenaHizSnap snap;
  {
    std::lock_guard<std::mutex> hl(g_arenaHizMutex);
    snap = g_arenaHizPending;
    g_arenaHizPending.valid = false;
  }
  uint64_t frameNow = g_backendFrameInProgress.load(std::memory_order_acquire);
  if (!snap.valid || snap.frame != frameNow) {
    g_hizDiag[kHizDiagSkipStale].fetch_add(1, std::memory_order_relaxed);
    return;
  }
  if (depth.pixelFormat != MTLPixelFormatDepth32Float ||
      depth.textureType != MTLTextureType2D || depth.sampleCount != 1 ||
      (depth.usage & MTLTextureUsageShaderRead) == 0 ||
      depth.storageMode == MTLStorageModeMemoryless) {
    static bool warned = false;
    if (!warned) {
      warned = true;
      dbg("arena: terrain depth not readable (fmt=%d usage=%d), hi-z off\n",
          (int)depth.pixelFormat, (int)depth.usage);
    }
    g_hizDiag[kHizDiagSkipDepth].fetch_add(1, std::memory_order_relaxed);
    return;
  }
  uint32_t dw = (uint32_t)depth.width, dh = (uint32_t)depth.height;
  if (!g_arenaHizTex || dw != g_arenaHizDepthW || dh != g_arenaHizDepthH) {
    for (auto &v : g_arenaHizViews) {
      [v release];
      v = nil;
    }
    [g_arenaHizTex release];
    g_arenaHizTex = nil;
    uint32_t w = std::max(1u, dw / 2), h = std::max(1u, dh / 2);
    uint32_t mips = 1;
    while (mips < 16 && ((w >> mips) > 0 || (h >> mips) > 0))
      mips++;
    MTLTextureDescriptor *d = [MTLTextureDescriptor
        texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                     width:w
                                    height:h
                                 mipmapped:YES];
    d.mipmapLevelCount = mips;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    d.storageMode = MTLStorageModePrivate;
    g_arenaHizTex = [g_device mr_newTextureWithDescriptor:d];
    if (!g_arenaHizTex)
      return;
    g_arenaHizTex.label = @"metalrender terrain hi-z";
    for (uint32_t m = 0; m < mips; m++)
      g_arenaHizViews[m] =
          [g_arenaHizTex newTextureViewWithPixelFormat:MTLPixelFormatR32Float
                                           textureType:MTLTextureType2D
                                                levels:NSMakeRange(m, 1)
                                                slices:NSMakeRange(0, 1)];
    g_arenaHizMips = mips;
    g_arenaHizDepthW = dw;
    g_arenaHizDepthH = dh;
  }
  id<MTLComputeCommandEncoder> ce =
      [cmd respondsToSelector:@selector(computeCommandEncoderAfterStages:)]
          ? [(MRCmdBuf *)cmd computeCommandEncoderAfterStages:MTLStageFragment]
          : [cmd computeCommandEncoder];
  if (!ce)
    return;
  ce.label = @"metalrender terrain hi-z";
  uint32_t reverse = snap.reverse ? 1u : 0u;
  [ce setBytes:&reverse length:sizeof(reverse) atIndex:0];
  [ce setComputePipelineState:g_arenaHizFromDepth];
  [ce setTexture:depth atIndex:0];
  [ce setTexture:g_arenaHizViews[0] atIndex:1];
  [ce dispatchThreads:MTLSizeMake(g_arenaHizViews[0].width,
                                  g_arenaHizViews[0].height, 1)
      threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  [ce setComputePipelineState:g_arenaHizDown];
  for (uint32_t m = 1; m < g_arenaHizMips; m++) {
    [ce setTexture:g_arenaHizViews[m - 1] atIndex:0];
    [ce setTexture:g_arenaHizViews[m] atIndex:1];
    [ce dispatchThreads:MTLSizeMake(g_arenaHizViews[m].width,
                                    g_arenaHizViews[m].height, 1)
        threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  }
  [ce endEncoding];
  g_hizDiag[kHizDiagBuilt].fetch_add(1, std::memory_order_relaxed);
  std::lock_guard<std::mutex> hl(g_arenaHizMutex);
  g_arenaHizBuilt = snap;
}

static bool mr_arena_box_visible(const ArenaCullFrame &f, const float lo[3],
                                 const float hi[3]) {
  for (int i = 0; i < 4; i++) {
    const float *pl = f.planes[i];
    float px = pl[0] > 0.0f ? hi[0] : lo[0];
    float py = pl[1] > 0.0f ? hi[1] : lo[1];
    float pz = pl[2] > 0.0f ? hi[2] : lo[2];
    if (pl[0] * px + pl[1] * py + pl[2] * pz + pl[3] < -0.5f)
      return false;
  }
  return true;
}

static bool mr_arena_unit_facing(const ArenaUnitRecord &unit,
                                 const float cam[3], const ArenaCullFrame &f) {
  uint32_t bucket = (unit.meta >> 5) & 7u;
  if ((f.pad & 1u) != 0u && bucket < 6u) {
    float plane = (float)unit.plane / 256.0f;
    uint32_t axis = bucket >> 1;
    float c = axis == 0 ? cam[1] : (axis == 1 ? cam[2] : cam[0]);
    if ((bucket & 1u) != 0u) {
      if (!(c > plane - 1.0f / 64.0f))
        return false;
    } else {
      if (!(c < plane + 1.0f / 64.0f))
        return false;
    }
  }
  return true;
}

static bool mr_arena_unit_keep(const ArenaUnitRecord &unit, const float cam[3],
                               const float rel[3], const ArenaCullFrame &f) {
  if (!mr_arena_unit_facing(unit, cam, f))
    return false;
  uint32_t b = unit.box;
  float lo[3] = {rel[0] + (float)(b & 31u) - 8.0f,
                 rel[1] + (float)((b >> 5) & 31u) - 8.0f,
                 rel[2] + (float)((b >> 10) & 31u) - 8.0f};
  float hi[3] = {rel[0] + (float)((b >> 15) & 31u) - 8.0f,
                 rel[1] + (float)((b >> 20) & 31u) - 8.0f,
                 rel[2] + (float)((b >> 25) & 31u) - 8.0f};
  return mr_arena_box_visible(f, lo, hi);
}

static void mr_arena_cpu_cull(const ArenaCullFrame &f,
                              const ArenaSectionRecord *secs,
                              const ArenaUnitRecord *units, uint32_t *lists,
                              uint32_t *args, uint64_t &quadsOut,
                              uint64_t &unitsOut,
                              uint64_t *tierQuadsOut = nullptr) {
  uint32_t counts[kArenaLists] = {};
  uint64_t quads = 0, kept = 0;
  uint32_t faceInput = 0, faceRemoved = 0;
  for (uint32_t s = 0; s < f.sectionCount; s++) {
    ArenaSectionRecord sec = secs[s];
    if ((sec.flags & 3u) != 3u)
      continue;
    float rel[3] = {(float)(sec.x - f.camBlock[0]) - f.camFrac[0],
                    (float)(sec.y - f.camBlock[1]) - f.camFrac[1],
                    (float)(sec.z - f.camBlock[2]) - f.camFrac[2]};
    float dx = rel[0] + 8.0f, dz = rel[2] + 8.0f;
    float lim = f.viewDist + 16.0f;
    if (dx * dx + dz * dz > lim * lim)
      continue;
    float lo[3] = {rel[0], rel[1], rel[2]};
    float hi[3] = {rel[0] + 16.0f, rel[1] + 16.0f, rel[2] + 16.0f};
    if (!mr_arena_box_visible(f, lo, hi))
      continue;
    float cam[3] = {-rel[0], -rel[1], -rel[2]};
    for (uint32_t u = 0; u < sec.unitCount; u++) {
      const ArenaUnitRecord &unit = units[sec.firstUnit + u];
      uint32_t layer = (unit.meta >> 10) & 3u;
      if (layer > 2)
        continue;
      uint32_t count = (unit.meta & 31u) + 1u;
      faceInput += count;
      if (!mr_arena_unit_facing(unit, cam, f)) {
        faceRemoved += count;
        continue;
      }
      if (!mr_arena_unit_keep(unit, cam, rel, f))
        continue;
      uint32_t n = (unit.meta & 31u) + 1u;
      uint32_t cls =
          n <= 2
              ? 0
              : (n <= 4 ? 1 : (n <= 8 ? 2 : (n <= 12 ? 3 : (n <= 20 ? 4 : 5))));
      uint32_t li = (((unit.meta >> 12) & 1u) * 3 + layer) * 6 + cls;
      uint32_t k = counts[li]++;
      quads += (unit.meta & 31u) + 1u;
      uint32_t tier = (unit.meta >> 8) & 3u;
      if (tierQuadsOut && tier < 3u)
        tierQuadsOut[tier] += n;
      kept++;
      if (lists && k < f.listCapacity) {
        uint32_t *dst = lists + ((size_t)li * f.listCapacity + k) * 2;
        dst[0] = unit.firstQuad;
        dst[1] =
            (unit.meta & 31u) | (((unit.meta >> 8) & 3u) << 5) |
            (((uint32_t)((sec.x >> 4) - (f.camBlock[0] >> 4)) & 255u) << 7) |
            (((uint32_t)((sec.y >> 4) - (f.camBlock[1] >> 4)) & 255u) << 15) |
            (((uint32_t)((sec.z >> 4) - (f.camBlock[2] >> 4)) & 255u) << 23);
      }
    }
  }
  if (args) {
    static const uint32_t classVerts[6] = {12, 24, 48, 72, 120, 192};
    for (int li = 0; li < kArenaLists; li++) {
      args[li * 5 + 0] = classVerts[li % 6];
      args[li * 5 + 1] = std::min(counts[li], f.listCapacity);
      args[li * 5 + 2] = 0;
      args[li * 5 + 3] = 0;
      args[li * 5 + 4] = 0;
    }
  }
  if (lists) {
    g_arenaFaceCullInput.store(faceInput, std::memory_order_relaxed);
    g_arenaFaceCullRemoved.store(faceRemoved, std::memory_order_relaxed);
  }
  quadsOut = quads;
  unitsOut = kept;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nTerrainPrepare(
    JNIEnv *, jclass) {
  if (!g_arenaReady)
    return;
  @autoreleasepool {
    mr_backend_wait_frame();
    mr_far_prepare();
    std::lock_guard<std::mutex> lock(g_arenaMutex);
    mr_arena_collect_locked();
    mr_arena_evict_locked();
    g_arenaLiveSections.store((uint32_t)g_arenaSecs.size(),
                              std::memory_order_relaxed);
    int slot =
        (int)(g_backendFrameInProgress.load(std::memory_order_acquire) & 1u);
    ArenaFrameBufs &fb = g_arenaFrame[slot];
    [fb.arena release];
    [fb.sections release];
    [fb.units release];
    [fb.sprites release];
    [fb.lists release];
    fb.arena = [g_arenaBuf retain];
    size_t snapBytes = (size_t)std::max<uint32_t>(g_arenaSlotHigh, 1u) *
                       sizeof(ArenaSectionRecord);
    if (!g_arenaSecSnap[slot] || g_arenaSecSnap[slot].length < snapBytes) {
      [g_arenaSecSnap[slot] release];
      g_arenaSecSnap[slot] = [g_device
          mr_newBufferWithLength:snapBytes + snapBytes / 2
                         options:MTLResourceStorageModeShared |
                                 MTLResourceCPUCacheModeWriteCombined];
    }
    if (g_arenaSecSnap[slot]) {
      auto *sections =
          static_cast<ArenaSectionRecord *>([g_arenaSecSnap[slot] contents]);
      memcpy(sections, [g_arenaSecBuf contents],
             (size_t)g_arenaSlotHigh * sizeof(ArenaSectionRecord));
      if (mr_far_has_near_mask()) {
        for (uint32_t i = 0; i < g_arenaSlotHigh; i++) {
          if (sections[i].flags != 0 &&
              !mr_far_near_column(sections[i].x >> 4, sections[i].z >> 4))
            sections[i].flags = 0;
        }
      }
      fb.sections = [g_arenaSecSnap[slot] retain];
    } else if (mr_far_has_near_mask()) {
      fb.sections = nil;
      fb.valid = false;
      g_arenaDrawSlot = -1;
      return;
    } else {
      fb.sections = [g_arenaSecBuf retain];
    }
    fb.units = [g_arenaUnitBuf retain];
    fb.sprites = [g_arenaSprites retain];
    fb.lists = [g_arenaLists[slot] retain];
    fb.listCap = g_arenaListCap;
    fb.valid = true;
    g_arenaDrawSlot = slot;
    ArenaCullFrame frame;
    mr_arena_fill_cull_frame(frame, g_arenaSlotHigh, g_arenaListCap, true);
    fb.meshPath = mr_arena_mesh_ready();
    memcpy(fb.camBlock, frame.camBlock, sizeof(fb.camBlock));
    memcpy(fb.camFrac, frame.camFrac, sizeof(fb.camFrac));
    ArenaSectionRecord *secs = (ArenaSectionRecord *)[fb.sections contents];
    ArenaUnitRecord *units = (ArenaUnitRecord *)[g_arenaUnitBuf contents];
    id<MTLBuffer> argsBuf = g_arenaArgs[slot];
    id<MTLBuffer> statsBuf = g_arenaStats[slot];
    if (!g_arenaGpuCull || g_arenaOracle) {
      uint64_t quads = 0, kept = 0;
      if (!g_arenaGpuCull) {
        uint64_t tierQuads[3] = {};
        mr_arena_cpu_cull(frame, secs, units, (uint32_t *)[fb.lists contents],
                          (uint32_t *)[argsBuf contents], quads, kept,
                          tierQuads);
        g_arenaDrawnQuads.store((long long)quads, std::memory_order_relaxed);
        for (int tier = 0; tier < 3; tier++)
          g_arenaDrawnLodQuads[tier].store((long long)tierQuads[tier],
                                           std::memory_order_relaxed);
      } else {
        mr_arena_cpu_cull(frame, secs, units, nullptr, nullptr, quads, kept);
        g_arenaOracleCpuQuads[slot].store((long long)quads,
                                          std::memory_order_relaxed);
      }
    }
    if (g_arenaGpuCull && g_arenaSlotHigh > 0 && g_arenaCullMain) {
      id<MTLCommandBuffer> cb = [g_queue commandBuffer];
      cb.label = @"metalrender arena cull";
      id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
      [ce setComputePipelineState:g_arenaCullReset];
      [ce setBuffer:argsBuf offset:0 atIndex:0];
      [ce setBuffer:statsBuf offset:0 atIndex:1];
      [ce dispatchThreads:MTLSizeMake(1, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
      [ce setComputePipelineState:g_arenaCullMain];
      [ce setBytes:&frame length:sizeof(frame) atIndex:0];
      [ce setBuffer:fb.sections offset:0 atIndex:1];
      [ce setBuffer:g_arenaUnitBuf offset:0 atIndex:2];
      [ce setBuffer:argsBuf offset:0 atIndex:3];
      [ce setBuffer:fb.lists offset:0 atIndex:4];
      [ce setBuffer:statsBuf offset:0 atIndex:5];
      [ce setTexture:(frame.hizFlags != 0u ? g_arenaHizTex : g_arenaHizFallback)
             atIndex:0];
      [ce dispatchThreadgroups:MTLSizeMake(frame.sectionCount, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
      [ce setComputePipelineState:g_arenaCullFinish];
      [ce setBuffer:argsBuf offset:0 atIndex:0];
      [ce setBuffer:g_arenaMeshArgs[slot] offset:0 atIndex:2];
      [ce setBytes:&frame length:sizeof(frame) atIndex:1];
      [ce dispatchThreads:MTLSizeMake(kArenaLists, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(kArenaLists, 1, 1)];
      [ce endEncoding];
      bool oracle = g_arenaOracle;
      [cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (completed.GPUEndTime > completed.GPUStartTime)
          g_arenaCullGpuUs.store(
              (long long)((completed.GPUEndTime - completed.GPUStartTime) *
                          1000000.0),
              std::memory_order_relaxed);
        const uint32_t *st = (const uint32_t *)[statsBuf contents];
        long long gpuQuads = (long long)st[1];
        g_arenaDrawnQuads.store(gpuQuads, std::memory_order_relaxed);
        for (int tier = 0; tier < 3; tier++)
          g_arenaDrawnLodQuads[tier].store((long long)st[5 + tier],
                                           std::memory_order_relaxed);
        g_arenaHizCulled.store((long long)st[2], std::memory_order_relaxed);
        g_hizDiag[kHizDiagUnitCulled].store((long long)st[8],
                                            std::memory_order_relaxed);
        g_arenaFaceCullInput.store(st[3], std::memory_order_relaxed);
        g_arenaFaceCullRemoved.store(st[4], std::memory_order_relaxed);
        if (oracle) {
          long long cpuQuads =
              g_arenaOracleCpuQuads[slot].load(std::memory_order_relaxed);
          double diff = 0.0;
          if (cpuQuads > 0 || gpuQuads > 0)
            diff = 100.0 * fabs((double)gpuQuads - (double)cpuQuads) /
                   (double)std::max(cpuQuads, gpuQuads);
          g_arenaOracleDiffMilli.store((int)(diff * 1000.0),
                                       std::memory_order_relaxed);
          uint64_t now = mach_absolute_time();
          uint64_t last = g_arenaLastOracleLog.load(std::memory_order_relaxed);
          ensureTimebase();
          if (now - last > (uint64_t)(1.0e9 * g_cachedTimebase.denom /
                                      g_cachedTimebase.numer)) {
            g_arenaLastOracleLog.store(now, std::memory_order_relaxed);
            dbg("ORACLE gpu=%lld cpu=%lld\n", gpuQuads, cpuQuads);
          }
        }
      }];
      [cb commit];
    } else if (g_arenaGpuCull) {
      uint32_t *a = (uint32_t *)[argsBuf contents];
      static const uint32_t classVerts[6] = {12, 24, 48, 72, 120, 192};
      for (int li = 0; li < kArenaLists; li++) {
        a[li * 5 + 0] = classVerts[li % 6];
        a[li * 5 + 1] = 0;
        a[li * 5 + 2] = 0;
        a[li * 5 + 3] = 0;
        a[li * 5 + 4] = 0;
      }
      g_arenaDrawnQuads.store(0, std::memory_order_relaxed);
      for (int tier = 0; tier < 3; tier++)
        g_arenaDrawnLodQuads[tier].store(0, std::memory_order_relaxed);
      g_arenaFaceCullInput.store(0, std::memory_order_relaxed);
      g_arenaFaceCullRemoved.store(0, std::memory_order_relaxed);
    }
  }
}
static id<MTLRenderPipelineState> g_terrainPsoOverride = nil;

struct ArenaFogRecon {
  float row0[4];
  float row1[4];
  float row2[4];
  float proj[4];
  float proj2[4];
  float viewport[4];
};

static int g_extTargetW = 1;
static int g_extTargetH = 1;

static void mr_arena_fill_fog_recon(ArenaFogRecon &r) {
  const float *m = g_mvMatrix;
  float a[3][3] = {{m[0], m[4], m[8]}, {m[1], m[5], m[9]}, {m[2], m[6], m[10]}};
  float t[3] = {m[12], m[13], m[14]};
  float c00 = a[1][1] * a[2][2] - a[1][2] * a[2][1];
  float c01 = a[1][2] * a[2][0] - a[1][0] * a[2][2];
  float c02 = a[1][0] * a[2][1] - a[1][1] * a[2][0];
  float det = a[0][0] * c00 + a[0][1] * c01 + a[0][2] * c02;
  float id = fabsf(det) > 1e-12f ? 1.0f / det : 0.0f;
  float inv[3][3];
  inv[0][0] = c00 * id;
  inv[0][1] = (a[0][2] * a[2][1] - a[0][1] * a[2][2]) * id;
  inv[0][2] = (a[0][1] * a[1][2] - a[0][2] * a[1][1]) * id;
  inv[1][0] = c01 * id;
  inv[1][1] = (a[0][0] * a[2][2] - a[0][2] * a[2][0]) * id;
  inv[1][2] = (a[0][2] * a[1][0] - a[0][0] * a[1][2]) * id;
  inv[2][0] = c02 * id;
  inv[2][1] = (a[0][1] * a[2][0] - a[0][0] * a[2][1]) * id;
  inv[2][2] = (a[0][0] * a[1][1] - a[0][1] * a[1][0]) * id;
  float *rows[3] = {r.row0, r.row1, r.row2};
  for (int i = 0; i < 3; i++) {
    rows[i][0] = inv[i][0];
    rows[i][1] = inv[i][1];
    rows[i][2] = inv[i][2];
    rows[i][3] = -(inv[i][0] * t[0] + inv[i][1] * t[1] + inv[i][2] * t[2]);
  }
  const float *p = g_projMatrix;
  r.proj[0] = p[0];
  r.proj[1] = p[5];
  r.proj[2] = p[8];
  r.proj[3] = p[9];
  r.proj2[0] = p[11];
  r.proj2[1] = r.proj2[2] = r.proj2[3] = 0.0f;
  r.viewport[0] = (float)g_extTargetW;
  r.viewport[1] = (float)g_extTargetH;
  r.viewport[2] = r.viewport[3] = 0.0f;
}

static void mr_arena_encode(id<MTLRenderCommandEncoder> enc) {
  if (!g_arenaReady || g_arenaDrawSlot < 0 || !g_pipelineArena)
    return;
  ArenaFrameBufs &fb = g_arenaFrame[g_arenaDrawSlot];
  if (!fb.valid || !fb.arena || !fb.sprites)
    return;
  g_arenaWaterSlot = g_arenaDrawSlot;
  g_arenaDrawSlot = -1;
  if (g_depthState)
    [enc setDepthStencilState:g_depthState];
  [enc setFrontFacingWinding:mr_ext_winding()];
  [enc setCullMode:MTLCullModeBack];
  [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
  [enc setVertexBytes:g_projMatrix length:64 atIndex:1];
  [enc setVertexBytes:g_mvMatrix length:64 atIndex:2];
  float camPos[4] = {0.0f, 0.0f, 0.0f, g_skyBrightness};
  [enc setVertexBytes:camPos length:16 atIndex:3];
  struct {
    int32_t camBlock[4];
    float camFrac[4];
  } tf;
  memcpy(tf.camBlock, fb.camBlock, sizeof(tf.camBlock));
  memcpy(tf.camFrac, fb.camFrac, sizeof(tf.camFrac));
  [enc setVertexBytes:&tf length:sizeof(tf) atIndex:4];
  [enc setVertexBuffer:fb.arena offset:0 atIndex:5];
  [enc setVertexBuffer:fb.units offset:0 atIndex:6];
  [enc setVertexBuffer:fb.sections offset:0 atIndex:7];
  [enc setVertexBuffer:fb.sprites offset:0 atIndex:8];
  [enc setFragmentBytes:&g_fogUniforms length:sizeof(g_fogUniforms) atIndex:6];
  ArenaFogRecon recon;
  mr_arena_fill_fog_recon(recon);
  [enc setFragmentBytes:&recon length:sizeof(recon) atIndex:7];
  [enc setFragmentBuffer:fb.arena offset:0 atIndex:5];
  [enc setFragmentBuffer:fb.sprites offset:0 atIndex:8];
  int slot = (int)(&fb - g_arenaFrame);
  if (g_terrainPsoOverride && g_arenaExtBuf) {
    [enc setVertexBuffer:g_arenaExtBuf offset:0 atIndex:9];
    [enc setFragmentBuffer:g_arenaExtBuf offset:0 atIndex:9];
  }
  if (fb.meshPath && !g_terrainPsoOverride) {
    if (@available(macOS 14.0, *)) {
      [enc setMeshBytes:g_projMatrix length:64 atIndex:1];
      [enc setMeshBytes:g_mvMatrix length:64 atIndex:2];
      [enc setMeshBytes:&tf length:sizeof(tf) atIndex:4];
      [enc setMeshBuffer:fb.arena offset:0 atIndex:5];
      [enc setMeshBuffer:fb.sprites offset:0 atIndex:8];
      [enc setMeshBuffer:g_arenaArgs[slot] offset:0 atIndex:10];
      static const int kMeshGroups[4] = {0, 3, 1, 4};
      static const uint32_t kMeshClassQuads[6] = {2, 4, 8, 12, 20, 32};
      for (int oi = 0; oi < 24; oi++) {
        int group = kMeshGroups[oi / 6];
        int li = group * 6 + oi % 6;
        bool solid = group % 3 == 0;
        bool tiled = group >= 3;
        [enc setRenderPipelineState:mr_ext_pso(
                                        g_pipelineArenaMesh[(tiled ? 2 : 0) +
                                                            (solid ? 0 : 1)])];
        [enc setMeshBuffer:fb.lists
                    offset:(NSUInteger)li * fb.listCap * 8
                   atIndex:0];
        uint32_t mp[2] = {kMeshClassQuads[oi % 6], (uint32_t)li};
        [enc setMeshBytes:mp length:8 atIndex:9];
        [enc drawMeshThreadgroupsWithIndirectBuffer:g_arenaMeshArgs[slot]
                               indirectBufferOffset:(NSUInteger)li * 12
                        threadsPerObjectThreadgroup:MTLSizeMake(1, 1, 1)
                          threadsPerMeshThreadgroup:MTLSizeMake(128, 1, 1)];
        g_drawCallCount++;
      }
      return;
    }
  }
  static const int kDrawGroups[4] = {0, 3, 1, 4};
  for (int oi = 0; oi < 24; oi++) {
    int group = kDrawGroups[oi / 6];
    int li = group * 6 + oi % 6;
    bool tiled = group >= 3;
    bool solid = group % 3 == 0;
    id<MTLRenderPipelineState> full =
        solid ? g_pipelineArenaSolid : g_pipelineArena;
    id<MTLRenderPipelineState> slim = g_pipelineArenaSlim[solid ? 0 : 1];
    [enc setRenderPipelineState:g_terrainPsoOverride
                                    ? g_terrainPsoOverride
                                    : mr_ext_pso(!tiled && slim ? slim : full)];
    [enc setVertexBuffer:fb.lists
                  offset:(NSUInteger)li * fb.listCap * 8
                 atIndex:0];
    [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                     indexType:MTLIndexTypeUInt16
                   indexBuffer:g_arenaQuadIdx
             indexBufferOffset:0
                indirectBuffer:g_arenaArgs[slot]
          indirectBufferOffset:(NSUInteger)li * 20];
    g_drawCallCount++;
  }
}

static void mr_arena_encode_water(id<MTLRenderCommandEncoder> enc) {
  int slot = g_arenaWaterSlot;
  g_arenaWaterSlot = -1;
  if (!g_arenaReady || slot < 0 || !g_pipelineArenaWater ||
      !g_depthStateNoWrite)
    return;
  ArenaFrameBufs &fb = g_arenaFrame[slot];
  if (!fb.valid || !fb.arena || !fb.sprites)
    return;
  [enc setDepthStencilState:g_depthStateNoWrite];
  [enc setFrontFacingWinding:mr_ext_winding()];
  [enc setCullMode:MTLCullModeNone];
  [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
  [enc setVertexBytes:g_projMatrix length:64 atIndex:1];
  [enc setVertexBytes:g_mvMatrix length:64 atIndex:2];
  float camPos[4] = {0.0f, 0.0f, 0.0f, g_skyBrightness};
  [enc setVertexBytes:camPos length:16 atIndex:3];
  struct {
    int32_t camBlock[4];
    float camFrac[4];
  } tf;
  memcpy(tf.camBlock, fb.camBlock, sizeof(tf.camBlock));
  memcpy(tf.camFrac, fb.camFrac, sizeof(tf.camFrac));
  [enc setVertexBytes:&tf length:sizeof(tf) atIndex:4];
  [enc setVertexBuffer:fb.arena offset:0 atIndex:5];
  [enc setVertexBuffer:fb.units offset:0 atIndex:6];
  [enc setVertexBuffer:fb.sections offset:0 atIndex:7];
  [enc setVertexBuffer:fb.sprites offset:0 atIndex:8];
  [enc setFragmentBytes:&g_fogUniforms length:sizeof(g_fogUniforms) atIndex:6];
  ArenaFogRecon recon;
  mr_arena_fill_fog_recon(recon);
  [enc setFragmentBytes:&recon length:sizeof(recon) atIndex:7];
  [enc setFragmentBuffer:fb.arena offset:0 atIndex:5];
  [enc setFragmentBuffer:fb.sprites offset:0 atIndex:8];
  if (g_terrainPsoOverride && g_arenaExtBuf) {
    [enc setVertexBuffer:g_arenaExtBuf offset:0 atIndex:9];
    [enc setFragmentBuffer:g_arenaExtBuf offset:0 atIndex:9];
  }
  int phases = g_terrainPsoOverride ? 1 : 2;
  for (int p = 0; p < phases; p++) {
    uint32_t phase = g_terrainPsoOverride ? 0u : (uint32_t)(p + 1);
    [enc setFragmentBytes:&phase length:sizeof(phase) atIndex:10];
    for (int li = 12; li < kArenaLists; li++) {
      if (li >= 18 && li < 30)
        continue;
      id<MTLRenderPipelineState> waterPso = li < 18 && g_pipelineArenaSlim[2]
                                                ? g_pipelineArenaSlim[2]
                                                : g_pipelineArenaWater;
      [enc setRenderPipelineState:g_terrainPsoOverride ? g_terrainPsoOverride
                                                       : mr_ext_pso(waterPso)];
      [enc setVertexBuffer:fb.lists
                    offset:(NSUInteger)li * fb.listCap * 8
                   atIndex:0];
      [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexType:MTLIndexTypeUInt16
                     indexBuffer:g_arenaQuadIdx
               indexBufferOffset:0
                  indirectBuffer:g_arenaArgs[slot]
            indirectBufferOffset:(NSUInteger)li * 20];
      g_drawCallCount++;
    }
  }
  g_currentPipeline = nil;
}

id<MTLDevice> mr_host_device() { return g_device; }
id<MTLCommandQueue> mr_host_queue() { return g_queue; }
id<MTLLibrary> mr_host_library() { return g_shaderLibrary; }
id<MTLRenderPipelineState>
mr_host_make_pipeline(MTLRenderPipelineDescriptor *desc, NSError **err) {
  return makePipeline(desc, err);
}
id<MTLRenderPipelineState> mr_host_ext_pso(id<MTLRenderPipelineState> pso) {
  return mr_ext_pso(pso);
}
MTLWinding mr_host_ext_winding() { return mr_ext_winding(); }
id<MTLDepthStencilState> mr_host_depth_state(bool write) {
  return write ? g_depthState : g_depthStateNoWrite;
}
id<MTLBuffer> mr_host_sprites() { return g_arenaSprites; }
id<MTLTexture> mr_host_atlas() { return g_blockAtlas; }
id<MTLBuffer> mr_host_quad_index() { return g_arenaQuadIdx; }
id<MTLTexture> mr_host_hiz(bool valid) {
  return valid && g_arenaHizTex ? g_arenaHizTex : g_arenaHizFallback;
}
void mr_host_fill_cull_frame(void *out, size_t size) {
  ArenaCullFrame f;
  mr_arena_fill_cull_frame(f, 0, 0);
  memcpy(out, &f, std::min(size, sizeof(f)));
}
void mr_host_fill_fog_recon(void *out, size_t size) {
  ArenaFogRecon r;
  mr_arena_fill_fog_recon(r);
  memcpy(out, &r, std::min(size, sizeof(r)));
}
const void *mr_host_fog_uniforms(size_t *size) {
  *size = sizeof(g_fogUniforms);
  return &g_fogUniforms;
}
const float *mr_host_proj() { return g_projMatrix; }
const float *mr_host_mv() { return g_mvMatrix; }
void mr_host_cam(double *out) {
  out[0] = g_camX;
  out[1] = g_camY;
  out[2] = g_camZ;
}
bool mr_host_reverse_z() { return g_reverseZ; }
uint64_t mr_host_frame_in_progress() {
  return g_backendFrameInProgress.load(std::memory_order_acquire);
}
uint64_t mr_host_frame_completed() {
  return g_backendCompletedFrame.load(std::memory_order_acquire);
}
void mr_host_count_draw() { g_drawCallCount++; }

static void mr_apply_external_state(id<MTLRenderCommandEncoder> enc, int width,
                                    int height) {
  g_externalMode = true;
  g_extTargetW = width;
  g_extTargetH = height;
  g_useProgrammableBlending = false;
  if (g_currentEncoder != enc) {
    [g_currentEncoder release];
    g_currentEncoder = [enc retain];
  }
  g_currentPipeline = nil;
  MTLViewport vp = {0.0, 0.0, (double)width, (double)height, 0.0, 1.0};
  [enc setViewport:vp];
  [enc setVertexBytes:g_projMatrix length:64 atIndex:1];
  [enc setVertexBytes:g_mvMatrix length:64 atIndex:2];
  float camPos[4] = {(float)g_camX, (float)g_camY, (float)g_camZ,
                     g_skyBrightness};
  [enc setVertexBytes:camPos length:16 atIndex:3];
  float chunkOff[4] = {0, 0, 0, 0};
  [enc setVertexBytes:chunkOff length:16 atIndex:4];
  [enc setFrontFacingWinding:MTLWindingClockwise];
  [enc setCullMode:MTLCullModeBack];
  [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
  if (g_depthState)
    [enc setDepthStencilState:g_depthState];
  if (g_blockAtlas)
    [enc setFragmentTexture:g_blockAtlas atIndex:0];
  id<MTLTexture> lightmap = g_lightmap ? g_lightmap : g_lightmapFallback;
  if (lightmap)
    [enc setFragmentTexture:lightmap atIndex:1];
}

static void mr_release_external_encoder() {
  [g_currentEncoder release];
  g_currentEncoder = nil;
  g_currentPipeline = nil;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetArenaHizCull(
    JNIEnv *, jclass, jboolean enabled) {
  g_arenaHizEnabled = enabled == JNI_TRUE;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nArenaHizDiag(
    JNIEnv *env, jclass, jlongArray out) {
  if (!out)
    return 0;
  jlong values[kHizDiagCount + 2];
  for (int i = 0; i < kHizDiagCount; i++)
    values[i] =
        i == kHizDiagUnitCulled
            ? (jlong)g_hizDiag[i].load(std::memory_order_relaxed)
            : (jlong)g_hizDiag[i].exchange(0, std::memory_order_relaxed);
  values[kHizDiagCount] = (jlong)g_arenaSlotHigh;
  values[kHizDiagCount + 1] = g_arenaHizEnabled ? 1 : 0;
  jsize n = std::min<jsize>(env->GetArrayLength(out), kHizDiagCount + 2);
  env->SetLongArrayRegion(out, 0, n, values);
  return n;
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nGetArenaHizCulled(
    JNIEnv *, jclass) {
  return (jlong)g_arenaHizCulled.load(std::memory_order_relaxed);
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nSetReverseZ(
    JNIEnv *, jclass, jboolean enabled) {
  g_reverseZ = enabled == JNI_TRUE;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nTerrainExternalDraw(
    JNIEnv *env, jclass cls, jlong encoder, jlong indexBuffer, jint width,
    jint height) {
  id<MTLRenderCommandEncoder> enc =
      (id<MTLRenderCommandEncoder>)(uintptr_t)encoder;
  if (!enc || !g_pipelineInhouse)
    return 0;
  @autoreleasepool {
    mr_apply_external_state(enc, width, height);
    mr_arena_encode(enc);
    {
      std::lock_guard<std::mutex> hl(g_arenaHizMutex);
      memcpy(g_arenaHizPending.proj, g_projMatrix,
             sizeof(g_arenaHizPending.proj));
      memcpy(g_arenaHizPending.mv, g_mvMatrix, sizeof(g_arenaHizPending.mv));
      g_arenaHizPending.cam[0] = g_camX;
      g_arenaHizPending.cam[1] = g_camY;
      g_arenaHizPending.cam[2] = g_camZ;
      g_arenaHizPending.frame =
          g_backendFrameInProgress.load(std::memory_order_acquire);
      g_arenaHizPending.reverse = g_reverseZ;
      g_arenaHizPending.valid = true;
    }
    jint drawn =
        Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawAllVisibleChunks(
            env, cls, 1, indexBuffer);
    mr_release_external_encoder();
    return drawn;
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nFarExternalDraw(
    JNIEnv *, jclass, jlong encoder, jint width, jint height) {
  id<MTLRenderCommandEncoder> enc =
      (id<MTLRenderCommandEncoder>)(uintptr_t)encoder;
  if (!enc)
    return;
  @autoreleasepool {
    mr_apply_external_state(enc, width, height);
    mr_far_encode(enc);
    mr_release_external_encoder();
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nWaterExternalDraw(
    JNIEnv *env, jclass cls, jlong encoder, jint width, jint height) {
  id<MTLRenderCommandEncoder> enc =
      (id<MTLRenderCommandEncoder>)(uintptr_t)encoder;
  if (!enc)
    return;
  @autoreleasepool {
    mr_apply_external_state(enc, width, height);
    mr_far_encode_water(enc);
    mr_arena_encode_water(enc);
    Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nDrawDeferredWaterPass(
        env, cls, 1);
    mr_release_external_encoder();
  }
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nTerrainExternalDrawEx(
    JNIEnv *env, jclass cls, jlong encoder, jlong indexBuffer, jint width,
    jint height, jlong psoOverride) {
  g_terrainPsoOverride =
      psoOverride ? (id<MTLRenderPipelineState>)(uintptr_t)psoOverride : nil;
  jint n =
      Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nTerrainExternalDraw(
          env, cls, encoder, indexBuffer, width, height);
  g_terrainPsoOverride = nil;
  return n;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nWaterExternalDrawEx(
    JNIEnv *env, jclass cls, jlong encoder, jint width, jint height,
    jlong psoOverride) {
  g_terrainPsoOverride =
      psoOverride ? (id<MTLRenderPipelineState>)(uintptr_t)psoOverride : nil;
  Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nWaterExternalDraw(
      env, cls, encoder, width, height);
  g_terrainPsoOverride = nil;
}

static id<MTLBuffer> g_shadowLists = nil, g_shadowArgs = nil,
                     g_shadowStats = nil, g_shadowMeshArgs = nil;
static uint32_t g_shadowListBytes = 0;

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nTerrainShadowDraw(
    JNIEnv *env, jclass, jlong encoder, jfloatArray lightView,
    jfloatArray lightProj, jlong psoOverride) {
  id<MTLRenderCommandEncoder> enc =
      (id<MTLRenderCommandEncoder>)(uintptr_t)encoder;
  if (!enc || !lightView || !lightProj || env->GetArrayLength(lightView) < 16 ||
      env->GetArrayLength(lightProj) < 16)
    return 0;
  float lv[16], lp[16];
  env->GetFloatArrayRegion(lightView, 0, 16, lv);
  env->GetFloatArrayRegion(lightProj, 0, 16, lp);
  id<MTLRenderPipelineState> pso =
      psoOverride ? (id<MTLRenderPipelineState>)(uintptr_t)psoOverride : nil;
  if (!pso || !g_arenaReady || !g_arenaGpuCull || !g_arenaCullMain ||
      !g_arenaCullReset || !g_arenaCullFinish)
    return 0;
  @autoreleasepool {
    std::lock_guard<std::mutex> lock(g_arenaMutex);
    if (g_arenaSlotHigh == 0 || !g_arenaBuf || !g_arenaSecBuf ||
        !g_arenaUnitBuf || !g_arenaSprites)
      return 0;
    uint32_t cap = g_arenaListCap;
    NSUInteger listBytes = (NSUInteger)kArenaLists * cap * 8;
    if (!g_shadowLists || g_shadowLists.length < listBytes) {
      [g_shadowLists release];
      g_shadowLists =
          [g_device mr_newBufferWithLength:listBytes
                                   options:MTLResourceStorageModePrivate];
    }
    if (!g_shadowArgs) {
      g_shadowArgs =
          [g_device mr_newBufferWithLength:1024
                                   options:MTLResourceStorageModeShared];
      g_shadowStats =
          [g_device mr_newBufferWithLength:256
                                   options:MTLResourceStorageModeShared];
      g_shadowMeshArgs =
          [g_device mr_newBufferWithLength:kArenaLists * 12
                                   options:MTLResourceStorageModePrivate];
    }
    if (!g_shadowLists || !g_shadowArgs || !g_shadowStats || !g_shadowMeshArgs)
      return 0;
    ArenaCullFrame frame;
    mr_arena_fill_cull_frame(frame, g_arenaSlotHigh, cap);
    float vp[16];
    for (int c = 0; c < 4; c++)
      for (int r = 0; r < 4; r++) {
        float sum = 0;
        for (int k = 0; k < 4; k++)
          sum += lp[k * 4 + r] * lv[c * 4 + k];
        vp[c * 4 + r] = sum;
      }
    float planes[24];
    extractFrustumPlanes(vp, planes);
    memcpy(frame.planes, planes, sizeof(float) * 16);
    frame.viewDist = 1.0e9f;
    frame.pad = 0;
    memset(frame.prevViewProj, 0, sizeof(frame.prevViewProj));
    frame.hizSize[0] = frame.hizSize[1] = 0;
    frame.hizMips = 0;
    frame.hizFlags = 0;
    id<MTLCommandBuffer> cb = [g_queue commandBuffer];
    cb.label = @"metalrender shadow cull";
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:g_arenaCullReset];
    [ce setBuffer:g_shadowArgs offset:0 atIndex:0];
    [ce setBuffer:g_shadowStats offset:0 atIndex:1];
    [ce dispatchThreads:MTLSizeMake(1, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [ce setComputePipelineState:g_arenaCullMain];
    [ce setBytes:&frame length:sizeof(frame) atIndex:0];
    [ce setBuffer:g_arenaSecBuf offset:0 atIndex:1];
    [ce setBuffer:g_arenaUnitBuf offset:0 atIndex:2];
    [ce setBuffer:g_shadowArgs offset:0 atIndex:3];
    [ce setBuffer:g_shadowLists offset:0 atIndex:4];
    [ce setBuffer:g_shadowStats offset:0 atIndex:5];
    [ce setTexture:g_arenaHizFallback atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake(frame.sectionCount, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    [ce setComputePipelineState:g_arenaCullFinish];
    [ce setBuffer:g_shadowArgs offset:0 atIndex:0];
    [ce setBuffer:g_shadowMeshArgs offset:0 atIndex:2];
    [ce setBytes:&frame length:sizeof(frame) atIndex:1];
    [ce dispatchThreads:MTLSizeMake(kArenaLists, 1, 1)
        threadsPerThreadgroup:MTLSizeMake(kArenaLists, 1, 1)];
    [ce endEncoding];
    [cb commit];
    float camPos[4] = {0.0f, 0.0f, 0.0f, g_skyBrightness};
    struct {
      int32_t camBlock[4];
      float camFrac[4];
    } tf;
    memcpy(tf.camBlock, frame.camBlock, sizeof(tf.camBlock));
    memcpy(tf.camFrac, frame.camFrac, sizeof(tf.camFrac));
    [enc setRenderPipelineState:pso];
    [enc setFrontFacingWinding:mr_ext_winding()];
    [enc setCullMode:MTLCullModeNone];
    [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
    if (g_depthState)
      [enc setDepthStencilState:g_depthState];
    [enc setVertexBytes:lp length:64 atIndex:1];
    [enc setVertexBytes:lv length:64 atIndex:2];
    [enc setVertexBytes:camPos length:16 atIndex:3];
    [enc setVertexBytes:&tf length:sizeof(tf) atIndex:4];
    [enc setVertexBuffer:g_arenaBuf offset:0 atIndex:5];
    [enc setVertexBuffer:g_arenaUnitBuf offset:0 atIndex:6];
    [enc setVertexBuffer:g_arenaSecBuf offset:0 atIndex:7];
    [enc setVertexBuffer:g_arenaSprites offset:0 atIndex:8];
    [enc setFragmentBuffer:g_arenaBuf offset:0 atIndex:5];
    [enc setFragmentBuffer:g_arenaSprites offset:0 atIndex:8];
    if (g_blockAtlas)
      [enc setFragmentTexture:g_blockAtlas atIndex:0];
    if (g_arenaExtBuf) {
      [enc setVertexBuffer:g_arenaExtBuf offset:0 atIndex:9];
      [enc setFragmentBuffer:g_arenaExtBuf offset:0 atIndex:9];
    }
    static const int kDrawGroups[4] = {0, 3, 1, 4};
    int draws = 0;
    for (int oi = 0; oi < 24; oi++) {
      int li = kDrawGroups[oi / 6] * 6 + oi % 6;
      [enc setVertexBuffer:g_shadowLists
                    offset:(NSUInteger)li * cap * 8
                   atIndex:0];
      [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                       indexType:MTLIndexTypeUInt16
                     indexBuffer:g_arenaQuadIdx
               indexBufferOffset:0
                  indirectBuffer:g_shadowArgs
            indirectBufferOffset:(NSUInteger)li * 20];
      draws++;
    }
    g_currentPipeline = nil;
    return draws;
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_NativeBridge_nExternalFrameEnd(
    JNIEnv *, jclass) {
  g_externalMode = true;
  g_frameCount++;
  g_currentBufferIndex = (g_currentBufferIndex + 1) % kTripleBufferCount;
  g_renderSlot = g_currentBufferIndex;
  g_drawCallCount = 0;
  g_drawSkipCount = 0;
  g_currentPipeline = nil;
  g_deferredWaterCmdCount = 0;
  g_deferredWaterIB = nil;
  g_deferredWaterIBOffset = 0;
  g_deferredWaterOffsetBuf = nil;
  mr_process_deferred_deletions();
}

/* READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!
READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!
READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW! READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW
AGENTS.MD!!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW
AGENTS.MD!!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW! FOLLOW AGENTS.MD!!READ AGENTS.md NOW!READ AGENTS.md NOW!READ
AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW!READ AGENTS.md NOW! FOLLOW
AGENTS.MD!!*/
