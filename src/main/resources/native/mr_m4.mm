#import "mr_m4.h"
#include <algorithm>
#include <mutex>
#include <string>
#include <vector>

#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wincomplete-implementation"

static const NSUInteger kRingBytes = 64u << 20;

static std::mutex g_resMutex;
static id<MTLResidencySet> g_resSet = nil;
static bool g_resDirty = false;
static std::vector<id> g_tracked;
static std::vector<std::pair<id, uint64_t>> g_retiring;
static MRQueue *g_queue4 = nil;
static id<MTLBuffer> g_ring = nil;
static NSUInteger g_ringOffset = 0;
static uint64_t g_sweepCounter = 0;

static void mr_res_ensure_set(id<MTLDevice> device) {
  if (g_resSet || !device)
    return;
  MTLResidencySetDescriptor *desc = [[MTLResidencySetDescriptor alloc] init];
  desc.label = @"metalrender residency";
  desc.initialCapacity = 8192;
  NSError *error = nil;
  g_resSet = [device newResidencySetWithDescriptor:desc error:&error];
  [desc release];
  if (g_queue4 && g_resSet)
    [g_queue4.q4 addResidencySet:g_resSet];
}

void mr_m4_track(id<MTLAllocation> allocation) {
  if (!allocation)
    return;
  std::lock_guard<std::mutex> lock(g_resMutex);
  if (!g_resSet) {
    id<MTLDevice> dev = nil;
    if ([(id)allocation respondsToSelector:@selector(device)])
      dev = [(id)allocation device];
    mr_res_ensure_set(dev);
  }
  if (!g_resSet)
    return;
  [g_resSet addAllocation:allocation];
  g_tracked.push_back((id)allocation);
  g_resDirty = true;
}

static void mr_res_flush(uint64_t commitValue, uint64_t signaled) {
  std::lock_guard<std::mutex> lock(g_resMutex);
  if (!g_resSet)
    return;
  if ((++g_sweepCounter & 31u) == 0u) {
    for (size_t i = 0; i < g_retiring.size();) {
      if (signaled >= g_retiring[i].second) {
        [g_resSet removeAllocation:(id<MTLAllocation>)g_retiring[i].first];
        g_retiring[i] = g_retiring.back();
        g_retiring.pop_back();
        g_resDirty = true;
      } else {
        i++;
      }
    }
    static size_t cursor = 0;
    size_t budget = 4096;
    size_t i = g_tracked.empty() ? 0 : cursor % g_tracked.size();
    while (budget-- && i < g_tracked.size()) {
      id obj = g_tracked[i];
      if (CFGetRetainCount((CFTypeRef)obj) <= 1) {
        g_retiring.push_back({obj, commitValue + 1});
        g_tracked[i] = g_tracked.back();
        g_tracked.pop_back();
      } else {
        i++;
      }
    }
    cursor = i;
  }
  if (g_resDirty) {
    [g_resSet commit];
    g_resDirty = false;
  }
}

MTLGPUAddress mr_m4_ring_bytes(const void *bytes, NSUInteger length) {
  std::lock_guard<std::mutex> lock(g_resMutex);
  if (!g_ring) {
    id<MTLDevice> dev =
        g_queue4 ? g_queue4.device : MTLCreateSystemDefaultDevice();
    g_ring = [dev newBufferWithLength:kRingBytes
                              options:MTLResourceStorageModeShared];
    g_ring.label = @"metalrender bytes ring";
    mr_res_ensure_set(dev);
    if (g_resSet) {
      [g_resSet addAllocation:g_ring];
      g_resDirty = true;
    }
  }
  NSUInteger aligned = (length + 255u) & ~(NSUInteger)255u;
  if (g_ringOffset + aligned > kRingBytes)
    g_ringOffset = 0;
  NSUInteger at = g_ringOffset;
  g_ringOffset += aligned;
  memcpy((uint8_t *)g_ring.contents + at, bytes, length);
  return g_ring.gpuAddress + at;
}

