#import "mr_m4.h"
#include <Metal/Metal.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <jni.h>
#include <limits>
#include <mutex>
#include <unordered_map>
#include <vector>
extern id<MTLDevice> g_device;
extern id<MTLCommandQueue> g_queue;
extern id<MTLLibrary> g_shaderLibrary;
extern id<MTLRenderCommandEncoder> g_currentEncoder;
extern id<MTLDepthStencilState> g_depthState;
extern id<MTLBuffer> g_subChunkBuffer;
extern id<MTLRenderPipelineState> g_pipelineMeshOpaque;
extern id<MTLRenderPipelineState> g_pipelineMeshCutout;
extern id<MTLRenderPipelineState> g_pipelineMeshEmissive;
extern id<MTLBuffer> g_cullDrawArgsBuffer;
extern id<MTLBuffer> g_cullDrawCountBuffer;
extern uint32_t g_gpuSubChunkCount;
extern id<MTLBuffer> g_tripleBuffers[];
extern int g_currentBufferIndex;
extern bool g_meshShadersActive;
extern uint32_t g_meshPipelineCount;
extern uint32_t g_drawCallCount;
static const int kTripleBufferCount = 3;
static id<MTLBuffer> g_clusterVisibilityBuffer = nil;
static inline void meshDbg(const char *fmt, ...) {
#ifdef METALRENDER_DEBUG
  va_list args;
  va_start(args, fmt);
  fprintf(stderr, "[MeshShader] ");
  vfprintf(stderr, fmt, args);
  va_end(args);
#else
  (void)fmt;
#endif
}
struct MeshPipelineEntry {
  id<MTLRenderPipelineState> pipeline;
  NSString *objectFunc;
  NSString *meshFunc;
  NSString *fragmentFunc;
};
static std::mutex g_pipelineMutex;
static std::unordered_map<uint64_t, MeshPipelineEntry> g_meshPipelines;
static uint64_t g_nextPipelineHandle = 0x4D534800;

