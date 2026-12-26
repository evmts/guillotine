// Metal bridge: buffers with GPU addresses, runtime libraries, pipelines and serial command buffers.
//
// Kernels reach their buffers through 64-bit addresses stored in a table, so Metal cannot track
// hazards. All buffers belong to one residency set, a memory barrier follows every dispatch, and
// one fence orders the encoders of consecutive command buffers.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include "bridge.h"

@interface GESignal : NSObject {
@public
    _Atomic uint32_t done;
    uint64_t gpu_start;
    uint64_t gpu_end;
    MTLCommandBufferStatus status;
    NSError *error;
}
@end
@implementation GESignal
@end

@interface GEDevice : NSObject {
@public
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLResidencySet> residency;
    id<MTLFence> fence;
    NSData *error;
    uint64_t spin_limit;
    _Atomic uint32_t in_flight;
}
@end
@implementation GEDevice
@end

@interface GECommands : NSObject {
@public
    GEDevice *owner;
    id<MTLCommandBuffer> buffer;
    id<MTLComputeCommandEncoder> encoder;
    GESignal *signal;
    void *last_pipeline;
    void *last_table;
    size_t last_params_len;
    uint8_t last_params[256];
    BOOL needs_barrier;
    BOOL has_flight;
}
@end
@implementation GECommands
- (void)dealloc {
    if (has_flight && owner != nil) {
        atomic_fetch_sub_explicit(&owner->in_flight, 1u, memory_order_release);
    }
}
@end

static void fail(GEDevice *d, NSString *text) {
    NSMutableData *data = [[text dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [data appendBytes:"" length:1];
    d->error = data;
}

static void fail_with(GEDevice *d, NSString *what, NSError *error) {
    fail(d, [NSString stringWithFormat:@"%@: %@", what, error != nil ? error.localizedDescription : @"unknown error"]);
}

void *ge_open(uint32_t blocking_wait) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (device == nil || ![device supportsFamily:MTLGPUFamilyMetal3]) return NULL;
        if (device.argumentBuffersSupport != MTLArgumentBuffersTier2) return NULL;
        GEDevice *d = [GEDevice new];
        d->device = device;
        d->queue = [device newCommandQueue];
        d->fence = [device newFence];
        MTLResidencySetDescriptor *descriptor = [MTLResidencySetDescriptor new];
        descriptor.label = @"gpu-evm";
        d->residency = [device newResidencySetWithDescriptor:descriptor error:nil];
        if (d->queue == nil || d->fence == nil || d->residency == nil) return NULL;
        mach_timebase_info_data_t info;
        mach_timebase_info(&info);
        d->spin_limit = (2000000ULL * info.denom) / info.numer;
        if (blocking_wait) d->spin_limit = 0;
        atomic_init(&d->in_flight, 0u);
        [d->queue addResidencySet:d->residency];
        return (__bridge_retained void *)d;
    }
}

void ge_close(void *device) {
    @autoreleasepool {
        GEDevice *d = (__bridge_transfer GEDevice *)device;
        [d->queue removeResidencySet:d->residency];
        [d->residency endResidency];
    }
}

void ge_describe(void *device, ge_info *out) {
    @autoreleasepool {
        GEDevice *d = (__bridge GEDevice *)device;
        memset(out, 0, sizeof(*out));
        strlcpy(out->name, d->device.name.UTF8String, sizeof(out->name));
        out->working_set = d->device.recommendedMaxWorkingSetSize;
        out->max_buffer = d->device.maxBufferLength;
        for (uint32_t n = 1; n <= 9; ++n) {
            if ([d->device supportsFamily:(MTLGPUFamily)(MTLGPUFamilyApple1 + n - 1)]) out->apple_family = n;
        }
    }
}

const char *ge_error(void *device) {
    GEDevice *d = (__bridge GEDevice *)device;
    return d->error != nil ? (const char *)d->error.bytes : "";
}

void ge_release(void *handle) {
    @autoreleasepool {
        id object = (__bridge_transfer id)handle;
        (void)object;
    }
}

int ge_buffer_create(void *device, void *memory, uint64_t bytes, ge_buffer *out) {
    @autoreleasepool {
        GEDevice *d = (__bridge GEDevice *)device;
        MTLResourceOptions options = MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked;
        id<MTLBuffer> buffer = memory == NULL
            ? [d->device newBufferWithLength:bytes options:options]
            : [d->device newBufferWithBytesNoCopy:memory length:bytes options:options deallocator:nil];
        if (buffer == nil) {
            fail(d, [NSString stringWithFormat:@"cannot create a buffer of %llu bytes", bytes]);
            return 1;
        }
        [d->residency addAllocation:buffer];
        [d->residency commit];
        [d->residency requestResidency];
        out->ptr = buffer.contents;
        out->len = bytes;
        out->address = buffer.gpuAddress;
        out->handle = (__bridge_retained void *)buffer;
        return 0;
    }
}