@implementation NSObject (MRResidency)
- (id<MTLBuffer>)mr_newBufferWithLength:(NSUInteger)length
                                options:(MTLResourceOptions)options {
  id<MTLBuffer> b = [(id<MTLDevice>)self newBufferWithLength:length
                                                     options:options];
  if (b)
    mr_m4_track(b);
  return b;
}
- (id<MTLBuffer>)mr_newBufferWithBytes:(const void *)bytes
                                length:(NSUInteger)length
                               options:(MTLResourceOptions)options {
  id<MTLBuffer> b = [(id<MTLDevice>)self newBufferWithBytes:bytes
                                                     length:length
                                                    options:options];
  if (b)
    mr_m4_track(b);
  return b;
}
- (id<MTLTexture>)mr_newTextureWithDescriptor:
    (MTLTextureDescriptor *)descriptor {
  id<MTLTexture> t = [(id<MTLDevice>)self newTextureWithDescriptor:descriptor];
  if (t && descriptor.storageMode != MTLStorageModeMemoryless)
    mr_m4_track(t);
  return t;
}
- (id<MTLTexture>)mr_newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                    iosurface:(IOSurfaceRef)iosurface
                                        plane:(NSUInteger)plane {
  id<MTLTexture> t = [(id<MTLDevice>)self newTextureWithDescriptor:descriptor
                                                         iosurface:iosurface
                                                             plane:plane];
  if (t)
    mr_m4_track(t);
  return t;
}
- (id<MTLIndirectCommandBuffer>)
    mr_newIndirectCommandBufferWithDescriptor:
        (MTLIndirectCommandBufferDescriptor *)descriptor
                              maxCommandCount:(NSUInteger)maxCount
                                      options:(MTLResourceOptions)options {
  id<MTLIndirectCommandBuffer> icb =
      [(id<MTLDevice>)self newIndirectCommandBufferWithDescriptor:descriptor
                                                  maxCommandCount:maxCount
                                                          options:options];
  if (icb)
    mr_m4_track(icb);
  return icb;
}
- (id<MTLSamplerState>)mr_newSamplerStateWithDescriptor:
    (MTLSamplerDescriptor *)descriptor {
  descriptor.supportArgumentBuffers = YES;
  return [(id<MTLDevice>)self newSamplerStateWithDescriptor:descriptor];
}
@end

enum {
  kTblVertex = 0,
  kTblFragment = 1,
  kTblObject = 2,
  kTblMesh = 3,
  kTblCompute = 4,
  kTblCount = 5
};

@implementation MRQueue {
  id<MTLDevice> _device;
  id<MTL4CommandQueue> _q4;
  id<MTLSharedEvent> _done;
  std::mutex _mutex;
  std::mutex _layerMutex;
  std::vector<void *> _layers;
  uint64_t _next;
  NSMutableArray *_allocs;
  std::vector<uint64_t> _allocDone;
  id<MTL4ArgumentTable> _tables[kTblCount];
}

- (instancetype)initWithDevice:(id<MTLDevice>)device {
  if ((self = [super init])) {
    _device = [device retain];
    MTL4CommandQueueDescriptor *qd = [[MTL4CommandQueueDescriptor alloc] init];
    qd.label = @"metalrender";
    _q4 = [device newMTL4CommandQueueWithDescriptor:qd error:nil];
    [qd release];
    if (!_q4) {
      [self release];
      return nil;
    }
    _done = [device newSharedEvent];
    _allocs = [[NSMutableArray alloc] init];
    NSUInteger bufferBinds[kTblCount] = {31, 31, 31, 31, 31};
    NSUInteger textureBinds[kTblCount] = {64, 128, 16, 16, 128};
    NSUInteger samplerBinds[kTblCount] = {16, 16, 16, 16, 16};
    for (int i = 0; i < kTblCount; i++) {
      MTL4ArgumentTableDescriptor *td =
          [[MTL4ArgumentTableDescriptor alloc] init];
      td.maxBufferBindCount = bufferBinds[i];
      td.maxTextureBindCount = textureBinds[i];
      td.maxSamplerStateBindCount = samplerBinds[i];
      td.initializeBindings = YES;
      _tables[i] = [device newArgumentTableWithDescriptor:td error:nil];
      [td release];
    }
    {
      std::lock_guard<std::mutex> lock(g_resMutex);
      g_queue4 = self;
      mr_res_ensure_set(device);
      if (g_resSet)
        [_q4 addResidencySet:g_resSet];
    }
  }
  return self;
}

