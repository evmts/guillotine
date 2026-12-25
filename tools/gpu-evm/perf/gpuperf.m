// Runs the kernel variants listed in a plan file and prints one row per variant.
// Lines of the form #include "NAME" are replaced by the file, searched next to the shader and in ../shaders.
//
//   gpuperf SHADER PLAN [--compile]     --compile builds the pipelines and uses no GPU time
//
// A plan line is a list of words; '#' starts a comment. Words that start with '*' set defaults
// for the following lines.
//   label=NAME kernel=NAME    row name and entry point
//   threads=N tg=N            grid size and threadgroup size
//   ops=N                     operations per thread, used for the rates
//   reps=N                    timed runs; the rows are interleaved, one run of each row per round
//   p0=N .. p31=N             words bound at buffer(1); K, M and G suffixes are allowed
//   b0=SIZE[:private] .. b15  buffers; their GPU addresses are bound at buffer(0)
//   f0=zero|iota|rand|ring|file:PATH .. initial contents of a shared buffer
//   tgmem=BYTES               threadgroup(0) memory
//   vft=N                     visible function table at buffer(2) with the functions f0 .. f(N-1)
//   sum=N                     words of b0 that go into the printed checksum
//   setup=NAME sthreads=N     kernel that runs once, before the first run of a row, to fill the buffers
//   clear=I                   zero the first 64 bytes of buffer I before every run
//   -DNAME=VALUE              preprocessor macro
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { BUFS = 16, WORDS = 32, REPS = 101 };

@interface Spec : NSObject
@property NSMutableDictionary<NSString *, NSString *> *kv;
@property NSMutableDictionary<NSString *, NSObject *> *macros;
@property id<MTLComputePipelineState> pso;
@property id<MTLComputePipelineState> setup;
@property id<MTLVisibleFunctionTable> table;
@property NSMutableArray<NSNumber *> *times;
@end
@implementation Spec
@end

static uint64_t number(NSString *s, uint64_t otherwise) {
    if (!s) return otherwise;
    char *end = NULL;
    uint64_t n = strtoull(s.UTF8String, &end, 0);
    if (*end == 'K') n <<= 10;
    if (*end == 'M') n <<= 20;
    if (*end == 'G') n <<= 30;
    return n;
}

static void words(Spec *spec, NSString *line) {
    for (NSString *raw in [line componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
        if (raw.length == 0) continue;
        BOOL macro = [raw hasPrefix:@"-D"];
        NSString *w = macro ? [raw substringFromIndex:2] : raw;
        NSRange eq = [w rangeOfString:@"="];
        NSString *key = eq.length ? [w substringToIndex:eq.location] : w;
        NSString *value = eq.length ? [w substringFromIndex:eq.location + 1] : @"1";
        if (macro) spec.macros[key] = value; else spec.kv[key] = value;
    }
}

static NSArray<Spec *> *plan(NSString *path) {
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!text) { fprintf(stderr, "cannot read %s\n", path.UTF8String); exit(2); }
    Spec *base = [Spec new];
    base.kv = [NSMutableDictionary new];
    base.macros = [NSMutableDictionary new];
    NSMutableArray<Spec *> *out = [NSMutableArray new];
    for (NSString *full in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = [full componentsSeparatedByString:@"#"][0];
        line = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (line.length == 0) continue;
        if ([line hasPrefix:@"*"]) { words(base, [line substringFromIndex:1]); continue; }
        Spec *s = [Spec new];
        s.kv = [base.kv mutableCopy];
        s.macros = [base.macros mutableCopy];
        words(s, line);
        [out addObject:s];
    }
    return out;
}

static NSString *expand(NSString *path, NSString *shaders, int depth) {
    NSString *text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!text || depth > 16) { fprintf(stderr, "cannot read %s\n", path.UTF8String); exit(2); }
    NSMutableString *out = [NSMutableString new];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSArray<NSString *> *part = [line componentsSeparatedByString:@"\""];
        if ([line hasPrefix:@"#include \""] && part.count == 3) {
            NSString *near = [[path stringByDeletingLastPathComponent] stringByAppendingPathComponent:part[1]];
            BOOL here = [NSFileManager.defaultManager fileExistsAtPath:near];
            [out appendString:expand(here ? near : [shaders stringByAppendingPathComponent:part[1]], shaders, depth + 1)];
        } else {
            [out appendString:line];
        }
        [out appendString:@"\n"];
    }
    return out;
}