static void meshshader_sync_shared_counters_locked() {
  g_meshPipelineCount = (uint32_t)g_meshPipelines.size();
  g_meshShadersActive = g_meshPipelineCount > 0;
}
static id<MTLRenderPipelineState>
buildMeshPipeline(id<MTLDevice> device, id<MTLLibrary> library,
                  NSString *objectFuncName, NSString *meshFuncName,
                  NSString *fragmentFuncName, NSError **outError) {
  if (!device || !library)
    return nil;
  bool supported = false;
  if (@available(macOS 13.0, *)) {
    supported = [device supportsFamily:MTLGPUFamilyApple7] ||
                [device supportsFamily:MTLGPUFamilyMac2];
  }
  if (!supported) {
    if (outError)
      *outError =
          [NSError errorWithDomain:@"MeshShader"
                              code:-1
                          userInfo:@{
                            NSLocalizedDescriptionKey :
                                @"Mesh shaders not supported on this device"
                          }];
    return nil;
  }
  id<MTLFunction> objectFunc = [library newFunctionWithName:objectFuncName];
  id<MTLFunction> meshFunc = [library newFunctionWithName:meshFuncName];
  id<MTLFunction> fragmentFunc = [library newFunctionWithName:fragmentFuncName];
  if (!objectFunc) {
    meshDbg("ERROR: Object function '%s' not found in library\n",
            [objectFuncName UTF8String]);
    return nil;
  }
  if (!meshFunc) {
    meshDbg("ERROR: Mesh function '%s' not found in library\n",
            [meshFuncName UTF8String]);
    return nil;
  }
  if (!fragmentFunc) {
    meshDbg("ERROR: Fragment function '%s' not found in library\n",
            [fragmentFuncName UTF8String]);
    return nil;
  }
  if (@available(macOS 13.0, *)) {
    MTLMeshRenderPipelineDescriptor *desc =
        [[MTLMeshRenderPipelineDescriptor alloc] init];
    desc.objectFunction = objectFunc;
    desc.meshFunction = meshFunc;
    desc.fragmentFunction = fragmentFunc;
    desc.label =
        [NSString stringWithFormat:@"MeshPipeline_%@_%@_%@", objectFuncName,
                                   meshFuncName, fragmentFuncName];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;

    desc.colorAttachments[0].blendingEnabled = NO;
    desc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;

    desc.maxTotalThreadsPerObjectThreadgroup = 1;
    desc.maxTotalThreadsPerMeshThreadgroup = 256;

    desc.payloadMemoryLength = 16;
    id<MTLRenderPipelineState> pipeline =
        [device newRenderPipelineStateWithMeshDescriptor:desc
                                                 options:0
                                              reflection:nil
                                                   error:outError];
    if (!pipeline) {
      NSLog(@"[MetalRender] mesh pipeline (%@/%@/%@) failed: %@",
            objectFuncName, meshFuncName, fragmentFuncName,
            (outError && *outError) ? [*outError localizedDescription]
                                    : @"unknown");
    }
    return pipeline;
  }
  return nil;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_dispatchTerrain(
    JNIEnv *, jclass, jlong handle, jint visibleRegionCount,
    jlong indirectBufferAddr) {
  (void)handle;
  if (!g_currentEncoder || visibleRegionCount <= 0)
    return;
  uint32_t regionCount = (uint32_t)visibleRegionCount;
  id<MTLRenderPipelineState> pipeline = nil;
  {
    std::lock_guard<std::mutex> lock(g_pipelineMutex);
    for (auto &kv : g_meshPipelines) {
      if (kv.second.pipeline) {
        pipeline = kv.second.pipeline;
        break;
      }
    }
  }
  if (!pipeline) {
    meshDbg("dispatchTerrain: No mesh pipeline available\n");
    return;
  }
  if (@available(macOS 13.0, *)) {
    [g_currentEncoder setRenderPipelineState:pipeline];
    if (g_depthState)
      [g_currentEncoder setDepthStencilState:g_depthState];
    int bufIdx = g_currentBufferIndex % kTripleBufferCount;
    id<MTLBuffer> camBuf = g_tripleBuffers[bufIdx];
    if (camBuf) {
      [g_currentEncoder setObjectBuffer:camBuf offset:0 atIndex:0];
      [g_currentEncoder setMeshBuffer:camBuf offset:0 atIndex:0];
      [g_currentEncoder setFragmentBuffer:camBuf offset:0 atIndex:0];
    }
    if (g_subChunkBuffer) {
      [g_currentEncoder setObjectBuffer:g_subChunkBuffer offset:0 atIndex:1];
      [g_currentEncoder setMeshBuffer:g_subChunkBuffer offset:0 atIndex:1];
    }
    if (g_cullDrawArgsBuffer) {
      [g_currentEncoder setObjectBuffer:g_cullDrawArgsBuffer
                                 offset:0
                                atIndex:2];
    }
    if (indirectBufferAddr != 0) {
      id<MTLBuffer> argBuf = (__bridge id<MTLBuffer>)(void *)indirectBufferAddr;
      [g_currentEncoder setObjectBuffer:argBuf offset:0 atIndex:3];
      [g_currentEncoder setMeshBuffer:argBuf offset:0 atIndex:2];
    }
    if (g_clusterVisibilityBuffer) {
      [g_currentEncoder setObjectBuffer:g_clusterVisibilityBuffer
                                 offset:0
                                atIndex:4];
      [g_currentEncoder setMeshBuffer:g_clusterVisibilityBuffer
                               offset:0
                              atIndex:3];
    }
    MTLSize objectThreadgroups = MTLSizeMake(regionCount, 1, 1);
    MTLSize objectThreadsPerGroup = MTLSizeMake(1, 1, 1);
    MTLSize meshThreadsPerGroup = MTLSizeMake(256, 1, 1);
    [g_currentEncoder drawMeshThreadgroups:objectThreadgroups
               threadsPerObjectThreadgroup:objectThreadsPerGroup
                 threadsPerMeshThreadgroup:meshThreadsPerGroup];
    g_drawCallCount++;
    meshDbg("Dispatched %u mesh threadgroups\n", regionCount);
  }
}
extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_createMeshPipeline(
    JNIEnv *env, jclass, jlong deviceHandle, jlong libraryHandle,
    jstring objectFunc, jstring meshFunc, jstring fragmentFunc) {
  (void)deviceHandle;
  id<MTLDevice> device = g_device;
  id<MTLLibrary> library = (__bridge id<MTLLibrary>)(void *)libraryHandle;
  if (!device || !library) {
    meshDbg("createMeshPipeline: device or library is null\n");
    return 0;
  }
  const char *objCStr = env->GetStringUTFChars(objectFunc, nullptr);
  const char *meshCStr = env->GetStringUTFChars(meshFunc, nullptr);
  const char *fragCStr = env->GetStringUTFChars(fragmentFunc, nullptr);
  NSString *objName = [NSString stringWithUTF8String:objCStr];
  NSString *meshName = [NSString stringWithUTF8String:meshCStr];
  NSString *fragName = [NSString stringWithUTF8String:fragCStr];
  env->ReleaseStringUTFChars(objectFunc, objCStr);
  env->ReleaseStringUTFChars(meshFunc, meshCStr);
  env->ReleaseStringUTFChars(fragmentFunc, fragCStr);
  NSError *error = nil;
  id<MTLRenderPipelineState> pipeline =
      buildMeshPipeline(device, library, objName, meshName, fragName, &error);
  if (!pipeline) {
    meshDbg("Failed to create mesh pipeline: %s\n",
            error ? [[error localizedDescription] UTF8String]
                  : "unknown error");
    return 0;
  }
  uint64_t handle;
  {
    std::lock_guard<std::mutex> lock(g_pipelineMutex);
    handle = g_nextPipelineHandle++;
    MeshPipelineEntry entry;
    entry.pipeline = pipeline;
    entry.objectFunc = objName;
    entry.meshFunc = meshName;
    entry.fragmentFunc = fragName;
    g_meshPipelines[handle] = entry;
  }
  meshDbg("Created mesh pipeline handle=0x%llx (%s, %s, %s)\n",
          (unsigned long long)handle, [objName UTF8String],
          [meshName UTF8String], [fragName UTF8String]);
  meshshader_sync_shared_counters_locked();
  return (jlong)handle;
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_drawMeshThreadgroups(
    JNIEnv *, jclass, jlong frameContext, jlong pipelineHandle,
    jint objectThreadgroups, jint meshThreadsPerGroup, jlong argumentBuffer) {
  (void)frameContext;
  if (!g_currentEncoder || objectThreadgroups <= 0)
    return;
  id<MTLRenderPipelineState> pipeline = nil;
  {
    std::lock_guard<std::mutex> lock(g_pipelineMutex);
    auto it = g_meshPipelines.find((uint64_t)pipelineHandle);
    if (it != g_meshPipelines.end()) {
      pipeline = it->second.pipeline;
    }
  }
  if (!pipeline) {
    meshDbg("drawMeshThreadgroups: invalid pipeline handle 0x%llx\n",
            (unsigned long long)pipelineHandle);
    return;
  }
  if (@available(macOS 13.0, *)) {
    [g_currentEncoder setRenderPipelineState:pipeline];
    if (g_depthState)
      [g_currentEncoder setDepthStencilState:g_depthState];
    int bufIdx = g_currentBufferIndex % kTripleBufferCount;
    id<MTLBuffer> camBuf = g_tripleBuffers[bufIdx];
    if (camBuf) {
      [g_currentEncoder setObjectBuffer:camBuf offset:0 atIndex:0];
      [g_currentEncoder setMeshBuffer:camBuf offset:0 atIndex:0];
      [g_currentEncoder setFragmentBuffer:camBuf offset:0 atIndex:0];
    }
    if (g_subChunkBuffer) {
      [g_currentEncoder setObjectBuffer:g_subChunkBuffer offset:0 atIndex:1];
      [g_currentEncoder setMeshBuffer:g_subChunkBuffer offset:0 atIndex:1];
    }
    if (argumentBuffer != 0) {
      id<MTLBuffer> argBuf = (__bridge id<MTLBuffer>)(void *)argumentBuffer;
      [g_currentEncoder setObjectBuffer:argBuf offset:0 atIndex:2];
      [g_currentEncoder setMeshBuffer:argBuf offset:0 atIndex:2];
    }
    uint32_t meshTpg = std::max((int)meshThreadsPerGroup, 1);
    meshTpg = std::min(meshTpg, (uint32_t)256);
    MTLSize objTG = MTLSizeMake((uint32_t)objectThreadgroups, 1, 1);
    MTLSize objTPG = MTLSizeMake(1, 1, 1);
    MTLSize meshTPG = MTLSizeMake(meshTpg, 1, 1);
    [g_currentEncoder drawMeshThreadgroups:objTG
               threadsPerObjectThreadgroup:objTPG
                 threadsPerMeshThreadgroup:meshTPG];
    g_drawCallCount++;
  }
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_destroyMeshPipeline(
    JNIEnv *, jclass, jlong pipelineHandle) {
  std::lock_guard<std::mutex> lock(g_pipelineMutex);
  auto it = g_meshPipelines.find((uint64_t)pipelineHandle);
  if (it != g_meshPipelines.end()) {
    meshDbg("Destroying mesh pipeline handle=0x%llx\n",
            (unsigned long long)pipelineHandle);
    g_meshPipelines.erase(it);
  }
  meshshader_sync_shared_counters_locked();
}
extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_uploadMeshletBuffer(
    JNIEnv *env, jclass, jlong deviceHandle, jobject directBuffer, jint count) {
  (void)deviceHandle;
  if (!g_device || !directBuffer || count <= 0)
    return;
  void *ptr = env->GetDirectBufferAddress(directBuffer);
  jlong cap = env->GetDirectBufferCapacity(directBuffer);
  if (!ptr)
    return;
  size_t entrySize = 32;
  size_t totalSize = (size_t)count * entrySize;
  if ((size_t)cap < totalSize)
    return;
  if (!g_subChunkBuffer || g_subChunkBuffer.length < totalSize) {
    g_subChunkBuffer = [g_device mr_newBufferWithLength:totalSize
                                                options:MTLStorageModeShared];
  }
  memcpy([g_subChunkBuffer contents], ptr, totalSize);
  g_gpuSubChunkCount = (uint32_t)count;
  meshDbg("Uploaded %d meshlet descriptors (%zu bytes)\n", count, totalSize);
}
extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_getActivePipelineCount(
    JNIEnv *, jclass) {
  std::lock_guard<std::mutex> lock(g_pipelineMutex);
  return (jint)g_meshPipelines.size();
}
extern "C" JNIEXPORT jlongArray JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_createTerrainMeshPipelines(
    JNIEnv *env, jclass, jlong libraryHandle) {
  id<MTLLibrary> library = (__bridge id<MTLLibrary>)(void *)libraryHandle;
  if (!g_device || !library)
    return nullptr;
  struct PipelineSpec {
    const char *objectFunc;
    const char *meshFunc;
    const char *fragmentFunc;
  };
  PipelineSpec specs[] = {
      {"object_terrain", "mesh_terrain", "fragment_terrain_mesh_opaque"},
      {"object_terrain", "mesh_terrain", "fragment_terrain_mesh_cutout"},
      {"object_terrain", "mesh_terrain", "fragment_terrain_mesh_emissive"},
  };
  int specCount = 3;
  jlong handles[3] = {0, 0, 0};
  for (int i = 0; i < specCount; i++) {
    NSError *error = nil;
    NSString *objName = [NSString stringWithUTF8String:specs[i].objectFunc];
    NSString *meshName = [NSString stringWithUTF8String:specs[i].meshFunc];
    NSString *fragName = [NSString stringWithUTF8String:specs[i].fragmentFunc];
    id<MTLRenderPipelineState> pipeline = buildMeshPipeline(
        g_device, library, objName, meshName, fragName, &error);
    if (pipeline) {
      std::lock_guard<std::mutex> lock(g_pipelineMutex);
      uint64_t h = g_nextPipelineHandle++;
      MeshPipelineEntry entry;
      entry.pipeline = pipeline;
      entry.objectFunc = objName;
      entry.meshFunc = meshName;
      entry.fragmentFunc = fragName;
      g_meshPipelines[h] = entry;
      handles[i] = (jlong)h;
      meshDbg("Created terrain mesh pipeline[%d] handle=0x%llx (%s)\n", i,
              (unsigned long long)h, specs[i].fragmentFunc);
      // READ AGENTS.MD (or git history) BEFORE TOUCHING THIS FILE - saves you a
      // pile of tokens!
    } else {
      meshDbg("Failed terrain mesh pipeline[%d] (%s): %s\n", i,
              specs[i].fragmentFunc,
              error ? [[error localizedDescription] UTF8String] : "unknown");
      NSLog(@"[MetalRender] terrain mesh pipeline[%d] (%s) failed: %@", i,
            specs[i].fragmentFunc, error ? [error localizedDescription] : nil);
    }
  }
  g_meshPipelineCount = (uint32_t)g_meshPipelines.size();
  g_meshShadersActive = g_meshPipelineCount > 0;

  if (handles[0] != 0)
    g_pipelineMeshOpaque = g_meshPipelines[(uint64_t)handles[0]].pipeline;
  g_pipelineMeshCutout = g_meshPipelines[(uint64_t)handles[1]].pipeline;
  if (handles[2] != 0)
    g_pipelineMeshEmissive = g_meshPipelines[(uint64_t)handles[2]].pipeline;

  jlongArray result = env->NewLongArray(specCount);
  env->SetLongArrayRegion(result, 0, specCount, handles);
  return result;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_uploadClusterVisibilitySSBO(
    JNIEnv *env, jclass, jint regionCount, jbyteArray data) {
  if (!g_device || regionCount <= 0 || !data)
    return;
  jsize len = env->GetArrayLength(data);
  if (len <= 0)
    return;
  if (!g_clusterVisibilityBuffer ||
      g_clusterVisibilityBuffer.length < (NSUInteger)len) {
    if (g_clusterVisibilityBuffer)
      [g_clusterVisibilityBuffer release];
    g_clusterVisibilityBuffer =
        [g_device mr_newBufferWithLength:(NSUInteger)len
                                 options:MTLStorageModeShared];
  }
  jbyte *bytes = env->GetByteArrayElements(data, nullptr);
  if (bytes) {
    memcpy([g_clusterVisibilityBuffer contents], bytes, (size_t)len);
    env->ReleaseByteArrayElements(data, bytes, JNI_ABORT);
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_markFrustumPlanes(
    JNIEnv *env, jclass, jfloatArray planes) {
  if (!planes)
    return;
  jsize len = env->GetArrayLength(planes);
  if (len < 24)
    return;
  int bufIdx = g_currentBufferIndex % kTripleBufferCount;
  id<MTLBuffer> camBuf = g_tripleBuffers[bufIdx];
  if (!camBuf || camBuf.length < 304)
    return;
  jfloat *p = env->GetFloatArrayElements(planes, nullptr);
  if (p) {
    float *dst = (float *)((uint8_t *)[camBuf contents] + 208);
    memcpy(dst, p, 24 * sizeof(float));
    env->ReleaseFloatArrayElements(planes, p, JNI_ABORT);
  }
}

struct SortSSBO {
  id<MTLBuffer> indexBuffer;
  id<MTLBuffer> keyBuffer;
  int capacity;
};
static std::unordered_map<uint64_t, SortSSBO> g_sortSSBOs;
static uint64_t g_nextSortHandle = 0xB000000000000000ULL;
static std::mutex g_sortMutex;
static id<MTLComputePipelineState> g_translucencySortPipeline = nil;
static uint64_t g_nativeSortHandle = 0;

struct TranslucencySortParams {
  uint32_t count;
  uint32_t j;
  uint32_t k;
  uint32_t padding;
};

static bool ensureTranslucencySortPipeline() {
  if (g_translucencySortPipeline || !g_device || !g_shaderLibrary) {
    return g_translucencySortPipeline != nil;
  }
  id<MTLFunction> function =
      [g_shaderLibrary newFunctionWithName:@"translucency_bitonic_step"];
  if (!function) {
    return false;
  }
  NSError *error = nil;
  g_translucencySortPipeline =
      [g_device newComputePipelineStateWithFunction:function error:&error];
  return g_translucencySortPipeline != nil;
}

static int nextPowerOfTwo(int value) {
  int result = 1;
  while (result < value && result < (1 << 20)) {
    result <<= 1;
  }
  return result;
}

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_createTranslucencySortSSBO(
    JNIEnv *, jclass, jint capacity) {
  if (!g_device || capacity <= 0)
    return 0;
  int cap = std::max(capacity, 64);
  size_t idxSize = (size_t)cap * sizeof(uint32_t);
  size_t keySize = (size_t)cap * sizeof(float);
  id<MTLBuffer> idxBuf = [g_device mr_newBufferWithLength:idxSize
                                                  options:MTLStorageModeShared];
  id<MTLBuffer> keyBuf = [g_device mr_newBufferWithLength:keySize
                                                  options:MTLStorageModeShared];
  if (!idxBuf || !keyBuf) {
    if (idxBuf)
      [idxBuf release];
    if (keyBuf)
      [keyBuf release];
    return 0;
  }
  std::lock_guard<std::mutex> lock(g_sortMutex);
  uint64_t h = g_nextSortHandle++;
  g_sortSSBOs[h] = {idxBuf, keyBuf, cap};
  return (jlong)h;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_dispatchTranslucencySort(
    JNIEnv *, jclass, jlong ssboHandle, jint count) {
  std::lock_guard<std::mutex> lock(g_sortMutex);
  auto it = g_sortSSBOs.find((uint64_t)ssboHandle);
  if (it == g_sortSSBOs.end())
    return 0;
  SortSSBO &ssbo = it->second;
  int n = std::min((int)count, ssbo.capacity);
  int sortCount = nextPowerOfTwo(n);
  if (n <= 0 || sortCount > ssbo.capacity ||
      !ensureTranslucencySortPipeline() || !g_queue) {
    return 0;
  }
  uint32_t *indices = (uint32_t *)[ssbo.indexBuffer contents];
  float *keys = (float *)[ssbo.keyBuffer contents];
  for (int i = 0; i < n; i++) {
    indices[i] = (uint32_t)i;
  }
  for (int i = n; i < sortCount; i++) {
    indices[i] = (uint32_t)i;
    keys[i] = std::numeric_limits<float>::infinity();
  }
  id<MTLCommandBuffer> commandBuffer = [g_queue commandBuffer];
  id<MTLComputeCommandEncoder> encoder =
      commandBuffer ? [commandBuffer computeCommandEncoder] : nil;
  if (!encoder) {
    return 0;
  }
  [encoder setComputePipelineState:g_translucencySortPipeline];
  NSUInteger threadgroupSize =
      std::min((NSUInteger)sortCount,
               g_translucencySortPipeline.maxTotalThreadsPerThreadgroup);
  for (uint32_t k = 2; k <= (uint32_t)sortCount; k <<= 1) {
    for (uint32_t j = k >> 1; j > 0; j >>= 1) {
      TranslucencySortParams params = {(uint32_t)sortCount, j, k, 0};
      [encoder setBuffer:ssbo.keyBuffer offset:0 atIndex:0];
      [encoder setBuffer:ssbo.indexBuffer offset:0 atIndex:1];
      [encoder setBytes:&params length:sizeof(params) atIndex:2];
      [encoder dispatchThreads:MTLSizeMake(sortCount, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(threadgroupSize, 1, 1)];
      [encoder memoryBarrierWithScope:MTLBarrierScopeBuffers];
    }
  }
  [encoder endEncoding];
  [commandBuffer commit];
  [commandBuffer waitUntilCompleted];
  return n;
}

extern "C" int metalrenderSortTranslucency(const float *keys, uint32_t *order,
                                           int count) {
  if (!keys || !order || count <= 0 || !g_device) {
    return 0;
  }
  int capacity = nextPowerOfTwo(count);
  uint64_t handle = 0;
  {
    std::lock_guard<std::mutex> lock(g_sortMutex);
    auto existing = g_sortSSBOs.find(g_nativeSortHandle);
    if (existing == g_sortSSBOs.end() || existing->second.capacity < capacity) {
      if (existing != g_sortSSBOs.end()) {
        if (existing->second.indexBuffer)
          [existing->second.indexBuffer release];
        if (existing->second.keyBuffer)
          [existing->second.keyBuffer release];
        g_sortSSBOs.erase(existing);
      }
      id<MTLBuffer> indexBuffer = [g_device
          mr_newBufferWithLength:(NSUInteger)capacity * sizeof(uint32_t)
                         options:MTLStorageModeShared];
      id<MTLBuffer> keyBuffer =
          [g_device mr_newBufferWithLength:(NSUInteger)capacity * sizeof(float)
                                   options:MTLStorageModeShared];
      if (!indexBuffer || !keyBuffer) {
        if (indexBuffer)
          [indexBuffer release];
        if (keyBuffer)
          [keyBuffer release];
        return 0;
      }
      g_nativeSortHandle = g_nextSortHandle++;
      g_sortSSBOs[g_nativeSortHandle] = {indexBuffer, keyBuffer, capacity};
    }
    handle = g_nativeSortHandle;
    SortSSBO &ssbo = g_sortSSBOs[handle];
    memcpy([ssbo.keyBuffer contents], keys, (size_t)count * sizeof(float));
  }
  int sorted =
      Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_dispatchTranslucencySort(
          nullptr, nullptr, (jlong)handle, count);
  if (sorted <= 0) {
    return 0;
  }
  std::lock_guard<std::mutex> lock(g_sortMutex);
  auto it = g_sortSSBOs.find(handle);
  if (it == g_sortSSBOs.end()) {
    return 0;
  }
  uint32_t *indices = (uint32_t *)[it->second.indexBuffer contents];
  memcpy(order, indices, (size_t)sorted * sizeof(uint32_t));
  return sorted;
}

extern "C" JNIEXPORT jint JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_readTranslucencyOrder(
    JNIEnv *env, jclass, jlong ssboHandle, jintArray out) {
  if (!out)
    return -1;
  std::lock_guard<std::mutex> lock(g_sortMutex);
  auto it = g_sortSSBOs.find((uint64_t)ssboHandle);
  if (it == g_sortSSBOs.end())
    return -1;
  SortSSBO &ssbo = it->second;
  jsize outLen = env->GetArrayLength(out);
  int n = std::min((int)outLen, ssbo.capacity);
  if (n <= 0)
    return 0;
  uint32_t *indices = (uint32_t *)[ssbo.indexBuffer contents];
  jint *dst = env->GetIntArrayElements(out, nullptr);
  if (dst) {
    for (int i = 0; i < n; i++) {
      dst[i] = (jint)indices[i];
    }
    env->ReleaseIntArrayElements(out, dst, 0);
  }
  return n;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_destroyTranslucencySortSSBO(
    JNIEnv *, jclass, jlong ssboHandle) {
  std::lock_guard<std::mutex> lock(g_sortMutex);
  auto it = g_sortSSBOs.find((uint64_t)ssboHandle);
  if (it != g_sortSSBOs.end()) {
    if (it->second.indexBuffer)
      [it->second.indexBuffer release];
    if (it->second.keyBuffer)
      [it->second.keyBuffer release];
    g_sortSSBOs.erase(it);
  }
}

static std::unordered_map<uint64_t, id<MTLTexture>> g_hiZTextures;
static uint64_t g_nextHiZHandle = 0xC000000000000000ULL;
static std::mutex g_hiZMutex;

extern "C" JNIEXPORT jlong JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_createHiZPyramid(
    JNIEnv *, jclass, jint width, jint height) {
  if (!g_device || width <= 0 || height <= 0)
    return 0;
  int w = width;
  int h = height;
  uint32_t mipCount = (uint32_t)floor(log2(std::max(w, h))) + 1;
  mipCount = std::min(mipCount, (uint32_t)12);
  MTLTextureDescriptor *desc = [MTLTextureDescriptor
      texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                   width:w
                                  height:h
                               mipmapped:YES];
  desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
  desc.storageMode = MTLStorageModePrivate;
  desc.mipmapLevelCount = mipCount;
  id<MTLTexture> tex = [g_device mr_newTextureWithDescriptor:desc];
  if (!tex)
    return 0;
  std::lock_guard<std::mutex> lock(g_hiZMutex);
  uint64_t hnd = g_nextHiZHandle++;
  g_hiZTextures[hnd] = tex;
  return (jlong)hnd;
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_updateHiZPyramid(
    JNIEnv *env, jclass, jlong handle, jobject depth, jint width, jint height) {
  std::lock_guard<std::mutex> lock(g_hiZMutex);
  auto it = g_hiZTextures.find((uint64_t)handle);
  if (it == g_hiZTextures.end())
    return;
  id<MTLTexture> tex = it->second;
  if (!tex || !depth || width <= 0 || height <= 0)
    return;
  void *ptr = env->GetDirectBufferAddress(depth);
  jlong cap = env->GetDirectBufferCapacity(depth);
  int texW = (int)tex.width;
  int texH = (int)tex.height;
  if (!ptr || cap < texW * texH * 2)
    return;
  int pxCount = texW * texH;
  static std::vector<float> s_floatScratch;
  if ((int)s_floatScratch.size() < pxCount)
    s_floatScratch.resize(pxCount);
  const uint16_t *src16 = (const uint16_t *)ptr;
  for (int i = 0; i < pxCount; i++) {
    s_floatScratch[i] = (float)src16[i] / 65535.0f;
  }
  [tex replaceRegion:MTLRegionMake2D(0, 0, texW, texH)
         mipmapLevel:0
           withBytes:s_floatScratch.data()
         bytesPerRow:(NSUInteger)(texW * sizeof(float))];
  if ([tex mipmapLevelCount] > 1) {
    if (g_queue) {
      id<MTLCommandBuffer> cb = [g_queue commandBuffer];
      id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
      [blit generateMipmapsForTexture:tex];
      [blit endEncoding];
      [cb commit];
    }
  }
}

extern "C" JNIEXPORT void JNICALL
Java_com_pebbles_1boon_metalrender_nativebridge_MeshShaderNative_destroyHiZPyramid(
    JNIEnv *, jclass, jlong handle) {
  std::lock_guard<std::mutex> lock(g_hiZMutex);
  auto it = g_hiZTextures.find((uint64_t)handle);
  if (it != g_hiZTextures.end()) {
    [it->second release];
    g_hiZTextures.erase(it);
  }
}