void ge_buffer_destroy(void *device, ge_buffer *buffer) {
    @autoreleasepool {
        GEDevice *d = (__bridge GEDevice *)device;
        id<MTLBuffer> object = (__bridge_transfer id<MTLBuffer>)buffer->handle;
        [d->residency removeAllocation:object];
        [d->residency commit];
        memset(buffer, 0, sizeof(*buffer));
    }
}

void *ge_library_from_data(void *device, const void *bytes, size_t len) {
    @autoreleasepool {
        GEDevice *d = (__bridge GEDevice *)device;
        dispatch_data_t data = dispatch_data_create(bytes, len, NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error = nil;
        id<MTLLibrary> library = [d->device newLibraryWithData:data error:&error];
        if (library == nil) {
            fail_with(d, @"cannot load the kernel library", error);
            return NULL;
        }
        return (__bridge_retained void *)library;
    }
}

void *ge_library_from_source(void *device, const char *source, size_t len) {
    @autoreleasepool {
        GEDevice *d = (__bridge GEDevice *)device;
        NSString *text = [[NSString alloc] initWithBytes:source length:len encoding:NSUTF8StringEncoding];
        if (text == nil) {
            fail(d, @"kernel source is not valid UTF-8");
            return NULL;
        }
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.languageVersion = MTLLanguageVersion3_2;
        NSError *error = nil;
        id<MTLLibrary> library = [d->device newLibraryWithSource:text options:options error:&error];
        if (library == nil) {
            fail_with(d, @"cannot compile kernel source", error);
            return NULL;
        }
        return (__bridge_retained void *)library;
    }
}

void *ge_pipeline_create(void *device, void *library, const char *name, const uint32_t *constants,
                         uint32_t constant_count, uint32_t *simd_width, uint32_t *max_threads) {
    @autoreleasepool {
        GEDevice *d = (__bridge GEDevice *)device;
        id<MTLLibrary> source = (__bridge id<MTLLibrary>)library;
        MTLFunctionConstantValues *values = [MTLFunctionConstantValues new];
        for (uint32_t i = 0; i < constant_count; ++i) {
            [values setConstantValue:&constants[i] type:MTLDataTypeUInt atIndex:i];
        }
        NSError *error = nil;
        id<MTLFunction> function = [source newFunctionWithName:@(name) constantValues:values error:&error];
        if (function == nil) {
            fail_with(d, [NSString stringWithFormat:@"cannot find kernel %s", name], error);
            return NULL;
        }
        id<MTLComputePipelineState> pipeline = [d->device newComputePipelineStateWithFunction:function error:&error];
        if (pipeline == nil) {
            NSString *what = [NSString stringWithFormat:@"cannot build kernel %s", name];
            if ([error.localizedDescription containsString:@"XPC_ERROR_CONNECTION_INTERRUPTED"]) {
                // The usual cause: a function that is not inlined and returns a large struct by value.
                what = [what stringByAppendingString:@" (the Metal compiler crashed, see MTLCompilerService in "
                                                     @"~/Library/Logs/DiagnosticReports)"];
            }
            fail_with(d, what, error);
            return NULL;
        }
        *simd_width = (uint32_t)pipeline.threadExecutionWidth;
        *max_threads = (uint32_t)pipeline.maxTotalThreadsPerThreadgroup;
        return (__bridge_retained void *)pipeline;
    }
}

static void *commands_begin(void *device, BOOL unretained) {
    @autoreleasepool {
        GEDevice *d = (__bridge GEDevice *)device;
        GECommands *c = [GECommands new];
        c->owner = d;
        c->buffer = unretained ? [d->queue commandBufferWithUnretainedReferences] : [d->queue commandBuffer];
        if (c->buffer == nil) {
            fail(d, @"cannot create a command buffer");
            return NULL;
        }
        c->encoder = [c->buffer computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
        if (c->encoder == nil) {
            fail(d, @"cannot create a command encoder");
            return NULL;
        }
        uint32_t prev = atomic_fetch_add_explicit(&d->in_flight, 1u, memory_order_acq_rel);
        c->has_flight = YES;
        if (prev != 0u) {
            [c->encoder waitForFence:d->fence];
        }
        return (__bridge_retained void *)c;
    }
}

void *ge_commands_begin(void *device) { return commands_begin(device, NO); }

void *ge_commands_begin_unretained(void *device) { return commands_begin(device, YES); }

static void bind(GECommands *c, void *pipeline, void *table, const void *params, size_t params_len) {
    if (c->needs_barrier) [c->encoder memoryBarrierWithScope:MTLBarrierScopeBuffers];
    if (pipeline != c->last_pipeline) {
        [c->encoder setComputePipelineState:(__bridge id<MTLComputePipelineState>)pipeline];
        c->last_pipeline = pipeline;
    }
    if (table != c->last_table) {
        [c->encoder setBuffer:(__bridge id<MTLBuffer>)table offset:0 atIndex:0];
        c->last_table = table;
    }
    if (params_len > 0 && params != NULL) {
        if (params_len <= sizeof(c->last_params) && params_len == c->last_params_len &&
            memcmp(c->last_params, params, params_len) == 0) {
            return;
        }
        [c->encoder setBytes:params length:params_len atIndex:1];
        if (params_len <= sizeof(c->last_params)) {
            memcpy(c->last_params, params, params_len);
            c->last_params_len = params_len;
        } else {
            c->last_params_len = 0;
        }
    }
}

void ge_commands_dispatch(void *commands, void *pipeline, void *table, const void *params, size_t params_len,
                          uint32_t threads, uint32_t group) {
    GECommands *c = (__bridge GECommands *)commands;
    bind(c, pipeline, table, params, params_len);
    [c->encoder dispatchThreads:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(group, 1, 1)];
    c->needs_barrier = YES;
}

void ge_commands_dispatch_indirect(void *commands, void *pipeline, void *table, const void *params,
                                   size_t params_len, void *args, uint64_t args_offset, uint32_t group) {
    GECommands *c = (__bridge GECommands *)commands;
    bind(c, pipeline, table, params, params_len);
    [c->encoder dispatchThreadgroupsWithIndirectBuffer:(__bridge id<MTLBuffer>)args
                                  indirectBufferOffset:args_offset
                                 threadsPerThreadgroup:MTLSizeMake(group, 1, 1)];
    c->needs_barrier = YES;
}

void ge_commands_commit(void *commands) {
    @autoreleasepool {
        GECommands *c = (__bridge GECommands *)commands;
        [c->encoder updateFence:c->owner->fence];
        [c->encoder endEncoding];
        // With no signal, ge_commands_wait uses the command buffer directly
        // for both completion status and timestamps.
        if (c->owner->spin_limit != 0) {
            GESignal *sig = [GESignal new];
            atomic_init(&sig->done, 0u);
            c->signal = sig;
            [c->buffer addCompletedHandler:^(id<MTLCommandBuffer> buf) {
                sig->gpu_start = (uint64_t)(buf.GPUStartTime * 1e9);
                sig->gpu_end = (uint64_t)(buf.GPUEndTime * 1e9);
                sig->status = buf.status;
                if (buf.status != MTLCommandBufferStatusCompleted) sig->error = buf.error;
                atomic_store_explicit(&sig->done, 1u, memory_order_release);
            }];
        }
        [c->buffer commit];
    }
}

int ge_commands_wait(void *commands, uint64_t *gpu_start, uint64_t *gpu_end) {
    @autoreleasepool {
        GECommands *c = (__bridge_transfer GECommands *)commands;
        id<MTLCommandBuffer> cb = c->buffer;
        GESignal *sig = c->signal;
        BOOL signaled = NO;
        if (sig != nil) {
            if (atomic_load_explicit(&sig->done, memory_order_acquire) != 0u) {
                signaled = YES;
            } else {
                uint64_t deadline = mach_absolute_time() + c->owner->spin_limit;
                do {
                    for (uint32_t k = 0; k < 64u; ++k) {
                        if (atomic_load_explicit(&sig->done, memory_order_acquire) != 0u) {
                            signaled = YES;
                            break;
                        }
#if defined(__aarch64__)
                        __asm__ volatile("yield" ::: "memory");
#endif
                    }
                } while (!signaled && mach_absolute_time() < deadline);
            }
        }
        if (!signaled) {
            [cb waitUntilCompleted];
            if (sig != nil && atomic_load_explicit(&sig->done, memory_order_acquire) != 0u) {
                signaled = YES;
            }
        }
        if (c->has_flight) {
            c->has_flight = NO;
            atomic_fetch_sub_explicit(&c->owner->in_flight, 1u, memory_order_release);
        }
        if (signaled) {
            *gpu_start = sig->gpu_start;
            *gpu_end = sig->gpu_end;
            if (sig->status == MTLCommandBufferStatusCompleted) return 0;
            fail_with(c->owner, @"command buffer failed", sig->error);
            return 1;
        }
        *gpu_start = (uint64_t)(cb.GPUStartTime * 1e9);
        *gpu_end = (uint64_t)(cb.GPUEndTime * 1e9);
        if (cb.status == MTLCommandBufferStatusCompleted) return 0;
        fail_with(c->owner, @"command buffer failed", cb.error);
        return 1;
    }
}