- (id<MTLDevice>)device {
  return _device;
}
- (id<MTL4CommandQueue>)q4 {
  return _q4;
}
- (id<MTLSharedEvent>)doneEvent {
  return _done;
}
- (id<MTL4ArgumentTable>)tableFor:(int)kind {
  return _tables[kind];
}
- (NSString *)label {
  return @"metalrender";
}
- (void)setLabel:(NSString *)label {
}

- (id<MTLCommandBuffer>)commandBuffer {
  return [[[MRCmdBuf alloc] initWithQueue:self] autorelease];
}
- (id<MTLCommandBuffer>)commandBufferWithDescriptor:
    (MTLCommandBufferDescriptor *)descriptor {
  return [self commandBuffer];
}
- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences {
  return [self commandBuffer];
}
- (void)insertDebugCaptureBoundary {
}

- (id<MTL4CommandAllocator>)acquireAllocator:(NSUInteger *)slot {
  std::lock_guard<std::mutex> lock(_mutex);
  uint64_t signaled = _done.signaledValue;
  for (NSUInteger i = 0; i < _allocs.count; i++) {
    if (_allocDone[i] != UINT64_MAX && signaled >= _allocDone[i]) {
      id<MTL4CommandAllocator> a = _allocs[i];
      [a reset];
      _allocDone[i] = UINT64_MAX;
      *slot = i;
      return a;
    }
  }
  id<MTL4CommandAllocator> a = [_device newCommandAllocator];
  [_allocs addObject:a];
  [a release];
  _allocDone.push_back(UINT64_MAX);
  *slot = _allocs.count - 1;
  return a;
}

- (void)releaseAllocatorSlot:(NSUInteger)slot doneValue:(uint64_t)value {
  _allocDone[slot] = value;
}

- (void)attachLayer:(CAMetalLayer *)layer {
  std::lock_guard<std::mutex> lock(_layerMutex);
  if (!layer ||
      std::find(_layers.begin(), _layers.end(), (void *)layer) != _layers.end())
    return;
  _layers.push_back((void *)layer);
  if (layer.residencySet)
    [_q4 addResidencySet:layer.residencySet];
}

- (void)submit:(MRCmdBuf *)cb {
  std::lock_guard<std::mutex> lock(_mutex);
  uint64_t v = ++_next;
  cb.doneValue = v;
  mr_res_flush(v, _done.signaledValue);
  for (NSArray *w in cb.waits)
    [_q4 waitForEvent:w[0] value:[w[1] unsignedLongLongValue]];
  id<MTLDrawable> drawable = cb.drawable;
  if (drawable)
    [_q4 waitForDrawable:drawable];
  MTL4CommitOptions *opts = [[MTL4CommitOptions alloc] init];
  [cb retain];
  [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
    [cb setTimes:fb.GPUStartTime end:fb.GPUEndTime error:fb.error];
    if (fb.error)
      NSLog(@"metalrender: command buffer error %@", fb.error);
    for (void (^block)(id<MTLCommandBuffer>) in cb.completed)
      block(cb);
    [cb release];
  }];
  id<MTL4CommandBuffer> list[1] = {cb.cb4};
  [_q4 commit:list count:1 options:opts];
  [opts release];
  if (drawable) {
    [_q4 signalDrawable:drawable];
    [drawable present];
  }
  for (NSArray *s in cb.signals)
    [_q4 signalEvent:s[0] value:[s[1] unsignedLongLongValue]];
  [_q4 signalEvent:_done value:v];
  [self releaseAllocatorSlot:cb.allocSlot doneValue:v];
  for (void (^block)(id<MTLCommandBuffer>) in cb.scheduled)
    block(cb);
}

