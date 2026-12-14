
extern "C" JNIEXPORT jlong JNICALL MR_JNI(nRenderPipelineCreateTranslated)(
    JNIEnv *env, jclass, jlong device, jlong vertexLibrary,
    jlong fragmentLibrary, jintArray vertexLayout, jint colorFormat,
    jint depthFormat, jintArray blend, jint writeMask, jint topologyClass) {
  @autoreleasepool {
    id<MTLDevice> d = (id<MTLDevice>)(uintptr_t)device;
    id<MTLLibrary> vl = (id<MTLLibrary>)(uintptr_t)vertexLibrary;
    id<MTLLibrary> fl = (id<MTLLibrary>)(uintptr_t)fragmentLibrary;
    id<MTLFunction> vf = [[vl newFunctionWithName:@MR_SPIRV_ENTRY] autorelease];
    id<MTLFunction> ff = [[fl newFunctionWithName:@MR_SPIRV_ENTRY] autorelease];
    if (!vf || !ff) {
      g_backendLastError = "translated library has no entry point";
      return 0;
    }
    return mr_build_pipeline(env, d, vf, ff, vertexLayout, colorFormat,
                             depthFormat, blend, writeMask, topologyClass,
                             "translated");
  }
}

static jlong mr_translated_mrt(JNIEnv *env, jlong device, jlong vertexLibrary,
                               jlong fragmentLibrary, jintArray vertexLayout,
                               jintArray colorFormats, jint depthFormat,
                               jintArray blend, jintArray writeMasks,
                               jint topologyClass, bool async) {
  @autoreleasepool {
    id<MTLDevice> d = (id<MTLDevice>)(uintptr_t)device;
    id<MTLLibrary> vl = (id<MTLLibrary>)(uintptr_t)vertexLibrary;
    id<MTLLibrary> fl = (id<MTLLibrary>)(uintptr_t)fragmentLibrary;
    id<MTLFunction> vf = [[vl newFunctionWithName:@MR_SPIRV_ENTRY] autorelease];
    id<MTLFunction> ff =
        fl ? [[fl newFunctionWithName:@MR_SPIRV_ENTRY] autorelease] : nil;
    if (!vf || (fl && !ff)) {
      g_backendLastError = "translated library has no entry point";
      return 0;
    }
    std::vector<jint> formats = mr_int_vec(env, colorFormats);
    if (formats.size() > 8)
      formats.resize(8);
    MRAsyncPipeline *a = async ? new MRAsyncPipeline() : nullptr;
    jlong r = mr_build_pipeline_mrt(env, d, vf, ff, vertexLayout, formats,
                                    depthFormat, mr_int_vec(env, blend),
                                    mr_int_vec(env, writeMasks), topologyClass,
                                    "translated", a);
    if (!r && a)
      delete a;
    return r;
  }
}

extern "C" JNIEXPORT jlong JNICALL MR_JNI(nRenderPipelineCreateTranslatedMrt)(
    JNIEnv *env, jclass, jlong device, jlong vertexLibrary,
    jlong fragmentLibrary, jintArray vertexLayout, jintArray colorFormats,
    jint depthFormat, jintArray blend, jintArray writeMasks,
    jint topologyClass) {
  return mr_translated_mrt(env, device, vertexLibrary, fragmentLibrary,
                           vertexLayout, colorFormats, depthFormat, blend,
                           writeMasks, topologyClass, false);
}

extern "C" JNIEXPORT jlong JNICALL MR_JNI(nRenderPipelineCreateTranslatedAsync)(
    JNIEnv *env, jclass, jlong device, jlong vertexLibrary,
    jlong fragmentLibrary, jintArray vertexLayout, jintArray colorFormats,
    jint depthFormat, jintArray blend, jintArray writeMasks,
    jint topologyClass) {
  return mr_translated_mrt(env, device, vertexLibrary, fragmentLibrary,
                           vertexLayout, colorFormats, depthFormat, blend,
                           writeMasks, topologyClass, true);
}

extern "C" JNIEXPORT jlong JNICALL MR_JNI(nRenderPipelineCreateMrt)(
    JNIEnv *env, jclass, jlong device, jlong library, jstring vertexName,
    jstring fragmentName, jintArray constants, jintArray vertexLayout,
    jintArray colorFormats, jint depthFormat, jintArray blend,
    jintArray writeMasks, jint topologyClass) {
  @autoreleasepool {
    id<MTLDevice> d = (id<MTLDevice>)(uintptr_t)device;
    id<MTLLibrary> lib = (id<MTLLibrary>)(uintptr_t)library;
    MTLFunctionConstantValues *values =
        [[[MTLFunctionConstantValues alloc] init] autorelease];
    std::vector<jint> c = mr_int_vec(env, constants);
    for (size_t i = 0; i + 2 < c.size(); i += 3) {
      NSUInteger index = (NSUInteger)c[i];
      int raw = c[i + 2];
      if (c[i + 1] == 0) {
        bool b = raw != 0;
        [values setConstantValue:&b type:MTLDataTypeBool atIndex:index];
      } else if (c[i + 1] == 1) {
        int v = raw;
        [values setConstantValue:&v type:MTLDataTypeInt atIndex:index];
      } else {
        float f;
        memcpy(&f, &raw, sizeof(float));
        [values setConstantValue:&f type:MTLDataTypeFloat atIndex:index];
      }
    }
    std::string vn = mr_jstring(env, vertexName);
    std::string fn = mr_jstring(env, fragmentName);
    id<MTLFunction> vf =
        mr_constant_function(env, lib, vn, values, "vertex function");
    if (!vf)
      return 0;
    id<MTLFunction> ff =
        mr_constant_function(env, lib, fn, values, "fragment function");
    if (!ff)
      return 0;
    std::vector<jint> formats = mr_int_vec(env, colorFormats);
    if (formats.size() > 8)
      formats.resize(8);
    return mr_build_pipeline_mrt(env, d, vf, ff, vertexLayout, formats,
                                 depthFormat, mr_int_vec(env, blend),
                                 mr_int_vec(env, writeMasks), topologyClass,
                                 vn + "/" + fn, nullptr);
  }
}

