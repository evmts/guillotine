// C interface of the Metal bridge. device.zig is its only caller.
// Handles are retained Objective-C objects; ge_release drops one reference.
#ifndef GE_BRIDGE_H
#define GE_BRIDGE_H
#include <stddef.h>
#include <stdint.h>

typedef struct {
    void *handle;      // retained MTLBuffer
    void *ptr;         // CPU address, page aligned
    uint64_t len;
    uint64_t address;  // GPU address for use inside other buffers
} ge_buffer;

typedef struct {
    char name[64];
    uint64_t working_set;   // recommendedMaxWorkingSetSize
    uint64_t max_buffer;
    uint32_t apple_family;  // highest supported MTLGPUFamilyApple number
} ge_info;

void *ge_open(uint32_t blocking_wait);                  // NULL when the machine has no usable GPU
void ge_close(void *device);
void ge_describe(void *device, ge_info *out);
const char *ge_error(void *device);   // text of the last failure, valid until the next call
void ge_release(void *handle);

// memory == NULL allocates zeroed shared storage; otherwise wraps page-aligned caller memory.
int ge_buffer_create(void *device, void *memory, uint64_t bytes, ge_buffer *out);
void ge_buffer_destroy(void *device, ge_buffer *buffer);

void *ge_library_from_data(void *device, const void *bytes, size_t len);
void *ge_library_from_source(void *device, const char *source, size_t len);
void *ge_pipeline_create(void *device, void *library, const char *name, const uint32_t *constants,
                         uint32_t constant_count, uint32_t *simd_width, uint32_t *max_threads);

void *ge_commands_begin(void *device);
void *ge_commands_begin_unretained(void *device);
void ge_commands_dispatch(void *commands, void *pipeline, void *table, const void *params, size_t params_len,
                          uint32_t threads, uint32_t group);
void ge_commands_dispatch_indirect(void *commands, void *pipeline, void *table, const void *params,
                                   size_t params_len, void *args, uint64_t args_offset, uint32_t group);
void ge_commands_commit(void *commands);
// Returns 0 on success. gpu_start and gpu_end are in nanoseconds on the GPU timeline.
int ge_commands_wait(void *commands, uint64_t *gpu_start, uint64_t *gpu_end);
#endif
