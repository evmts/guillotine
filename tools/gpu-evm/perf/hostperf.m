// Costs around the kernels: command buffers, dispatches, barriers, atomics, copies, storage modes.
//
//   hostperf SHADER round|chain|atomic|copy|storage
#import <Metal/Metal.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLLibrary> library;

static double now(void) {
    static mach_timebase_info_data_t base;
    if (base.denom == 0) mach_timebase_info(&base);
    return (double)mach_absolute_time() * base.numer / base.denom * 1e-9;
}

static int order(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}
static double median(double *v, int n) { qsort(v, (size_t)n, sizeof(double), order); return v[n / 2]; }

static id<MTLComputePipelineState> kernel_named(NSString *name) {
    NSError *error = nil;
    id<MTLFunction> f = [library newFunctionWithName:name];
    id<MTLComputePipelineState> p = f ? [device newComputePipelineStateWithFunction:f error:&error] : nil;
    if (!p) { fprintf(stderr, "no pipeline %s: %s\n", name.UTF8String, error.description.UTF8String); exit(1); }
    return p;
}

static id<MTLBuffer> shared(uint64_t bytes) {
    id<MTLBuffer> b = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if (!b) { fprintf(stderr, "no memory\n"); exit(1); }
    return b;
}

static void finish(id<MTLCommandBuffer> cb) {
    [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "GPU error: %s\n", cb.error.description.UTF8String); exit(1); }
}