static jlong mr_compute_translated(jlong device, jlong library, bool async) {
  @autoreleasepool {
    id<MTLDevice> d = (id<MTLDevice>)(uintptr_t)device;
    id<MTLLibrary> lib = (id<MTLLibrary>)(uintptr_t)library;
    id<MTLFunction> f =
        lib ? [[lib newFunctionWithName:@MR_SPIRV_ENTRY] autorelease] : nil;
    if (!d || !f) {
      g_backendLastError = "translated compute library has no entry point";
      return 0;
    }
    MTLComputePipelineDescriptor *desc =
        [[[MTLComputePipelineDescriptor alloc] init] autorelease];
    desc.computeFunction = f;
    if (@available(macOS 11.0, *)) {
      id<MTLBinaryArchive> archive = mr_archive_get();
      if (archive)
        desc.binaryArchives = @[ archive ];
    }
    if (async) {
      MRAsyncPipeline *a = new MRAsyncPipeline();
      [d newComputePipelineStateWithDescriptor:desc
                                       options:MTLPipelineOptionNone
                             completionHandler:^(
                                 id<MTLComputePipelineState> state,
                                 MTLComputePipelineReflection *, NSError *err) {
                               if (state) {
                                 mr_archive_add_compute(desc);
                                 a->pso = [state retain];
                                 a->state.store(1);
                               } else {
                                 mr_set_error(err, "async compute pipeline");
                                 a->state.store(-1);
                               }
                             }];
      return (jlong)(uintptr_t)a;
    }
    NSError *error = nil;
    id<MTLComputePipelineState> pso =
        [d newComputePipelineStateWithDescriptor:desc
                                         options:MTLPipelineOptionNone
                                      reflection:nil
                                           error:&error];
    if (!pso) {
      mr_set_error(error, "compute pipeline");
      return 0;
    }
    mr_archive_add_compute(desc);
    return (jlong)(uintptr_t)pso;
  }
}

extern "C" JNIEXPORT jlong JNICALL MR_JNI(nComputePipelineCreateTranslated)(
    JNIEnv *, jclass, jlong device, jlong library) {
  return mr_compute_translated(device, library, false);
}

extern "C" JNIEXPORT jlong JNICALL
MR_JNI(nComputePipelineCreateTranslatedAsync)(JNIEnv *, jclass, jlong device,
                                              jlong library) {
  return mr_compute_translated(device, library, true);
}

extern "C" JNIEXPORT jintArray JNICALL MR_JNI(nComputePipelineInfo)(JNIEnv *env,
                                                                    jclass,
                                                                    jlong pso) {
  id<MTLComputePipelineState> p = (id<MTLComputePipelineState>)(uintptr_t)pso;
  if (!p)
    return nullptr;
  jint v[3] = {(jint)p.maxTotalThreadsPerThreadgroup,
               (jint)p.threadExecutionWidth,
               (jint)p.staticThreadgroupMemoryLength};
  jintArray out = env->NewIntArray(3);
  env->SetIntArrayRegion(out, 0, 3, v);
  return out;
}

extern "C" JNIEXPORT jint JNICALL MR_JNI(nPipelineReady)(JNIEnv *, jclass,
                                                         jlong handle) {
  MRAsyncPipeline *a = (MRAsyncPipeline *)(uintptr_t)handle;
  return a ? a->state.load() : -1;
}

extern "C" JNIEXPORT jlong JNICALL MR_JNI(nPipelineResult)(JNIEnv *, jclass,
                                                           jlong handle) {
  MRAsyncPipeline *a = (MRAsyncPipeline *)(uintptr_t)handle;
  return a && a->state.load() == 1 ? (jlong)(uintptr_t)a->pso : 0;
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nPipelineAsyncFree)(
    JNIEnv *, jclass, jlong handle, jboolean releasePso) {
  MRAsyncPipeline *a = (MRAsyncPipeline *)(uintptr_t)handle;
  if (!a || a->state.load() == 0)
    return;
  if (releasePso && a->pso)
    [a->pso release];
  delete a;
}

extern "C" JNIEXPORT jboolean JNICALL MR_JNI(nPipelineCacheInit)(JNIEnv *env,
                                                                 jclass,
                                                                 jlong device,
                                                                 jstring path) {
  @autoreleasepool {
    if (@available(macOS 11.0, *)) {
      id<MTLDevice> d = (id<MTLDevice>)(uintptr_t)device;
      std::lock_guard<std::mutex> lock(g_archiveMutex);
      if (g_mrArchive)
        return JNI_TRUE;
      MTLBinaryArchiveDescriptor *ad =
          [[[MTLBinaryArchiveDescriptor alloc] init] autorelease];
      if (path) {
        NSString *p =
            [NSString stringWithUTF8String:mr_jstring(env, path).c_str()];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p])
          ad.url = [NSURL fileURLWithPath:p];
      }
      NSError *e = nil;
      g_mrArchive = [d newBinaryArchiveWithDescriptor:ad error:&e];
      if (!g_mrArchive && ad.url) {
        ad.url = nil;
        g_mrArchive = [d newBinaryArchiveWithDescriptor:ad error:&e];
      }
      if (!g_mrArchive)
        mr_set_error(e, "binary archive");
      return g_mrArchive ? JNI_TRUE : JNI_FALSE;
    }
    return JNI_FALSE;
  }
}

extern "C" JNIEXPORT jboolean JNICALL
MR_JNI(nPipelineCacheSerialize)(JNIEnv *env, jclass, jstring path) {
  @autoreleasepool {
    if (@available(macOS 11.0, *)) {
      if (!path)
        return JNI_FALSE;
      std::lock_guard<std::mutex> lock(g_archiveMutex);
      if (!g_mrArchive)
        return JNI_FALSE;
      NSString *p =
          [NSString stringWithUTF8String:mr_jstring(env, path).c_str()];
      NSError *e = nil;
      BOOL ok = [g_mrArchive serializeToURL:[NSURL fileURLWithPath:p] error:&e];
      if (!ok)
        mr_set_error(e, "binary archive serialize");
      return ok ? JNI_TRUE : JNI_FALSE;
    }
    return JNI_FALSE;
  }
}

