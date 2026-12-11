#pragma once
#import <Foundation/Foundation.h>
#import <IOSurface/IOSurfaceRef.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

@interface MRQueue : NSObject <MTLCommandQueue>
- (instancetype)initWithDevice:(id<MTLDevice>)device;
@property(nonatomic, readonly) id<MTL4CommandQueue> q4;
@property(nonatomic, readonly) id<MTLSharedEvent> doneEvent;
- (void)submit:(id)cmdBuf;
- (id<MTL4CommandAllocator>)acquireAllocator:(NSUInteger *)slot;
- (void)releaseAllocatorSlot:(NSUInteger)slot doneValue:(uint64_t)value;
- (void)attachLayer:(CAMetalLayer *)layer;
- (id<MTL4ArgumentTable>)tableFor:(int)kind;
@end

id<MTLCommandQueue> mr_m4_make_queue(id<MTLDevice> device);
MRQueue *mr_m4_queue();
void mr_m4_track(id<MTLAllocation> allocation);
void mr_m4_attach_layer(CAMetalLayer *layer);
MTLGPUAddress mr_m4_ring_bytes(const void *bytes, NSUInteger length);

@interface NSObject (MRResidency)
- (id<MTLBuffer>)mr_newBufferWithLength:(NSUInteger)length
                                options:(MTLResourceOptions)options;
- (id<MTLBuffer>)mr_newBufferWithBytes:(const void *)bytes
                                length:(NSUInteger)length
                               options:(MTLResourceOptions)options;
- (id<MTLTexture>)mr_newTextureWithDescriptor:
    (MTLTextureDescriptor *)descriptor;
- (id<MTLTexture>)mr_newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                    iosurface:(IOSurfaceRef)iosurface
                                        plane:(NSUInteger)plane;
- (id<MTLIndirectCommandBuffer>)
    mr_newIndirectCommandBufferWithDescriptor:
        (MTLIndirectCommandBufferDescriptor *)descriptor
                              maxCommandCount:(NSUInteger)maxCount
                                      options:(MTLResourceOptions)options;
- (id<MTLSamplerState>)mr_newSamplerStateWithDescriptor:
    (MTLSamplerDescriptor *)descriptor;
@end

@interface MRRenderEnc : NSObject <MTLRenderCommandEncoder>
- (instancetype)initWithEncoder:(id<MTL4RenderCommandEncoder>)encoder
                          queue:(MRQueue *)queue;
@property(nonatomic, readonly) id<MTL4RenderCommandEncoder> raw;
@end

@interface MRComputeEnc
    : NSObject <MTLComputeCommandEncoder, MTLBlitCommandEncoder>
- (instancetype)initWithEncoder:(id<MTL4ComputeCommandEncoder>)encoder
                          queue:(MRQueue *)queue;
- (instancetype)initWithEncoder:(id<MTL4ComputeCommandEncoder>)encoder
                          queue:(MRQueue *)queue
                    afterStages:(MTLStages)after;
@property(nonatomic, readonly) id<MTL4ComputeCommandEncoder> raw;
@end

@interface MRCmdBuf : NSObject <MTLCommandBuffer>
- (instancetype)initWithQueue:(MRQueue *)queue;
@property(nonatomic, readonly) id<MTL4CommandBuffer> cb4;
@property(nonatomic, readonly) NSUInteger allocSlot;
@property(nonatomic, readonly) NSArray *completed;
@property(nonatomic, readonly) NSArray *scheduled;
@property(nonatomic, readonly) id<MTLDrawable> drawable;
@property(nonatomic, readonly) NSArray *signals;
@property(nonatomic, readonly) NSArray *waits;
@property(nonatomic) uint64_t doneValue;
- (void)setTimes:(CFTimeInterval)start
             end:(CFTimeInterval)end
           error:(NSError *)error;
- (id<MTLComputeCommandEncoder>)computeCommandEncoderAfterStages:
    (MTLStages)stages;
@end