- (void)dealloc {
  [_allocs release];
  [_done release];
  [_q4 release];
  [_device release];
  for (int i = 0; i < kTblCount; i++)
    [_tables[i] release];
  [super dealloc];
}
@end

id<MTLCommandQueue> mr_m4_make_queue(id<MTLDevice> device) {
  return [[MRQueue alloc] initWithDevice:device];
}

MRQueue *mr_m4_queue() { return g_queue4; }

void mr_m4_attach_layer(CAMetalLayer *layer) {
  if (g_queue4)
    [g_queue4 attachLayer:layer];
}

static MTL4RenderPassDescriptor *
mr_m4_convert_pass(MTLRenderPassDescriptor *d) {
  MTL4RenderPassDescriptor *m =
      [[[MTL4RenderPassDescriptor alloc] init] autorelease];
  for (NSUInteger i = 0; i < 8; i++) {
    MTLRenderPassColorAttachmentDescriptor *a = d.colorAttachments[i];
    if (a.texture)
      m.colorAttachments[i] = a;
  }
  if (d.depthAttachment.texture)
    m.depthAttachment = d.depthAttachment;
  if (d.stencilAttachment.texture)
    m.stencilAttachment = d.stencilAttachment;
  m.renderTargetArrayLength = d.renderTargetArrayLength;
  if (d.renderTargetWidth)
    m.renderTargetWidth = d.renderTargetWidth;
  if (d.renderTargetHeight)
    m.renderTargetHeight = d.renderTargetHeight;
  m.defaultRasterSampleCount = d.defaultRasterSampleCount;
  m.visibilityResultBuffer = d.visibilityResultBuffer;
  return m;
}

static inline void mr_set_buffer(id<MTL4ArgumentTable> t, id<MTLBuffer> b,
                                 NSUInteger offset, NSUInteger index) {
  [t setAddress:b ? b.gpuAddress + offset : 0 atIndex:index];
}

static inline void mr_set_texture(id<MTL4ArgumentTable> t, id<MTLTexture> tex,
                                  NSUInteger index) {
  MTLResourceID zero = {};
  [t setTexture:tex ? tex.gpuResourceID : zero atIndex:index];
}

static inline void mr_set_sampler(id<MTL4ArgumentTable> t,
                                  id<MTLSamplerState> s, NSUInteger index) {
  MTLResourceID zero = {};
  [t setSamplerState:s ? s.gpuResourceID : zero atIndex:index];
}

@implementation MRRenderEnc {
  id<MTL4RenderCommandEncoder> _raw;
  MRQueue *_queue;
  id<MTL4ArgumentTable> _vt, _ft, _ot, _mt;
  bool _meshBound;
  NSString *_label;
}

- (instancetype)initWithEncoder:(id<MTL4RenderCommandEncoder>)encoder
                          queue:(MRQueue *)queue {
  if ((self = [super init])) {
    _raw = [encoder retain];
    _queue = queue;
    _vt = [queue tableFor:kTblVertex];
    _ft = [queue tableFor:kTblFragment];
    _ot = [queue tableFor:kTblObject];
    _mt = [queue tableFor:kTblMesh];
    [_raw barrierAfterQueueStages:MTLStageAll
                     beforeStages:MTLStageAll
                visibilityOptions:MTL4VisibilityOptionDevice];
    [_raw setArgumentTable:_vt atStages:MTLRenderStageVertex];
    [_raw setArgumentTable:_ft atStages:MTLRenderStageFragment];
  }
  return self;
}

- (void)dealloc {
  [_raw release];
  [_label release];
  [super dealloc];
}

- (id<MTL4RenderCommandEncoder>)raw {
  return _raw;
}

- (id)forwardingTargetForSelector:(SEL)selector {
  return _raw;
}

- (BOOL)respondsToSelector:(SEL)selector {
  return [super respondsToSelector:selector] ||
         [(id)_raw respondsToSelector:selector];
}

- (NSString *)label {
  return _label;
}
- (void)setLabel:(NSString *)label {
  [_label release];
  _label = [label copy];
  if (label)
    [_raw pushDebugGroup:label];
}
- (id<MTLDevice>)device {
  return _queue.device;
}