extern "C" JNIEXPORT jlong JNICALL MR_JNI(nCtxCreate)(JNIEnv *, jclass,
                                                      jlong device, jlong queue,
                                                      jlong library) {
  @autoreleasepool {
    MRContext *ctx = new MRContext();
    ctx->device = [(id<MTLDevice>)(uintptr_t)device retain];
    ctx->queue = [(id<MTLCommandQueue>)(uintptr_t)queue retain];
    ctx->library = [(id<MTLLibrary>)(uintptr_t)library retain];
    ctx->event = [ctx->device newSharedEvent];
    ctx->event.signaledValue = 0;
    mr_setup_timestamps(ctx);
    g_backendCtx = ctx;
    NSError *error = nil;
    MTLRenderPipelineDescriptor *desc =
        [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
    desc.vertexFunction =
        [[ctx->library newFunctionWithName:@"mr_present_vertex"] autorelease];
    desc.fragmentFunction =
        [[ctx->library newFunctionWithName:@"mr_present_fragment"] autorelease];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    ctx->presentPipeline =
        [ctx->device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!ctx->presentPipeline) {
      mr_set_error(error, "present pipeline");
      [ctx->event release];
      [ctx->library release];
      [ctx->queue release];
      [ctx->device release];
      delete ctx;
      return 0;
    }
    MTLDepthStencilDescriptor *dsd =
        [[[MTLDepthStencilDescriptor alloc] init] autorelease];
    dsd.depthCompareFunction = MTLCompareFunctionAlways;
    dsd.depthWriteEnabled = YES;
    ctx->clearDepthWrite = [ctx->device newDepthStencilStateWithDescriptor:dsd];
    dsd.depthWriteEnabled = NO;
    ctx->clearDepthKeep = [ctx->device newDepthStencilStateWithDescriptor:dsd];
    return (jlong)(uintptr_t)ctx;
  }
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxDestroy)(JNIEnv *, jclass,
                                                      jlong handle) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx)
    return;
  if (g_backendCtx == ctx)
    g_backendCtx = nullptr;
  mr_end_encoders(ctx);
  if (ctx->cmd) {
    [ctx->cmd commit];
    [ctx->cmd waitUntilCompleted];
    [ctx->cmd release];
    ctx->cmd = nil;
  }
  for (auto &entry : ctx->clearPipelines)
    [entry.second release];
  [ctx->clearDepthWrite release];
  [ctx->clearDepthKeep release];
  [ctx->presentPipeline release];
  [ctx->event release];
  [ctx->library release];
  [ctx->queue release];
  [ctx->device release];
  for (int i = 0; i < MR_SAMPLE_SLOTS; i++)
    [ctx->sampleBuffers[i] release];
  delete ctx;
}

extern "C" JNIEXPORT jboolean JNICALL MR_JNI(nCtxBeginRender)(
    JNIEnv *env, jclass, jlong handle, jstring label, jlong colorTex,
    jint colorLevel, jint colorSlice, jboolean clearColor, jfloat r, jfloat g,
    jfloat b, jfloat a, jlong depthTex, jint depthLevel, jint depthSlice,
    jboolean clearDepth, jdouble depth) {
  @autoreleasepool {
    MRContext *ctx = (MRContext *)(uintptr_t)handle;
    mr_end_encoders(ctx);
    id<MTLTexture> color = (id<MTLTexture>)(uintptr_t)colorTex;
    id<MTLTexture> depthTexture = (id<MTLTexture>)(uintptr_t)depthTex;
    MTLRenderPassDescriptor *rp =
        [MTLRenderPassDescriptor renderPassDescriptor];
    int width = 0, height = 0;
    if (color) {
      rp.colorAttachments[0].texture = color;
      rp.colorAttachments[0].level = (NSUInteger)colorLevel;
      rp.colorAttachments[0].slice = (NSUInteger)colorSlice;
      rp.colorAttachments[0].loadAction =
          clearColor ? MTLLoadActionClear : MTLLoadActionLoad;
      rp.colorAttachments[0].clearColor = MTLClearColorMake(r, g, b, a);
      rp.colorAttachments[0].storeAction = MTLStoreActionUnknown;
      width = (int)MAX((NSUInteger)1, color.width >> colorLevel);
      height = (int)MAX((NSUInteger)1, color.height >> colorLevel);
    }
    if (depthTexture) {
      rp.depthAttachment.texture = depthTexture;
      rp.depthAttachment.level = (NSUInteger)depthLevel;
      rp.depthAttachment.slice = (NSUInteger)depthSlice;
      rp.depthAttachment.loadAction =
          clearDepth ? MTLLoadActionClear : MTLLoadActionLoad;
      rp.depthAttachment.clearDepth = depth;
      rp.depthAttachment.storeAction = MTLStoreActionUnknown;
      if (!color) {
        width = (int)MAX((NSUInteger)1, depthTexture.width >> depthLevel);
        height = (int)MAX((NSUInteger)1, depthTexture.height >> depthLevel);
      }
    }
    if (!color && !depthTexture) {
      g_backendLastError = "render pass without attachments";
      return JNI_FALSE;
    }
    std::string labelText = label ? mr_jstring(env, label) : std::string();
    id<MTLCommandBuffer> cmdBuffer = mr_cmd(ctx);
    mr_attach_samples(ctx, rp, labelText);
    ctx->render = [[cmdBuffer renderCommandEncoderWithDescriptor:rp] retain];
    if (!ctx->render) {
      g_backendLastError = "renderCommandEncoderWithDescriptor failed";
      return JNI_FALSE;
    }
    ctx->renderDepth = depthTexture;
    ctx->terrainPass = depthTexture && labelText == "metalrender_terrain";
    ctx->frameEncoders++;
    if (label) {
      ctx->render.label = [NSString stringWithUTF8String:labelText.c_str()];
    }
    ctx->targetWidth = width;
    ctx->targetHeight = height;
    ctx->colorFormat = color ? color.pixelFormat : MTLPixelFormatInvalid;
    ctx->colorCount = color ? 1 : 0;
    ctx->colorStore[0] = (int)MTLStoreActionStore;
    ctx->depthFormat =
        depthTexture ? depthTexture.pixelFormat : MTLPixelFormatInvalid;
    MTLViewport vp = {0.0, 0.0, (double)width, (double)height, 0.0, 1.0};
    [ctx->render setViewport:vp];
    return JNI_TRUE;
  }
}

