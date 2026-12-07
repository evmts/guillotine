#ifndef GUILLOTINE_FAULT_PROOF_GUEST_H
#define GUILLOTINE_FAULT_PROOF_GUEST_H
#include <stddef.h>
#include <stdint.h>

/* Callable RV32 ABI; all buffers must be disjoint and correctly aligned. */
typedef struct {
    uint8_t status, success, rejected, opcode;
    uint32_t log_count;
    uint64_t pc, sp, gas_left, refund, out_offset, out_size;
    uint8_t witness_hash[32], output_hash[32], logs_hash[32], storage_hash[32], claim[32];
} GuillotineFaultResult;

size_t fault_proof_workspace_size(void);
size_t fault_proof_workspace_alignment(void);
void fault_proof_execute(const uint8_t *bytes, size_t len, void *workspace, GuillotineFaultResult *result);
/* Length is result->out_size; pointer is borrowed until the next execution. */
const uint8_t *fault_proof_output(const void *workspace, const GuillotineFaultResult *result);
#endif