- (void)bindMesh {
  if (!_meshBound) {
    _meshBound = true;
    [_raw setArgumentTable:_ot atStages:MTLRenderStageObject];
    [_raw setArgumentTable:_mt atStages:MTLRenderStageMesh];
  }
}

- (void)endEncoding {
  if (_label)
    [_raw popDebugGroup];
  [_raw endEncoding];
}

- (void)setVertexBuffer:(id<MTLBuffer>)buffer
                 offset:(NSUInteger)offset
                atIndex:(NSUInteger)index {
  mr_set_buffer(_vt, buffer, offset, index);
}
- (void)setFragmentBuffer:(id<MTLBuffer>)buffer
                   offset:(NSUInteger)offset
                  atIndex:(NSUInteger)index {
  mr_set_buffer(_ft, buffer, offset, index);
}
- (void)setObjectBuffer:(id<MTLBuffer>)buffer
                 offset:(NSUInteger)offset
                atIndex:(NSUInteger)index {
  [self bindMesh];
  mr_set_buffer(_ot, buffer, offset, index);
}
- (void)setMeshBuffer:(id<MTLBuffer>)buffer
               offset:(NSUInteger)offset
              atIndex:(NSUInteger)index {
  [self bindMesh];
  mr_set_buffer(_mt, buffer, offset, index);
}
- (void)setVertexBytes:(const void *)bytes
                length:(NSUInteger)length
               atIndex:(NSUInteger)index {
  [_vt setAddress:mr_m4_ring_bytes(bytes, length) atIndex:index];
}
- (void)setFragmentBytes:(const void *)bytes
                  length:(NSUInteger)length
                 atIndex:(NSUInteger)index {
  [_ft setAddress:mr_m4_ring_bytes(bytes, length) atIndex:index];
}
- (void)setObjectBytes:(const void *)bytes
                length:(NSUInteger)length
               atIndex:(NSUInteger)index {
  [self bindMesh];
  [_ot setAddress:mr_m4_ring_bytes(bytes, length) atIndex:index];
}
- (void)setMeshBytes:(const void *)bytes
              length:(NSUInteger)length
             atIndex:(NSUInteger)index {
  [self bindMesh];
  [_mt setAddress:mr_m4_ring_bytes(bytes, length) atIndex:index];
}
- (void)setVertexTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
  mr_set_texture(_vt, texture, index);
}
- (void)setFragmentTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
  mr_set_texture(_ft, texture, index);
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler
                      atIndex:(NSUInteger)index {
  mr_set_sampler(_vt, sampler, index);
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler
                        atIndex:(NSUInteger)index {
  mr_set_sampler(_ft, sampler, index);
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)type
                   indexCount:(NSUInteger)count
                    indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)buffer
            indexBufferOffset:(NSUInteger)offset {
  [_raw drawIndexedPrimitives:type
                   indexCount:count
                    indexType:indexType
                  indexBuffer:buffer.gpuAddress + offset
            indexBufferLength:buffer.length - offset];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type
                   indexCount:(NSUInteger)count
                    indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)buffer
            indexBufferOffset:(NSUInteger)offset
                instanceCount:(NSUInteger)instances {
  [_raw drawIndexedPrimitives:type
                   indexCount:count
                    indexType:indexType
                  indexBuffer:buffer.gpuAddress + offset
            indexBufferLength:buffer.length - offset
                instanceCount:instances];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type
                   indexCount:(NSUInteger)count
                    indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)buffer
            indexBufferOffset:(NSUInteger)offset
                instanceCount:(NSUInteger)instances
                   baseVertex:(NSInteger)baseVertex
                 baseInstance:(NSUInteger)baseInstance {
  [_raw drawIndexedPrimitives:type
                   indexCount:count
                    indexType:indexType
                  indexBuffer:buffer.gpuAddress + offset
            indexBufferLength:buffer.length - offset
                instanceCount:instances
                   baseVertex:baseVertex
                 baseInstance:baseInstance];
}
- (void)drawIndexedPrimitives:(MTLPrimitiveType)type
                    indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)buffer
            indexBufferOffset:(NSUInteger)offset
               indirectBuffer:(id<MTLBuffer>)indirect
         indirectBufferOffset:(NSUInteger)indirectOffset {
  [_raw drawIndexedPrimitives:type
                    indexType:indexType
                  indexBuffer:buffer.gpuAddress + offset
            indexBufferLength:buffer.length - offset
               indirectBuffer:indirect.gpuAddress + indirectOffset];
}
- (void)drawPrimitives:(MTLPrimitiveType)type
          indirectBuffer:(id<MTLBuffer>)indirect
    indirectBufferOffset:(NSUInteger)indirectOffset {
  [_raw drawPrimitives:type
        indirectBuffer:indirect.gpuAddress + indirectOffset];
}
- (void)drawMeshThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)indirect
                          indirectBufferOffset:(NSUInteger)indirectOffset
                   threadsPerObjectThreadgroup:(MTLSize)objectThreads
                     threadsPerMeshThreadgroup:(MTLSize)meshThreads {
  [_raw drawMeshThreadgroupsWithIndirectBuffer:indirect.gpuAddress +
                                               indirectOffset
                   threadsPerObjectThreadgroup:objectThreads
                     threadsPerMeshThreadgroup:meshThreads];
}

- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage {
}
- (void)useResource:(id<MTLResource>)resource
              usage:(MTLResourceUsage)usage
             stages:(MTLRenderStages)stages {
}
- (void)useResources:(const id<MTLResource> __unsafe_unretained[])resources
               count:(NSUInteger)count
               usage:(MTLResourceUsage)usage {
}
- (void)useHeap:(id<MTLHeap>)heap {
}
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope
                   afterStages:(MTLRenderStages)after
                  beforeStages:(MTLRenderStages)before {
  [_raw barrierAfterEncoderStages:MTLStageVertex | MTLStageFragment
              beforeEncoderStages:MTLStageVertex | MTLStageFragment
                visibilityOptions:MTL4VisibilityOptionDevice];
}
@end

@implementation MRComputeEnc {
  id<MTL4ComputeCommandEncoder> _raw;
  MRQueue *_queue;
  id<MTL4ArgumentTable> _table;
  bool _first;
  NSString *_label;
}

- (instancetype)initWithEncoder:(id<MTL4ComputeCommandEncoder>)encoder
                          queue:(MRQueue *)queue {
  return [self initWithEncoder:encoder queue:queue afterStages:MTLStageAll];
}

- (instancetype)initWithEncoder:(id<MTL4ComputeCommandEncoder>)encoder
                          queue:(MRQueue *)queue
                    afterStages:(MTLStages)after {
  if ((self = [super init])) {
    _raw = [encoder retain];
    _queue = queue;
    _table = [queue tableFor:kTblCompute];
    _first = true;
    [_raw barrierAfterQueueStages:after
                     beforeStages:after == MTLStageAll ? MTLStageAll
                                                       : MTLStageDispatch
                visibilityOptions:MTL4VisibilityOptionDevice];
    [_raw setArgumentTable:_table];
  }
  return self;
}

- (void)dealloc {
  [_raw release];
  [_label release];
  [super dealloc];
}

- (id<MTL4ComputeCommandEncoder>)raw {
  return _raw;
}

- (void)orderBefore {
  if (_first) {
    _first = false;
    return;
  }
  [_raw barrierAfterEncoderStages:MTLStageDispatch | MTLStageBlit
              beforeEncoderStages:MTLStageDispatch | MTLStageBlit
                visibilityOptions:MTL4VisibilityOptionDevice];
}

- (id)forwardingTargetForSelector:(SEL)selector {
  const char *name = sel_getName(selector);
  if (!strncmp(name, "dispatch", 8) || !strncmp(name, "copyFrom", 8) ||
      !strncmp(name, "fillBuffer", 10) ||
      !strncmp(name, "generateMipmaps", 15) ||
      !strncmp(name, "executeCommands", 15) ||
      !strncmp(name, "resetCommands", 13) || !strncmp(name, "optimize", 8))
    [self orderBefore];
  return _raw;
}