extern "C" JNIEXPORT jboolean JNICALL MR_JNI(nCtxBeginRenderMrt)(
    JNIEnv *env, jclass, jlong handle, jstring label, jlongArray colorTextures,
    jintArray loadActions, jfloatArray clearColors, jlong depthTex,
    jint depthLoad, jfloat clearDepth, jintArray storeActions) {
  @autoreleasepool {
    MRContext *ctx = (MRContext *)(uintptr_t)handle;
    mr_end_encoders(ctx);
    jsize n = colorTextures ? env->GetArrayLength(colorTextures) : 0;
    if (n > 8)
      n = 8;
    std::vector<jlong> texs((size_t)n);
    std::vector<jint> loads((size_t)n, (jint)MTLLoadActionLoad);
    std::vector<jint> stores((size_t)n, (jint)MTLStoreActionStore);
    std::vector<jfloat> clears((size_t)n * 4, 0.0f);
    if (n > 0)
      env->GetLongArrayRegion(colorTextures, 0, n, texs.data());
    if (loadActions)
      env->GetIntArrayRegion(loadActions, 0,
                             std::min(n, env->GetArrayLength(loadActions)),
                             loads.data());
    if (storeActions)
      env->GetIntArrayRegion(storeActions, 0,
                             std::min(n, env->GetArrayLength(storeActions)),
                             stores.data());
    if (clearColors)
      env->GetFloatArrayRegion(
          clearColors, 0, std::min(n * 4, env->GetArrayLength(clearColors)),
          clears.data());
    id<MTLTexture> depthTexture = (id<MTLTexture>)(uintptr_t)depthTex;
    MTLRenderPassDescriptor *rp =
        [MTLRenderPassDescriptor renderPassDescriptor];
    int width = 0, height = 0;
    id<MTLTexture> first = nil;
    for (jsize i = 0; i < n; i++) {
      id<MTLTexture> t = (id<MTLTexture>)(uintptr_t)texs[(size_t)i];
      if (!t)
        continue;
      if (!first)
        first = t;
      rp.colorAttachments[i].texture = t;
      rp.colorAttachments[i].loadAction = (MTLLoadAction)loads[(size_t)i];
      rp.colorAttachments[i].storeAction = MTLStoreActionUnknown;
      rp.colorAttachments[i].clearColor = MTLClearColorMake(
          clears[(size_t)i * 4], clears[(size_t)i * 4 + 1],
          clears[(size_t)i * 4 + 2], clears[(size_t)i * 4 + 3]);
    }
    if (first) {
      width = (int)first.width;
      height = (int)first.height;
    }
    if (depthTexture) {
      rp.depthAttachment.texture = depthTexture;
      rp.depthAttachment.loadAction = (MTLLoadAction)depthLoad;
      rp.depthAttachment.clearDepth = clearDepth;
      rp.depthAttachment.storeAction = MTLStoreActionUnknown;
      if (!first) {
        width = (int)depthTexture.width;
        height = (int)depthTexture.height;
      }
    }
    if (!first && !depthTexture) {
      g_backendLastError = "render pass without attachments";
      return JNI_FALSE;
    }
    std::string labelText = label ? mr_jstring(env, label) : std::string();
    id<MTLCommandBuffer> cmdBuffer = mr_cmd(ctx);
    mr_attach_samples(ctx, rp, labelText);
    ctx->render = [[cmdBuffer renderCommandEncoderWithDescriptor:rp] retain];
    if (!ctx->render) {
      g_backendLastError = "renderCommandEncoderWithDescriptor failed";
      return JNI_FALSE;
    }
    ctx->renderDepth = depthTexture;
    ctx->terrainPass = false;
    ctx->frameEncoders++;
    if (label)
      ctx->render.label = [NSString stringWithUTF8String:labelText.c_str()];
    ctx->targetWidth = width;
    ctx->targetHeight = height;
    ctx->colorFormat = first ? first.pixelFormat : MTLPixelFormatInvalid;
    ctx->colorCount = (int)n;
    for (jsize i = 0; i < n; i++)
      ctx->colorStore[i] = stores[(size_t)i] == (jint)MTLStoreActionUnknown
                               ? (int)MTLStoreActionStore
                               : stores[(size_t)i];
    ctx->depthFormat =
        depthTexture ? depthTexture.pixelFormat : MTLPixelFormatInvalid;
    MTLViewport vp = {0.0, 0.0, (double)width, (double)height, 0.0, 1.0};
    [ctx->render setViewport:vp];
    return JNI_TRUE;
  }
}

extern "C" JNIEXPORT jboolean JNICALL MR_JNI(nCtxBeginCompute)(
    JNIEnv *env, jclass, jlong handle, jstring label, jlong pipeline) {
  @autoreleasepool {
    MRContext *ctx = (MRContext *)(uintptr_t)handle;
    mr_end_encoders(ctx);
    ctx->compute = [[mr_cmd(ctx) computeCommandEncoder] retain];
    if (!ctx->compute) {
      g_backendLastError = "computeCommandEncoder failed";
      return JNI_FALSE;
    }
    ctx->frameEncoders++;
    if (label)
      ctx->compute.label =
          [NSString stringWithUTF8String:mr_jstring(env, label).c_str()];
    if (pipeline)
      [ctx->compute
          setComputePipelineState:(id<MTLComputePipelineState>)(uintptr_t)
                                      pipeline];
    return JNI_TRUE;
  }
}

extern "C" JNIEXPORT void JNICALL
MR_JNI(nCtxSetComputePipeline)(JNIEnv *, jclass, jlong handle, jlong pipeline) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (ctx->compute && pipeline)
    [ctx->compute
        setComputePipelineState:(id<MTLComputePipelineState>)(uintptr_t)
                                    pipeline];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxSetComputeBuffer)(
    JNIEnv *, jclass, jlong handle, jlong buffer, jlong offset, jint index) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (ctx->compute)
    [ctx->compute setBuffer:(id<MTLBuffer>)(uintptr_t)buffer
                     offset:(NSUInteger)offset
                    atIndex:(NSUInteger)index];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxSetComputeTexture)(
    JNIEnv *, jclass, jlong handle, jlong texture, jint index) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (ctx->compute)
    [ctx->compute setTexture:(id<MTLTexture>)(uintptr_t)texture
                     atIndex:(NSUInteger)index];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxSetComputeSampler)(
    JNIEnv *, jclass, jlong handle, jlong sampler, jint index) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (ctx->compute && sampler)
    [ctx->compute setSamplerState:(id<MTLSamplerState>)(uintptr_t)sampler
                          atIndex:(NSUInteger)index];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxDispatch)(JNIEnv *, jclass,
                                                       jlong handle, jint gx,
                                                       jint gy, jint gz,
                                                       jint tx, jint ty,
                                                       jint tz) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->compute)
    return;
  [ctx->compute dispatchThreadgroups:MTLSizeMake((NSUInteger)gx, (NSUInteger)gy,
                                                 (NSUInteger)gz)
               threadsPerThreadgroup:MTLSizeMake((NSUInteger)tx, (NSUInteger)ty,
                                                 (NSUInteger)tz)];
}