static NSString *member(uint64_t i) { return [NSString stringWithFormat:@"f%llu", i]; }

static id<MTLComputePipelineState> pipeline(id<MTLDevice> device, id<MTLLibrary> library, id<MTLFunction> f,
                                            uint64_t table, NSError **error) {
    MTLComputePipelineDescriptor *d = [MTLComputePipelineDescriptor new];
    d.computeFunction = f;
    if (table) {
        NSMutableArray<id<MTLFunction>> *all = [NSMutableArray new];
        for (uint64_t i = 0; i < table; ++i) [all addObject:[library newFunctionWithName:member(i)]];
        d.linkedFunctions = [MTLLinkedFunctions linkedFunctions];
        d.linkedFunctions.functions = all;
    }
    return [device newComputePipelineStateWithDescriptor:d options:0 reflection:nil error:error];
}

static id<MTLVisibleFunctionTable> functions(id<MTLLibrary> library, id<MTLComputePipelineState> pso, uint64_t n) {
    if (!n) return nil;
    MTLVisibleFunctionTableDescriptor *d = [MTLVisibleFunctionTableDescriptor new];
    d.functionCount = n;
    id<MTLVisibleFunctionTable> table = [pso newVisibleFunctionTableWithDescriptor:d];
    for (uint64_t i = 0; i < n; ++i)
        [table setFunction:[pso functionHandleWithFunction:[library newFunctionWithName:member(i)]] atIndex:i];
    return table;
}

static void build(id<MTLDevice> device, NSString *source, NSArray<Spec *> *specs) {
    NSMutableDictionary<NSString *, Spec *> *seen = [NSMutableDictionary new];
    for (Spec *s in specs) {
        NSString *id_ = [NSString stringWithFormat:@"%@|%@", s.kv[@"kernel"], s.macros];
        if (seen[id_]) {
            s.pso = seen[id_].pso;
            s.table = seen[id_].table;
            s.setup = s.kv[@"setup"] ? seen[id_].setup : nil;
            continue;
        }
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.preprocessorMacros = s.macros;
        options.languageVersion = MTLLanguageVersion3_2;
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:source options:options error:&error];
        if (!library) { fprintf(stderr, "%s: %s\n", s.kv[@"label"].UTF8String, error.description.UTF8String); exit(1); }
        id<MTLFunction> f = [library newFunctionWithName:s.kv[@"kernel"]];
        if (!f) { fprintf(stderr, "no kernel %s\n", s.kv[@"kernel"].UTF8String); exit(1); }
        s.pso = pipeline(device, library, f, number(s.kv[@"vft"], 0), &error);
        if (!s.pso) { fprintf(stderr, "%s: %s\n", s.kv[@"label"].UTF8String, error.description.UTF8String); exit(1); }
        s.table = functions(library, s.pso, number(s.kv[@"vft"], 0));
        if (s.kv[@"setup"]) {
            id<MTLFunction> fill = [library newFunctionWithName:s.kv[@"setup"]];
            s.setup = fill ? pipeline(device, library, fill, 0, &error) : nil;
            if (!s.setup) { fprintf(stderr, "no setup kernel for %s\n", s.kv[@"label"].UTF8String); exit(1); }
        }
        seen[id_] = s;
    }
}