// Encodes `n` dispatches of `threads` threads that each depend on the one before.
static void encode(id<MTLCommandBuffer> cb, id<MTLComputePipelineState> pso, id<MTLBuffer> b, int n, uint32_t threads,
                   int barrier, id<MTLBuffer> args) {
    id<MTLComputeCommandEncoder> en = [cb computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
    [en setComputePipelineState:pso];
    [en setBuffer:b offset:0 atIndex:0];
    MTLSize group = MTLSizeMake(32, 1, 1);
    for (int i = 0; i < n; ++i) {
        if (args) [en dispatchThreadgroupsWithIndirectBuffer:args indirectBufferOffset:0 threadsPerThreadgroup:group];
        else [en dispatchThreads:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:group];
        if (barrier) [en memoryBarrierWithScope:MTLBarrierScopeBuffers];
    }
    [en endEncoding];
}

enum { WAIT_BLOCK, WAIT_POLL_STATUS, WAIT_POLL_EVENT, WAIT_KINDS };

static void round_trip(const char *label, int dispatches, int kind, useconds_t idle) {
    enum { N = 300 };
    static double wall[N], head[N], tail[N], gpu[N];
    id<MTLComputePipelineState> pso = kernel_named(@"chain");
    id<MTLBuffer> b = shared(4096);
    id<MTLSharedEvent> event = [device newSharedEvent];
    int runs = idle ? 60 : N;
    for (int i = 0; i < runs; ++i) @autoreleasepool {
        if (idle) usleep(idle);
        double t0 = now();
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        encode(cb, pso, b, dispatches, 32, 1, nil);
        uint64_t want = (uint64_t)i + 1;
        if (kind == WAIT_POLL_EVENT) [cb encodeSignalEvent:event value:want];
        double t1 = now();
        [cb commit];
        double limit = t1 + 1.0;
        if (kind == WAIT_POLL_EVENT) while (event.signaledValue < want && now() < limit) { }
        if (kind == WAIT_POLL_STATUS) while (cb.status < MTLCommandBufferStatusCompleted && now() < limit) { }
        if (kind == WAIT_BLOCK) [cb waitUntilCompleted];
        double t2 = now();
        finish(cb);
        wall[i] = t2 - t0;
        head[i] = cb.GPUStartTime - t1;
        tail[i] = t2 - cb.GPUEndTime;
        gpu[i] = cb.GPUEndTime - cb.GPUStartTime;
    }
    double w = median(wall, runs), best = wall[0];
    printf("%-44s wall med %7.1f us min %7.1f us | commit to GPU start %6.1f | GPU %6.1f | GPU end to return %6.1f\n",
           label, w * 1e6, best * 1e6, median(head, runs) * 1e6, median(gpu, runs) * 1e6, median(tail, runs) * 1e6);
}

static void mode_round(void) {
    for (int pass = 0; pass < 2; ++pass) {
        round_trip("1 dispatch, waitUntilCompleted", 1, WAIT_BLOCK, 0);
        round_trip("1 dispatch, poll status", 1, WAIT_POLL_STATUS, 0);
        round_trip("1 dispatch, poll shared event", 1, WAIT_POLL_EVENT, 0);
        round_trip("8 dispatches, waitUntilCompleted", 8, WAIT_BLOCK, 0);
        round_trip("1 dispatch after 2 ms idle, wait", 1, WAIT_BLOCK, 2000);
        round_trip("1 dispatch after 2 ms idle, poll event", 1, WAIT_POLL_EVENT, 2000);
    }
    // Two command buffers in flight: the gap between the end of one and the start of the next.
    enum { N = 200 };
    static double gap[N];
    id<MTLComputePipelineState> pso = kernel_named(@"chain");
    id<MTLBuffer> b = shared(4096);
    NSMutableArray<id<MTLCommandBuffer>> *all = [NSMutableArray new];
    for (int i = 0; i <= N; ++i) {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        encode(cb, pso, b, 200, 32, 1, nil);
        [cb commit];
        [all addObject:cb];
        if (i >= 3) [all[(NSUInteger)i - 3] waitUntilCompleted];
    }
    for (int i = 0; i <= N; ++i) finish(all[(NSUInteger)i]);
    for (int i = 0; i < N; ++i) gap[i] = all[(NSUInteger)i + 1].GPUStartTime - all[(NSUInteger)i].GPUEndTime;
    printf("queued command buffers: gap between GPU end and next GPU start med %.1f us\n", median(gap, N) * 1e6);
}

static void mode_chain(void) {
    id<MTLComputePipelineState> pso = kernel_named(@"chain");
    id<MTLBuffer> b = shared(4 << 20), args = shared(4096);
    uint32_t sizes[] = {32, 1024, 65536, 1048576};
    for (int s = 0; s < 4; ++s) {
        uint32_t groups[3] = {sizes[s] / 32, 1, 1};
        memcpy(args.contents, groups, sizeof groups);
        for (int kind = 0; kind < 3; ++kind) {
            double best = 1, host = 1;
            int n = sizes[s] > 65536 ? 32 : 256;
            for (int r = 0; r < 12; ++r) @autoreleasepool {
                memset(b.contents, 0, 64);
                double t0 = now();
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                encode(cb, pso, b, n, sizes[s], kind > 0, kind == 2 ? args : nil);
                double t1 = now();
                [cb commit];
                finish(cb);
                uint32_t x = 0;
                for (int i = 0; i < n; ++i) x = x * 3u + 1u;
                if (*(uint32_t *)b.contents != x) { printf("order violated\n"); exit(1); }
                best = MIN(best, (cb.GPUEndTime - cb.GPUStartTime) / n);
                host = MIN(host, (t1 - t0) / n);
            }
            printf("%8u threads %-26s GPU %7.3f us per dispatch, encoding %6.3f us\n", sizes[s],
                   kind == 0 ? "serial encoder" : kind == 1 ? "serial encoder + barrier" : "indirect + barrier",
                   best * 1e6, host * 1e6);
        }
    }
}

static double gpu_time(id<MTLComputePipelineState> pso, id<MTLBuffer> b, const uint32_t *p, uint32_t threads, int runs) {
    static id<MTLBuffer> out;
    if (!out) out = shared(4096);
    double best = 10;
    for (int r = 0; r < runs; ++r) @autoreleasepool {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
        [en setComputePipelineState:pso];
        [en setBuffer:b offset:0 atIndex:0];
        [en setBytes:p length:8 atIndex:1];
        [en setBuffer:out offset:0 atIndex:2];
        [en dispatchThreads:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [en endEncoding];
        [cb commit];
        finish(cb);
        best = MIN(best, cb.GPUEndTime - cb.GPUStartTime);
    }
    return best;
}

static void mode_atomic(void) {
    id<MTLBuffer> c = shared(1 << 20);
    uint32_t threads = 1 << 18;
    struct { const char *label, *name; uint32_t p[2]; } rows[] = {
        {"one counter, every thread, result unused", "add_plain", {16, 1}},
        {"one counter, every thread, result used", "add_used", {16, 1}},
        {"one counter, one atomic per SIMD group", "add_simd", {16, 1}},
        {"one counter, amount differs per thread", "add_amount", {16, 1}},
        {"the same, one atomic per SIMD group", "add_amount_simd", {16, 1}},
        {"64 counters, every thread", "add_plain", {16, 64}},
        {"1024 counters, every thread", "add_plain", {16, 1024}},
    };
    for (size_t i = 0; i < sizeof rows / sizeof rows[0]; ++i) {
        double t = gpu_time(kernel_named(@(rows[i].name)), c, rows[i].p, threads, 7);
        double n = (double)threads * rows[i].p[0];
        printf("%-46s %8.1f M index/s  %7.3f ns per index\n", rows[i].label, n / t / 1e6, t / n * 1e9);
    }
}

struct Job { char *to; const char *from; size_t len; };
static void *copy_part(void *arg) {
    struct Job *j = arg;
    memcpy(j->to, j->from, j->len);
    return NULL;
}
static double copy(char *to, const char *from, size_t len, int threads, int runs) {
    double best = 10;
    for (int r = 0; r < runs; ++r) {
        pthread_t id[16];
        struct Job jobs[16];
        size_t part = len / (size_t)threads;
        double t = now();
        for (int i = 0; i < threads; ++i) {
            jobs[i] = (struct Job){to + part * (size_t)i, from + part * (size_t)i, part};
            if (pthread_create(&id[i], NULL, copy_part, &jobs[i])) { fprintf(stderr, "no thread\n"); exit(1); }
        }
        for (int i = 0; i < threads; ++i) pthread_join(id[i], NULL);
        best = MIN(best, now() - t);
    }
    return best;
}

static void mode_copy(void) {
    size_t len = 256u << 20;
    char *host = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (host == MAP_FAILED) { fprintf(stderr, "no memory\n"); exit(1); }
    memset(host, 7, len);
    id<MTLBuffer> warm = shared(len);
    id<MTLBuffer> combined = [device newBufferWithLength:len options:MTLResourceCPUCacheModeWriteCombined];
    memset(warm.contents, 1, len);
    memset(combined.contents, 1, len);
    int counts[] = {1, 4, 8};
    for (int i = 0; i < 3; ++i) {
        int n = counts[i];
        double gb = (double)len / 1e9;
        printf("%d threads: into shared %6.1f GB/s | write-combined %6.1f GB/s | back to host %6.1f GB/s", n,
               gb / copy(warm.contents, host, len, n, 7), gb / copy(combined.contents, host, len, n, 7),
               gb / copy(host, warm.contents, len, n, 7));
        id<MTLBuffer> cold = shared(len);
        printf(" | first touch of a new buffer %6.1f GB/s\n", gb / copy(cold.contents, host, len, n, 1));
    }
    munmap(host, len);
}

static void mode_storage(void) {
    size_t len = 512u << 20;
    uint32_t p[2] = {256, 0}, threads = (uint32_t)(len / 16 / p[0]);
    id<MTLComputePipelineState> read = kernel_named(@"read"), write = kernel_named(@"write");
    void *host = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (host == MAP_FAILED) { fprintf(stderr, "no memory\n"); exit(1); }
    memset(host, 7, len);
    double t0 = now();
    id<MTLBuffer> wrapped = [device newBufferWithBytesNoCopy:host length:len options:MTLResourceStorageModeShared
                                                 deallocator:nil];
    double t1 = now();
    if (!wrapped) { fprintf(stderr, "newBufferWithBytesNoCopy failed\n"); exit(1); }
    printf("newBufferWithBytesNoCopy of 512 MB: %.1f us\n", (t1 - t0) * 1e6);
    id<MTLBuffer> normal = shared(len);
    memset(normal.contents, 7, len);
    id<MTLBuffer> private = [device newBufferWithLength:len options:MTLResourceStorageModePrivate];
    struct { const char *label; id<MTLBuffer> __strong b; } rows[] = {
        {"private", private}, {"shared", normal}, {"no copy", wrapped}};
    double gb = (double)len / 1e9;
    for (int i = 0; i < 3; ++i) {
        double w = now();
        double first = gpu_time(read, rows[i].b, p, threads, 1);
        w = now() - w;
        double r = gpu_time(read, rows[i].b, p, threads, 9), x = gpu_time(write, rows[i].b, p, threads, 5);
        printf("%-10s first use: GPU %7.2f ms, wall %7.2f ms | GPU reads %6.1f GB/s | GPU writes %6.1f GB/s\n",
               rows[i].label, first * 1e3, w * 1e3, gb / r, gb / x);
    }
    // Small wraps: what a batch would pay to bind caller memory instead of copying it.
    for (size_t size = 16384; size <= (64u << 20); size *= 16) {
        double best = 1;
        for (int r = 0; r < 20; ++r) @autoreleasepool {
            double t = now();
            id<MTLBuffer> b = [device newBufferWithBytesNoCopy:host length:size options:MTLResourceStorageModeShared
                                                   deallocator:nil];
            if (!b) exit(1);
            best = MIN(best, now() - t);
        }
        printf("wrap %8zu KB: %6.1f us\n", size >> 10, best * 1e6);
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) { fprintf(stderr, "usage: hostperf SHADER round|chain|atomic|copy|storage\n"); return 2; }
        device = MTLCreateSystemDefaultDevice();
        if (!device) { fprintf(stderr, "no Metal device\n"); return 1; }
        queue = [device newCommandQueue];
        NSError *error = nil;
        NSString *source = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:&error];
        library = source ? [device newLibraryWithSource:source options:nil error:&error] : nil;
        if (!library) { fprintf(stderr, "%s\n", error.description.UTF8String); return 1; }
        if (!strcmp(argv[2], "round")) mode_round();
        else if (!strcmp(argv[2], "chain")) mode_chain();
        else if (!strcmp(argv[2], "atomic")) mode_atomic();
        else if (!strcmp(argv[2], "copy")) mode_copy();
        else if (!strcmp(argv[2], "storage")) mode_storage();
        else return 2;
    }
    return 0;
}