extern "C" JNIEXPORT void JNICALL
MR_JNI(nCtxDispatchIndirect)(JNIEnv *, jclass, jlong handle, jlong buffer,
                             jlong offset, jint tx, jint ty, jint tz) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->compute)
    return;
  [ctx->compute
      dispatchThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)(uintptr_t)buffer
                        indirectBufferOffset:(NSUInteger)offset
                       threadsPerThreadgroup:MTLSizeMake((NSUInteger)tx,
                                                         (NSUInteger)ty,
                                                         (NSUInteger)tz)];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxEndCompute)(JNIEnv *, jclass,
                                                         jlong handle) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->compute)
    return;
  [ctx->compute endEncoding];
  [ctx->compute release];
  ctx->compute = nil;
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxEndEncoder)(JNIEnv *, jclass,
                                                         jlong handle) {
  mr_end_encoders((MRContext *)(uintptr_t)handle);
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxPushDebugGroup)(JNIEnv *env,
                                                             jclass,
                                                             jlong handle,
                                                             jstring label) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->render || !label)
    return;
  @autoreleasepool {
    std::string s = mr_jstring(env, label);
    [ctx->render pushDebugGroup:[NSString stringWithUTF8String:s.c_str()]];
  }
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxPopDebugGroup)(JNIEnv *, jclass,
                                                            jlong handle) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (ctx->render)
    [ctx->render popDebugGroup];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxSetPipeline)(
    JNIEnv *, jclass, jlong handle, jlong pso, jlong dss, jint cullMode,
    jint winding, jint fillMode, jfloat depthBias, jfloat slopeScale) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->render)
    return;
  [ctx->render
      setRenderPipelineState:(id<MTLRenderPipelineState>)(uintptr_t)pso];
  if (dss)
    [ctx->render setDepthStencilState:(id<MTLDepthStencilState>)(uintptr_t)dss];
  [ctx->render setCullMode:(MTLCullMode)cullMode];
  [ctx->render setFrontFacingWinding:(MTLWinding)winding];
  [ctx->render setTriangleFillMode:(MTLTriangleFillMode)fillMode];
  [ctx->render setDepthBias:depthBias slopeScale:slopeScale clamp:0.0f];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxSetVertexBuffer)(
    JNIEnv *, jclass, jlong handle, jlong buffer, jlong offset, jint index) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->render)
    return;
  [ctx->render setVertexBuffer:(id<MTLBuffer>)(uintptr_t)buffer
                        offset:(NSUInteger)offset
                       atIndex:(NSUInteger)index];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxSetBuffer)(
    JNIEnv *, jclass, jlong handle, jlong buffer, jlong offset, jint index) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->render)
    return;
  id<MTLBuffer> b = (id<MTLBuffer>)(uintptr_t)buffer;
  [ctx->render setVertexBuffer:b
                        offset:(NSUInteger)offset
                       atIndex:(NSUInteger)index];
  [ctx->render setFragmentBuffer:b
                          offset:(NSUInteger)offset
                         atIndex:(NSUInteger)index];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxSetTexture)(JNIEnv *, jclass,
                                                         jlong handle,
                                                         jlong texture,
                                                         jlong samplerState,
                                                         jint index) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->render)
    return;
  id<MTLTexture> t = (id<MTLTexture>)(uintptr_t)texture;
  id<MTLSamplerState> s = (id<MTLSamplerState>)(uintptr_t)samplerState;
  [ctx->render setVertexTexture:t atIndex:(NSUInteger)index];
  [ctx->render setFragmentTexture:t atIndex:(NSUInteger)index];
  if (s) {
    NSUInteger samplerIndex = (NSUInteger)(index == MR_TEX_CUBE ? 0 : index);
    [ctx->render setVertexSamplerState:s atIndex:samplerIndex];
    [ctx->render setFragmentSamplerState:s atIndex:samplerIndex];
  }
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxSetScissor)(JNIEnv *, jclass,
                                                         jlong handle, jint x,
                                                         jint y, jint w,
                                                         jint h) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->render)
    return;
  int x0 = MAX(0, MIN(x, ctx->targetWidth));
  int y0 = MAX(0, MIN(y, ctx->targetHeight));
  int x1 = MAX(x0, MIN(x + w, ctx->targetWidth));
  int y1 = MAX(y0, MIN(y + h, ctx->targetHeight));
  MTLScissorRect rect = {(NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0),
                         (NSUInteger)(y1 - y0)};
  [ctx->render setScissorRect:rect];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxSetViewport)(JNIEnv *, jclass,
                                                          jlong handle, jint x,
                                                          jint y, jint w,
                                                          jint h) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->render)
    return;
  if (w < 0 || h < 0) {
    w = ctx->targetWidth;
    h = ctx->targetHeight;
    x = 0;
    y = 0;
  }
  MTLViewport vp = {(double)x,         (double)y, (double)MAX(w, 1),
                    (double)MAX(h, 1), 0.0,       1.0};
  [ctx->render setViewport:vp];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxDraw)(JNIEnv *, jclass,
                                                   jlong handle, jint primitive,
                                                   jint start, jint count,
                                                   jint instances) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->render || count <= 0)
    return;
  [ctx->render drawPrimitives:(MTLPrimitiveType)primitive
                  vertexStart:(NSUInteger)start
                  vertexCount:(NSUInteger)count
                instanceCount:(NSUInteger)(instances > 0 ? instances : 1)];
}

extern "C" JNIEXPORT void JNICALL
MR_JNI(nCtxDrawIndexed)(JNIEnv *, jclass, jlong handle, jint primitive,
                        jint indexCount, jboolean index32, jlong indexBuffer,
                        jlong indexOffset, jint instances, jint baseVertex) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->render || indexCount <= 0 || !indexBuffer)
    return;
  [ctx->render
      drawIndexedPrimitives:(MTLPrimitiveType)primitive
                 indexCount:(NSUInteger)indexCount
                  indexType:index32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16
                indexBuffer:(id<MTLBuffer>)(uintptr_t)indexBuffer
          indexBufferOffset:(NSUInteger)indexOffset
              instanceCount:(NSUInteger)(instances > 0 ? instances : 1)
                 baseVertex:(NSInteger)baseVertex
               baseInstance:0];
}

static id<MTLRenderPipelineState> mr_clear_pipeline(MRContext *ctx,
                                                    bool depthOnly = false) {
  uint64_t key =
      ((uint64_t)ctx->colorFormat << 32) | (uint64_t)ctx->depthFormat;
  if (depthOnly)
    key |= (1ull << 63);
  auto it = ctx->clearPipelines.find(key);
  if (it != ctx->clearPipelines.end())
    return it->second;
  NSError *error = nil;
  MTLRenderPipelineDescriptor *desc =
      [[[MTLRenderPipelineDescriptor alloc] init] autorelease];
  desc.vertexFunction =
      [[ctx->library newFunctionWithName:@"mr_clear_vertex"] autorelease];
  desc.fragmentFunction =
      [[ctx->library newFunctionWithName:@"mr_clear_fragment"] autorelease];
  desc.colorAttachments[0].pixelFormat = ctx->colorFormat;
  if (depthOnly && ctx->colorFormat != MTLPixelFormatInvalid)
    desc.colorAttachments[0].writeMask = MTLColorWriteMaskNone;
  desc.depthAttachmentPixelFormat = ctx->depthFormat;
  id<MTLRenderPipelineState> pso =
      [ctx->device newRenderPipelineStateWithDescriptor:desc error:&error];
  if (!pso) {
    mr_set_error(error, "clear pipeline");
    return nil;
  }
  ctx->clearPipelines[key] = pso;
  return pso;
}