static void fill(uint32_t *w, size_t n, NSString *how) {
    if ([how hasPrefix:@"file:"]) {  // the file repeated until the buffer is full
        NSData *data = [NSData dataWithContentsOfFile:[how substringFromIndex:5]];
        size_t have = data.length / 4;
        if (!have) { fprintf(stderr, "cannot read %s\n", how.UTF8String); exit(2); }
        for (size_t i = 0; i < n; ++i) w[i] = ((const uint32_t *)data.bytes)[i % have];
    }
    if ([how isEqual:@"iota"]) for (size_t i = 0; i < n; ++i) w[i] = (uint32_t)i;
    if ([how isEqual:@"rand"]) {
        uint64_t x = 0x9e3779b97f4a7c15ull;
        for (size_t i = 0; i < n; ++i) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; w[i] = (uint32_t)(x >> 16); }
    }
    if ([how isEqual:@"ring"]) {  // one random cycle through all words
        for (size_t i = 0; i < n; ++i) w[i] = (uint32_t)i;
        uint64_t x = 0x2545f4914f6cdd1dull;
        for (size_t i = n - 1; i > 0; --i) {
            x ^= x << 13; x ^= x >> 7; x ^= x << 17;
            size_t j = (size_t)((x >> 11) % i);
            uint32_t t = w[i]; w[i] = w[j]; w[j] = t;
        }
    }
}

// Rows with the same buffer description share one buffer.
static id<MTLBuffer> buffer(id<MTLDevice> device, Spec *s, int i) {
    static NSMutableDictionary<NSString *, id<MTLBuffer>> *held;
    if (!held) held = [NSMutableDictionary new];
    NSString *size = s.kv[[NSString stringWithFormat:@"b%d", i]];
    if (!size) return nil;
    NSString *how = s.kv[[NSString stringWithFormat:@"f%d", i]] ?: @"zero";
    NSString *key = [NSString stringWithFormat:@"%d %@ %@", i, size, how];
    if (held[key]) return held[key];
    uint64_t bytes = number(size, 0);
    BOOL private = [size hasSuffix:@":private"];
    id<MTLBuffer> b = [device newBufferWithLength:bytes
                                          options:private ? MTLResourceStorageModePrivate : MTLResourceStorageModeShared];
    if (!b) { fprintf(stderr, "no memory for b%d=%s\n", i, size.UTF8String); exit(1); }
    if (!private) fill(b.contents, bytes / 4, how);
    held[key] = b;
    return b;
}

