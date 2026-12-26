// How the GPU clock follows the load. A fixed amount of arithmetic is the clock reference: it takes
// 198 us at the full clock of an M4 Pro (1578 MHz) and 920 us at the lowest one.
//
//   clockperf            time to full clock, then the clock of load patterns
#import <Metal/Metal.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <unistd.h>

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLComputePipelineState> burn;
static id<MTLBuffer> out;

static double now(void) {
    static mach_timebase_info_data_t base;
    if (base.denom == 0) mach_timebase_info(&base);
    return (double)mach_absolute_time() * base.numer / base.denom * 1e-9;
}

// `units` pieces of reference work in one command buffer.
static id<MTLCommandBuffer> start(uint32_t units) {
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> en = [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
    [en setComputePipelineState:burn];
    [en setBuffer:out offset:0 atIndex:0];
    for (uint32_t i = 0; i < units; ++i) {
        [en dispatchThreads:MTLSizeMake(1 << 16, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [en memoryBarrierWithScope:MTLBarrierScopeBuffers];
    }
    [en endEncoding];
    [cb commit];
    return cb;
}
static double mhz(id<MTLCommandBuffer> cb, uint32_t units) {
    return 1578.0 * 198e-6 * units / (cb.GPUEndTime - cb.GPUStartTime);
}

// Batches of `units` pieces with `depth` command buffers in flight and `idle` us of pause after each
// batch. Prints the clock over time.
static void pattern(const char *label, uint32_t units, int depth, useconds_t idle, double seconds) {
    usleep(400000);
    id<MTLCommandBuffer> flight[8] = {nil};
    double begin = now(), full = 0, sum = 0, busy = 0, first = 0;
    int n = 0;
    double at[4] = {0.01, 0.03, 0.1, 0.3}, seen[4] = {0};
    for (int i = 0; now() - begin < seconds; ++i) @autoreleasepool {
        if (flight[i % depth]) {
            id<MTLCommandBuffer> cb = flight[i % depth];
            [cb waitUntilCompleted];
            double f = mhz(cb, units), t = now() - begin;
            if (first == 0) first = cb.GPUStartTime;
            busy += cb.GPUEndTime - cb.GPUStartTime;
            if (full == 0 && f > 1500) full = t;
            for (int k = 0; k < 4; ++k) if (t < at[k]) seen[k] = f;
            if (t > seconds / 2) { sum += f; ++n; }
            if (idle) usleep(idle);
        }
        flight[i % depth] = start(units);
    }
    for (int i = 0; i < depth; ++i) [flight[i] waitUntilCompleted];
    printf("%-34s MHz at 10 ms %5.0f, 30 ms %5.0f, 100 ms %5.0f, 300 ms %5.0f, later %5.0f; GPU busy %3.0f%%; ",
           label, seen[0], seen[1], seen[2], seen[3], n ? sum / n : 0, 100 * busy / (now() - begin));
    if (full > 0) printf("full clock after %.0f ms\n", full * 1e3);
    else printf("never full\n");
    fflush(stdout);
}

int main(void) {
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (!device) { fprintf(stderr, "no Metal device\n"); return 1; }
        queue = [device newCommandQueue];
        out = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
        NSString *source = @"kernel void burn(device uint* o [[buffer(0)]], uint t [[thread_position_in_grid]])"
                            "{ uint x = t; for (uint i = 0; i < 2000u; ++i) x = x * 33u + i; o[t & 63u] = x; }";
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:&error];
        id<MTLFunction> function = [library newFunctionWithName:@"burn"];
        burn = function ? [device newComputePipelineStateWithFunction:function error:&error] : nil;
        if (!burn) { fprintf(stderr, "%s\n", error.description.UTF8String); return 1; }
        for (int round = 0; round < 2; ++round) {
            pattern("1 ms batches, 4 queued", 5, 4, 0, 1.0);
            pattern("1 ms batches, 2 queued", 5, 2, 0, 1.0);
            pattern("0.2 ms batches, wait each", 1, 1, 0, 1.0);
            pattern("1 ms batches, wait each", 5, 1, 0, 1.0);
            pattern("5 ms batches, wait each", 25, 1, 0, 1.0);
            pattern("1 ms batches, 0.5 ms pause", 5, 1, 500, 1.0);
            pattern("1 ms batches, 1 ms pause", 5, 1, 1000, 1.0);
            pattern("1 ms batches, 3 ms pause", 5, 1, 3000, 1.0);
            pattern("5 ms batches, 1 ms pause", 25, 1, 1000, 1.0);
            pattern("5 ms batches, 5 ms pause", 25, 1, 5000, 1.0);
        }
    }
    return 0;
}