extern "C" JNIEXPORT jboolean JNICALL MR_JNI(nCtxClearRect)(
    JNIEnv *, jclass, jlong handle, jint x, jint y, jint w, jint h, jfloat r,
    jfloat g, jfloat b, jfloat a, jfloat depth, jboolean writeDepth) {
  @autoreleasepool {
    MRContext *ctx = (MRContext *)(uintptr_t)handle;
    if (!ctx->render)
      return JNI_FALSE;
    id<MTLRenderPipelineState> pso = mr_clear_pipeline(ctx);
    if (!pso)
      return JNI_FALSE;
    struct {
      float color[4];
      float depth;
    } params = {{r, g, b, a}, depth};
    [ctx->render setRenderPipelineState:pso];
    [ctx->render setDepthStencilState:writeDepth ? ctx->clearDepthWrite
                                                 : ctx->clearDepthKeep];
    [ctx->render setCullMode:MTLCullModeNone];
    [ctx->render setTriangleFillMode:MTLTriangleFillModeFill];
    [ctx->render setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
    [ctx->render setVertexBytes:&params length:sizeof(params) atIndex:0];
    [ctx->render setFragmentBytes:&params length:sizeof(params) atIndex:0];
    int x0 = MAX(0, MIN(x, ctx->targetWidth));
    int y0 = MAX(0, MIN(y, ctx->targetHeight));
    int x1 = MAX(x0, MIN(x + w, ctx->targetWidth));
    int y1 = MAX(y0, MIN(y + h, ctx->targetHeight));
    MTLScissorRect rect = {(NSUInteger)x0, (NSUInteger)y0,
                           (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0)};
    [ctx->render setScissorRect:rect];
    if (x1 > x0 && y1 > y0)
      [ctx->render drawPrimitives:MTLPrimitiveTypeTriangle
                      vertexStart:0
                      vertexCount:3];
    MTLScissorRect full = {0, 0, (NSUInteger)ctx->targetWidth,
                           (NSUInteger)ctx->targetHeight};
    [ctx->render setScissorRect:full];
    return JNI_TRUE;
  }
}

extern "C" JNIEXPORT jboolean JNICALL
MR_JNI(nCtxClearDepthFolded)(JNIEnv *, jclass, jlong handle, jdouble depth) {
  @autoreleasepool {
    MRContext *ctx = (MRContext *)(uintptr_t)handle;
    if (!ctx->render || ctx->depthFormat == MTLPixelFormatInvalid ||
        ctx->terrainPass)
      return JNI_FALSE;
    id<MTLRenderPipelineState> pso = mr_clear_pipeline(ctx, true);
    if (!pso)
      return JNI_FALSE;
    struct {
      float color[4];
      float depth;
    } params = {{0, 0, 0, 0}, (float)depth};
    [ctx->render setRenderPipelineState:pso];
    [ctx->render setDepthStencilState:ctx->clearDepthWrite];
    [ctx->render setCullMode:MTLCullModeNone];
    [ctx->render setTriangleFillMode:MTLTriangleFillModeFill];
    [ctx->render setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
    [ctx->render setVertexBytes:&params length:sizeof(params) atIndex:0];
    [ctx->render setFragmentBytes:&params length:sizeof(params) atIndex:0];
    MTLScissorRect full = {0, 0, (NSUInteger)ctx->targetWidth,
                           (NSUInteger)ctx->targetHeight};
    [ctx->render setScissorRect:full];
    MTLViewport vp = {
        0.0, 0.0, (double)ctx->targetWidth, (double)ctx->targetHeight,
        0.0, 1.0};
    [ctx->render setViewport:vp];
    [ctx->render drawPrimitives:MTLPrimitiveTypeTriangle
                    vertexStart:0
                    vertexCount:3];
    return JNI_TRUE;
  }
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxCopyBuffer)(
    JNIEnv *, jclass, jlong handle, jlong src, jlong srcOffset, jlong dst,
    jlong dstOffset, jlong length) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (length <= 0)
    return;
  [mr_blit(ctx) copyFromBuffer:(id<MTLBuffer>)(uintptr_t)src
                  sourceOffset:(NSUInteger)srcOffset
                      toBuffer:(id<MTLBuffer>)(uintptr_t)dst
             destinationOffset:(NSUInteger)dstOffset
                          size:(NSUInteger)length];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxCopyBufferToTexture)(
    JNIEnv *, jclass, jlong handle, jlong src, jlong srcOffset,
    jint bytesPerRow, jint bytesPerImage, jlong texture, jint slice, jint mip,
    jint x, jint y, jint w, jint h) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (w <= 0 || h <= 0)
    return;
  [mr_blit(ctx) copyFromBuffer:(id<MTLBuffer>)(uintptr_t)src
                  sourceOffset:(NSUInteger)srcOffset
             sourceBytesPerRow:(NSUInteger)bytesPerRow
           sourceBytesPerImage:(NSUInteger)bytesPerImage
                    sourceSize:MTLSizeMake((NSUInteger)w, (NSUInteger)h, 1)
                     toTexture:(id<MTLTexture>)(uintptr_t)texture
              destinationSlice:(NSUInteger)slice
              destinationLevel:(NSUInteger)mip
             destinationOrigin:MTLOriginMake((NSUInteger)x, (NSUInteger)y, 0)];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxCopyTextureToBuffer)(
    JNIEnv *, jclass, jlong handle, jlong texture, jint slice, jint mip, jint x,
    jint y, jint w, jint h, jlong dst, jlong dstOffset, jint bytesPerRow,
    jint bytesPerImage) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (w <= 0 || h <= 0)
    return;
  [mr_blit(ctx) copyFromTexture:(id<MTLTexture>)(uintptr_t)texture
                    sourceSlice:(NSUInteger)slice
                    sourceLevel:(NSUInteger)mip
                   sourceOrigin:MTLOriginMake((NSUInteger)x, (NSUInteger)y, 0)
                     sourceSize:MTLSizeMake((NSUInteger)w, (NSUInteger)h, 1)
                       toBuffer:(id<MTLBuffer>)(uintptr_t)dst
              destinationOffset:(NSUInteger)dstOffset
         destinationBytesPerRow:(NSUInteger)bytesPerRow
       destinationBytesPerImage:(NSUInteger)bytesPerImage];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxCopyTextureToTexture)(
    JNIEnv *, jclass, jlong handle, jlong src, jint srcSlice, jint srcMip,
    jint sx, jint sy, jlong dst, jint dstSlice, jint dstMip, jint dx, jint dy,
    jint w, jint h) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (w <= 0 || h <= 0)
    return;
  [mr_blit(ctx)
        copyFromTexture:(id<MTLTexture>)(uintptr_t)src
            sourceSlice:(NSUInteger)srcSlice
            sourceLevel:(NSUInteger)srcMip
           sourceOrigin:MTLOriginMake((NSUInteger)sx, (NSUInteger)sy, 0)
             sourceSize:MTLSizeMake((NSUInteger)w, (NSUInteger)h, 1)
              toTexture:(id<MTLTexture>)(uintptr_t)dst
       destinationSlice:(NSUInteger)dstSlice
       destinationLevel:(NSUInteger)dstMip
      destinationOrigin:MTLOriginMake((NSUInteger)dx, (NSUInteger)dy, 0)];
}