static int order(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static double once(id<MTLCommandQueue> queue, Spec *s, id<MTLBuffer> __strong *bufs, const uint64_t *table,
                   const uint32_t *p, BOOL setup) {
    if (s.kv[@"clear"]) memset(bufs[number(s.kv[@"clear"], 0) % BUFS].contents, 0, 64);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
    [en setComputePipelineState:setup ? s.setup : s.pso];
    [en setBytes:table length:BUFS * 8 atIndex:0];
    [en setBytes:p length:WORDS * 4 atIndex:1];
    for (int i = 0; i < BUFS; ++i) if (bufs[i]) [en useResource:bufs[i] usage:MTLResourceUsageRead | MTLResourceUsageWrite];
    if (s.table) [en setVisibleFunctionTable:s.table atBufferIndex:2];
    uint64_t local = number(s.kv[@"tgmem"], 0);
    if (local) [en setThreadgroupMemoryLength:local atIndex:0];
    NSUInteger threads = number(s.kv[setup ? @"sthreads" : @"threads"], 32), tg = number(s.kv[@"tg"], 32);
    [en dispatchThreads:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
    [en endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "%s: %s\n", s.kv[@"label"].UTF8String, cb.error.description.UTF8String); exit(1); }
    return cb.GPUEndTime - cb.GPUStartTime;
}

static double run(id<MTLDevice> device, id<MTLCommandQueue> queue, Spec *s, BOOL setup) {
    __strong id<MTLBuffer> bufs[BUFS] = {nil};
    uint64_t table[BUFS] = {0};
    uint32_t p[WORDS] = {0};
    for (int i = 0; i < BUFS; ++i) {
        bufs[i] = buffer(device, s, i);
        if (bufs[i]) table[i] = bufs[i].gpuAddress;
    }
    for (int i = 0; i < WORDS; ++i) p[i] = (uint32_t)number(s.kv[[NSString stringWithFormat:@"p%d", i]], 0);
    return once(queue, s, bufs, table, p, setup);
}

static uint64_t checksum(id<MTLDevice> device, Spec *s) {
    id<MTLBuffer> out = buffer(device, s, 0);
    if (!out || out.storageMode != MTLStorageModeShared) return 0;
    uint64_t n = MIN(number(s.kv[@"sum"], number(s.kv[@"threads"], 32)), out.length / 4), sum = 0;
    const uint32_t *w = out.contents;
    for (uint64_t i = 0; i < n; ++i) sum += w[i];
    return sum;
}

static void report(Spec *s, uint64_t check) {
    double t[REPS];
    int n = (int)MIN(s.times.count, (NSUInteger)REPS);
    for (int i = 0; i < n; ++i) t[i] = s.times[(NSUInteger)i].doubleValue;
    qsort(t, (size_t)n, sizeof(double), order);
    uint64_t threads = number(s.kv[@"threads"], 32), ops = number(s.kv[@"ops"], 1);
    printf("%-36s threads=%-8llu min=%8.3fms med=%8.3fms %9.3f Gop/s %9.2f ns/op/thread check=%llx%s\n",
           s.kv[@"label"].UTF8String, threads, t[0] * 1e3, t[n / 2] * 1e3,
           (double)threads * (double)ops / t[0] / 1e9, t[0] * 1e9 / (double)ops, check,
           t[n / 2] > t[0] * 1.15 ? " NOISY" : "");
}

// The GPU clock rises under load, so the first rows would look slow without this burst.
static void ramp(id<MTLDevice> device, id<MTLCommandQueue> queue) {
    NSString *source = @"kernel void ramp(device uint* o [[buffer(0)]], uint t [[thread_position_in_grid]])"
                        "{ uint x = t; for (uint i = 0; i < 20000u; ++i) x = x * 33u + i; o[t & 63u] = x; }";
    id<MTLLibrary> library = [device newLibraryWithSource:source options:nil error:nil];
    id<MTLComputePipelineState> pso =
        [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"ramp"] error:nil];
    id<MTLBuffer> out = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    double busy = 0;
    for (int i = 0; i < 400 && busy < 0.25; ++i) {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
        [en setComputePipelineState:pso];
        [en setBuffer:out offset:0 atIndex:0];
        [en dispatchThreads:MTLSizeMake(1 << 20, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [en endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        busy += cb.GPUEndTime - cb.GPUStartTime;
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) { fprintf(stderr, "usage: gpuperf SHADER PLAN [--compile]\n"); return 2; }
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) { fprintf(stderr, "no Metal device\n"); return 1; }
        NSString *shaders = [[@(argv[1]) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"../shaders"];
        NSString *source = expand(@(argv[1]), shaders, 0);
        NSArray<Spec *> *specs = plan(@(argv[2]));
        build(device, source, specs);
        if (argc > 3 && strcmp(argv[3], "--compile") == 0) {
            for (Spec *s in specs) printf("%-34s maxthreads=%lu width=%lu tgmem=%lu\n", s.kv[@"label"].UTF8String,
                   (unsigned long)s.pso.maxTotalThreadsPerThreadgroup, (unsigned long)s.pso.threadExecutionWidth,
                   (unsigned long)s.pso.staticThreadgroupMemoryLength);
            return 0;
        }
        id<MTLCommandQueue> queue = [device newCommandQueue];
        ramp(device, queue);
        uint64_t rounds = 0;
        for (Spec *s in specs) { s.times = [NSMutableArray new]; rounds = MAX(rounds, number(s.kv[@"reps"], 7)); }
        for (Spec *s in specs) @autoreleasepool {  // first touch, not timed
            if (s.setup) run(device, queue, s, YES);
            run(device, queue, s, NO);
        }
        for (uint64_t r = 0; r < rounds; ++r)
            for (Spec *s in specs) @autoreleasepool {
                if (r < number(s.kv[@"reps"], 7)) [s.times addObject:@(run(device, queue, s, NO))];
            }
        for (Spec *s in specs) @autoreleasepool {
            run(device, queue, s, NO);
            report(s, checksum(device, s));
        }
    }
    return 0;
}