- (BOOL)respondsToSelector:(SEL)selector {
  return [super respondsToSelector:selector] ||
         [(id)_raw respondsToSelector:selector];
}

- (NSString *)label {
  return _label;
}
- (void)setLabel:(NSString *)label {
  [_label release];
  _label = [label copy];
  if (label)
    [_raw pushDebugGroup:label];
}
- (id<MTLDevice>)device {
  return _queue.device;
}

- (void)endEncoding {
  if (_label)
    [_raw popDebugGroup];
  [_raw endEncoding];
}

- (void)setBuffer:(id<MTLBuffer>)buffer
           offset:(NSUInteger)offset
          atIndex:(NSUInteger)index {
  mr_set_buffer(_table, buffer, offset, index);
}
- (void)setBytes:(const void *)bytes
          length:(NSUInteger)length
         atIndex:(NSUInteger)index {
  [_table setAddress:mr_m4_ring_bytes(bytes, length) atIndex:index];
}
- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
  mr_set_texture(_table, texture, index);
}
- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
  mr_set_sampler(_table, sampler, index);
}
- (void)dispatchThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)indirect
                          indirectBufferOffset:(NSUInteger)indirectOffset
                         threadsPerThreadgroup:(MTLSize)threads {
  [self orderBefore];
  [_raw dispatchThreadgroupsWithIndirectBuffer:indirect.gpuAddress +
                                               indirectOffset
                         threadsPerThreadgroup:threads];
}
- (void)memoryBarrierWithScope:(MTLBarrierScope)scope {
  [_raw barrierAfterEncoderStages:MTLStageDispatch | MTLStageBlit
              beforeEncoderStages:MTLStageDispatch | MTLStageBlit
                visibilityOptions:MTL4VisibilityOptionDevice];
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage {
}
- (void)useResources:(const id<MTLResource> __unsafe_unretained[])resources
               count:(NSUInteger)count
               usage:(MTLResourceUsage)usage {
}
- (void)useHeap:(id<MTLHeap>)heap {
}
@end

@implementation MRCmdBuf {
  MRQueue *_queue;
  id<MTL4CommandBuffer> _cb4;
  NSUInteger _slot;
  NSMutableArray *_completed;
  NSMutableArray *_scheduled;
  NSMutableArray *_signals;
  NSMutableArray *_waits;
  id<MTLDrawable> _drawable;
  NSString *_label;
  CFTimeInterval _start, _end;
  NSError *_error;
  MTLCommandBufferStatus _status;
  bool _committed;
}

- (instancetype)initWithQueue:(MRQueue *)queue {
  if ((self = [super init])) {
    _queue = queue;
    _cb4 = [queue.device newCommandBuffer];
    id<MTL4CommandAllocator> alloc = [queue acquireAllocator:&_slot];
    [_cb4 beginCommandBufferWithAllocator:alloc];
    _completed = [[NSMutableArray alloc] init];
    _scheduled = [[NSMutableArray alloc] init];
    _signals = [[NSMutableArray alloc] init];
    _waits = [[NSMutableArray alloc] init];
    _status = MTLCommandBufferStatusNotEnqueued;
  }
  return self;
}

- (void)dealloc {
  [_cb4 release];
  [_completed release];
  [_scheduled release];
  [_signals release];
  [_waits release];
  [_drawable release];
  [_label release];
  [_error release];
  [super dealloc];
}

- (id<MTL4CommandBuffer>)cb4 {
  return _cb4;
}
- (NSUInteger)allocSlot {
  return _slot;
}
- (NSArray *)completed {
  return _completed;
}
- (NSArray *)scheduled {
  return _scheduled;
}
- (id<MTLDrawable>)drawable {
  return _drawable;
}
- (NSArray *)signals {
  return _signals;
}
- (NSArray *)waits {
  return _waits;
}
- (id<MTLDevice>)device {
  return _queue.device;
}
- (id<MTLCommandQueue>)commandQueue {
  return _queue;
}
- (NSString *)label {
  return _label;
}
- (void)setLabel:(NSString *)label {
  [_label release];
  _label = [label copy];
}
- (CFTimeInterval)GPUStartTime {
  return _start;
}
- (CFTimeInterval)GPUEndTime {
  return _end;
}
- (CFTimeInterval)kernelStartTime {
  return _start;
}
- (CFTimeInterval)kernelEndTime {
  return _end;
}
- (NSError *)error {
  return _error;
}
- (MTLCommandBufferStatus)status {
  return _status;
}
- (void)setTimes:(CFTimeInterval)start
             end:(CFTimeInterval)end
           error:(NSError *)error {
  _start = start;
  _end = end;
  [_error release];
  _error = [error retain];
  _status =
      error ? MTLCommandBufferStatusError : MTLCommandBufferStatusCompleted;
}

- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:
    (MTLRenderPassDescriptor *)descriptor {
  id<MTL4RenderCommandEncoder> raw =
      [_cb4 renderCommandEncoderWithDescriptor:mr_m4_convert_pass(descriptor)];
  if (!raw)
    return nil;
  return (id<MTLRenderCommandEncoder>)[[[MRRenderEnc alloc]
      initWithEncoder:raw
                queue:_queue] autorelease];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoder {
  id<MTL4ComputeCommandEncoder> raw = [_cb4 computeCommandEncoder];
  if (!raw)
    return nil;
  return (id<MTLComputeCommandEncoder>)[[[MRComputeEnc alloc]
      initWithEncoder:raw
                queue:_queue] autorelease];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderAfterStages:
    (MTLStages)stages {
  id<MTL4ComputeCommandEncoder> raw = [_cb4 computeCommandEncoder];
  if (!raw)
    return nil;
  return (id<MTLComputeCommandEncoder>)[[[MRComputeEnc alloc]
      initWithEncoder:raw
                queue:_queue
          afterStages:stages] autorelease];
}
- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:
    (MTLDispatchType)type {
  return [self computeCommandEncoder];
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoder {
  return (id<MTLBlitCommandEncoder>)[self computeCommandEncoder];
}

- (void)commit {
  if (_committed)
    return;
  _committed = true;
  _status = MTLCommandBufferStatusCommitted;
  [_cb4 endCommandBuffer];
  [_queue submit:self];
}
- (void)enqueue {
}
- (void)waitUntilCompleted {
  if (!_committed)
    [self commit];
  while (_queue.doneEvent.signaledValue < _doneValue)
    [_queue.doneEvent waitUntilSignaledValue:_doneValue timeoutMS:1000];
}
- (void)waitUntilScheduled {
  if (!_committed)
    [self commit];
}
- (void)addCompletedHandler:(MTLCommandBufferHandler)block {
  [_completed addObject:[[block copy] autorelease]];
}
- (void)addScheduledHandler:(MTLCommandBufferHandler)block {
  [_scheduled addObject:[[block copy] autorelease]];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable {
  [_drawable release];
  _drawable = [drawable retain];
}
- (void)presentDrawable:(id<MTLDrawable>)drawable atTime:(CFTimeInterval)time {
  [self presentDrawable:drawable];
}
- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value {
  [_signals addObject:@[ event, @(value) ]];
}
- (void)encodeWaitForEvent:(id<MTLEvent>)event value:(uint64_t)value {
  [_waits addObject:@[ event, @(value) ]];
}
- (void)pushDebugGroup:(NSString *)name {
  [_cb4 pushDebugGroup:name];
}
- (void)popDebugGroup {
  [_cb4 popDebugGroup];
}
@end

static void mr_m4_uncaught(NSException *e) {
  fprintf(stderr, "[metalrender] uncaught %s: %s\n%s\n", e.name.UTF8String,
          e.reason.UTF8String, [[e callStackSymbols] description].UTF8String);
  fflush(stderr);
}

__attribute__((constructor)) static void mr_m4_install_handler() {
  NSSetUncaughtExceptionHandler(&mr_m4_uncaught);
}