static bool mr_should_present(MRContext *ctx) {
  uint64_t now = mr_now_ns();
  if (ctx->lastPresentCallNs) {
    double interval = (double)(now - ctx->lastPresentCallNs);
    interval = std::max(interval - (double)ctx->lastDrawableWaitNs, 500000.0);
    ctx->lastDrawableWaitNs = 0;
    ctx->avgFrameIntervalNs =
        ctx->avgFrameIntervalNs == 0.0
            ? interval
            : ctx->avgFrameIntervalNs * 0.9 + interval * 0.1;
  }
  ctx->lastPresentCallNs = now;
  if (!g_pacedAllowed.load() || g_vsyncOn.load())
    return true;
  uint64_t period = g_refreshPeriodNs.load();
  uint64_t next = g_nextRefreshNs.load();
  if (period == 0 || next == 0 || ctx->avgFrameIntervalNs == 0.0)
    return true;
  if (ctx->lastPresentNs && now - ctx->lastPresentNs > period * 2)
    return true;
  uint64_t tick = g_linkTick.load();
  if (ctx->lastPresentNs == 0 || tick != ctx->lastPresentTick) {
    ctx->lastPresentTick = tick;
    return true;
  }
  return false;
}

static std::atomic<void *> g_prefetchedDrawable{nullptr};
static std::atomic<bool> g_prefetchBusy{false};

static void mr_prefetch_drawable(CAMetalLayer *layer) {
  if (g_prefetchBusy.exchange(true))
    return;
  [layer retain];
  static dispatch_queue_t queue =
      dispatch_queue_create("metalrender.drawable", DISPATCH_QUEUE_SERIAL);
  dispatch_async(queue, ^{
    @autoreleasepool {
      id<CAMetalDrawable> next = [layer nextDrawable];
      if (next) {
        [next retain];
        void *old = g_prefetchedDrawable.exchange((void *)next);
        if (old)
          [(id)old release];
      }
    }
    g_prefetchBusy.store(false);
    [layer release];
  });
}

extern "C" JNIEXPORT jboolean JNICALL MR_JNI(nCtxPresent)(JNIEnv *, jclass,
                                                          jlong handle,
                                                          jlong layerHandle,
                                                          jlong sourceTexture,
                                                          jlong mainDepth) {
  @autoreleasepool {
    MRContext *ctx = (MRContext *)(uintptr_t)handle;
    CAMetalLayer *layer = (CAMetalLayer *)(uintptr_t)layerHandle;
    id<MTLTexture> source = (id<MTLTexture>)(uintptr_t)sourceTexture;
    ctx->deadDepth = (id<MTLTexture>)(uintptr_t)mainDepth;
    mr_end_encoders(ctx);
    ctx->deadDepth = nil;
    if (!layer || !source)
      return JNI_FALSE;
    if (!mr_should_present(ctx)) {
      g_backendSkippedPresents.fetch_add(1);
      return JNI_TRUE;
    }
    bool wantSync = g_vsyncOn.load() || g_pacedAllowed.load();
    if (layer.displaySyncEnabled != (wantSync ? YES : NO))
      layer.displaySyncEnabled = wantSync ? YES : NO;
    mr_m4_attach_layer(layer);
    id<CAMetalDrawable> drawable = nil;
    bool prefetched = g_pacedAllowed.load() && !g_vsyncOn.load();
    if (prefetched) {
      drawable = (id<CAMetalDrawable>)g_prefetchedDrawable.exchange(nullptr);
      if (!drawable) {
        mr_prefetch_drawable(layer);
        ctx->lastPresentTick = 0;
        g_backendSkippedPresents.fetch_add(1);
        return JNI_TRUE;
      }
      [drawable autorelease];
    } else {
      uint64_t waitStart = mr_now_ns();
      drawable = [layer nextDrawable];
      ctx->lastDrawableWaitNs = mr_now_ns() - waitStart;
    }
    if (!drawable)
      return JNI_FALSE;
    ctx->lastPresentNs = mr_now_ns();
    g_backendPresents.fetch_add(1);
    MTLRenderPassDescriptor *rp =
        [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = drawable.texture;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cmd = mr_cmd(ctx);
    mr_attach_samples(ctx, rp, "metalrender present");
    ctx->frameEncoders++;
    id<MTLRenderCommandEncoder> enc =
        [cmd renderCommandEncoderWithDescriptor:rp];
    enc.label = @"metalrender present";
    MTLViewport vp = {0.0,
                      0.0,
                      (double)drawable.texture.width,
                      (double)drawable.texture.height,
                      0.0,
                      1.0};
    [enc setViewport:vp];
    [enc setRenderPipelineState:ctx->presentPipeline];
    [enc setFragmentTexture:source atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    if (g_presentationDiagnostics.load())
      [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
        double timestamp = presented.presentedTime;
        std::lock_guard<std::mutex> lock(g_presentStatsMutex);
        g_presentCallbacks++;
        if (timestamp <= 0.0) {
          g_presentUnavailable++;
        } else if (g_lastPresentedTime > 0.0 &&
                   timestamp <= g_lastPresentedTime) {
          g_presentOutOfOrder++;
        } else {
          if (g_lastPresentedTime > 0.0) {
            if (g_presentIntervalCount < 8192)
              g_presentIntervals[g_presentIntervalCount++] =
                  (timestamp - g_lastPresentedTime) * 1000.0;
            else
              g_presentOverflow++;
          }
          g_lastPresentedTime = timestamp;
        }
      }];
    [cmd presentDrawable:drawable];
    if (prefetched)
      mr_prefetch_drawable(layer);
    return JNI_TRUE;
  }
}

extern "C" JNIEXPORT jlong JNICALL MR_JNI(nCtxSubmit)(JNIEnv *, jclass,
                                                      jlong handle,
                                                      jboolean frameEnd) {
  @autoreleasepool {
    MRContext *ctx = (MRContext *)(uintptr_t)handle;
    mr_end_encoders(ctx);
    id<MTLCommandBuffer> cmd = mr_cmd(ctx);
    uint64_t serial = ctx->openSerial++;
    [cmd encodeSignalEvent:ctx->event value:serial];
    MRSampleRange range;
    id<MTLCounterSampleBuffer> sampleBuffer = nil;
    if (ctx->cmdHasSamples) {
      range.slot = ctx->sampleSlot;
      range.first = 0;
      range.count = ctx->sampleCursor;
      memcpy(range.cats, ctx->sampleCats, sizeof(range.cats));
      memcpy(range.labels, ctx->sampleLabels, sizeof(range.labels));
      sampleBuffer = ctx->sampleBuffers[ctx->sampleSlot];
      [sampleBuffer retain];
      ctx->sampleCursor = 0;
      ctx->cmdHasSamples = false;
      ctx->sampleSlot = (ctx->sampleSlot + 1) % MR_SAMPLE_SLOTS;
    }
    int encoders = 0;
    uint64_t endedFrame = 0;
    if (frameEnd) {
      encoders = ctx->frameEncoders;
      ctx->frameEncoders = 0;
      endedFrame =
          g_backendFrameInProgress.fetch_add(1, std::memory_order_acq_rel);
    }
    uint64_t cpuBase = ctx->timeBaseCpu, gpuBase = ctx->timeBaseGpu;
    uint64_t submitNs = mr_now_ns();
    bool presented = frameEnd && ctx->lastPresentNs >= submitNs - 50000000ull;
    bool isFrameEnd = frameEnd;
    bool sampledFrame =
        ctx->timestampsEnabled && ctx->profileFrame % ctx->profileInterval == 0;
    if (frameEnd)
      ctx->profileFrame++;
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> completed) {
      if (completed.GPUEndTime > completed.GPUStartTime) {
        std::lock_guard<std::mutex> lock(ctx->accMutex);
        ctx->frameAcc.gpuMs +=
            (completed.GPUEndTime - completed.GPUStartTime) * 1000.0;
      }
      if (sampleBuffer) {
        mr_collect_samples(ctx, range, sampleBuffer, cpuBase, gpuBase);
        [sampleBuffer release];
      }
      if (isFrameEnd) {
        g_backendCompletedFrame.store(endedFrame, std::memory_order_release);
        mr_publish_frame(ctx, encoders, sampledFrame);
        if (presented) {
          uint64_t latency = mr_now_ns() - submitNs;
          uint64_t old = g_gpuLatencyNs.load();
          g_gpuLatencyNs.store(
              old == 0 ? latency
                       : (uint64_t)((double)old * 0.9 + (double)latency * 0.1));
        }
      }
    }];
    [cmd commit];
    [cmd release];
    ctx->cmd = nil;
    if (frameEnd) {
      ctx->frameSerials[0] = ctx->frameSerials[1];
      ctx->frameSerials[1] = serial;
      ctx->frameWaitPending = true;
      g_backendEncoders.store(encoders);
    }
    return (jlong)serial;
  }
}

extern "C" JNIEXPORT jlong JNICALL MR_JNI(nCtxCompleted)(JNIEnv *, jclass,
                                                         jlong handle) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  return (jlong)ctx->event.signaledValue;
}

extern "C" JNIEXPORT jboolean JNICALL MR_JNI(nCtxWait)(JNIEnv *, jclass,
                                                       jlong handle,
                                                       jlong serial,
                                                       jlong timeoutMs) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (ctx->event.signaledValue >= (uint64_t)serial)
    return JNI_TRUE;
  if (timeoutMs <= 0)
    return JNI_FALSE;
  return [ctx->event waitUntilSignaledValue:(uint64_t)serial
                                  timeoutMS:(uint64_t)timeoutMs]
             ? JNI_TRUE
             : JNI_FALSE;
}

extern "C" JNIEXPORT jlong JNICALL MR_JNI(nQueryCreate)(JNIEnv *, jclass) {
  return (jlong)(uintptr_t)new MRQuery();
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nQueryRelease)(JNIEnv *, jclass,
                                                        jlong handle) {
  if (handle)
    mr_query_release((MRQuery *)(uintptr_t)handle);
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxQueryBegin)(JNIEnv *, jclass,
                                                         jlong handle,
                                                         jlong queryHandle) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  MRQuery *q = (MRQuery *)(uintptr_t)queryHandle;
  q->refs.fetch_add(1);
  [mr_cmd(ctx) addScheduledHandler:^(id<MTLCommandBuffer>) {
    q->startNs.store(mr_now_ns());
    q->started.store(true);
    mr_query_release(q);
  }];
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxQueryEnd)(JNIEnv *, jclass,
                                                       jlong handle,
                                                       jlong queryHandle) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  MRQuery *q = (MRQuery *)(uintptr_t)queryHandle;
  q->refs.fetch_add(1);
  [mr_cmd(ctx) addCompletedHandler:^(id<MTLCommandBuffer>) {
    q->endNs.store(mr_now_ns());
    q->ended.store(true);
    mr_query_release(q);
  }];
}

extern "C" JNIEXPORT jlong JNICALL MR_JNI(nQueryValue)(JNIEnv *, jclass,
                                                       jlong queryHandle) {
  MRQuery *q = (MRQuery *)(uintptr_t)queryHandle;
  if (!q->started.load() || !q->ended.load())
    return -1;
  uint64_t s = q->startNs.load();
  uint64_t e = q->endNs.load();
  return (jlong)(e > s ? e - s : 0);
}

extern "C" JNIEXPORT jlong JNICALL MR_JNI(nCtxRenderEncoder)(JNIEnv *, jclass,
                                                             jlong handle,
                                                             jboolean terrain) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (terrain && ctx->render && ctx->renderDepth) {
    ctx->terrainPass = true;
    ctx->render.label = @"metalrender world";
    if (ctx->cmdHasSamples && ctx->sampleCursor >= 2) {
      int index = ctx->sampleCursor / 2 - 1;
      ctx->sampleCats[index] = 0;
      ctx->sampleLabels[index] = mr_pass_label_id("metalrender world");
    }
  }
  return (jlong)(uintptr_t)ctx->render;
}

extern "C" JNIEXPORT void JNICALL MR_JNI(nCtxRestoreViewport)(JNIEnv *, jclass,
                                                              jlong handle) {
  MRContext *ctx = (MRContext *)(uintptr_t)handle;
  if (!ctx->render)
    return;
  MTLViewport vp = {
      0.0, 0.0, (double)ctx->targetWidth, (double)ctx->targetHeight, 0.0, 1.0};
  [ctx->render setViewport:vp];
  MTLScissorRect full = {0, 0, (NSUInteger)ctx->targetWidth,
                         (NSUInteger)ctx->targetHeight};
  [ctx->render setScissorRect:full];
}
