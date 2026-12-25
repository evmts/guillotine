// Binary contract between the host (abi.zig) and every kernel.
//
// Every field is a 32-bit word, so a struct has one layout in MSL, C and Zig.
// - U256 holds little-endian limbs: l[0] is the least significant word.
// - Addr is a 160-bit number in the same order: w[0] is the least significant word.
// - Byte arenas (calldata, code, logs, output) hold bytes in wire order. Loading a
//   32-bit word from an arena and byte-swapping it gives four bytes as a number.
#ifndef GE_ABI_H
#define GE_ABI_H

#define GE_ABI_VERSION 1u

#ifdef __METAL_VERSION__
#include <metal_stdlib>
using namespace metal;
#else
#include <stdint.h>
typedef uint32_t uint;
#endif
#define GE_FN static inline

struct U256 { uint l[8]; };
struct Addr { uint w[5]; };
#ifndef __cplusplus
typedef struct U256 U256;
typedef struct Addr Addr;
#endif

#define GE_NONE 0xffffffffu

// Hard forks. Kernels read the fork from function constant 0 (GE_FORK).
#define GE_FORK_CANCUN 0u
#define GE_FORK_PRAGUE 1u
#define GE_FORK_OSAKA 2u

// ---------------------------------------------------------------- transactions
// Tx.flags: bits 0..7 hold the EIP-2718 type.
#define GE_TX_TYPE_MASK 0xffu
#define GE_TX_CREATE 0x100u  // no recipient: contract creation

struct Tx {               // 36 words, 144 bytes
    Addr from;            // 0   recovered sender
    Addr to;              // 5   zero when GE_TX_CREATE is set
    uint flags;           // 10
    uint gas_limit;       // 11
    uint nonce[2];        // 12
    U256 value;           // 14
    uint max_fee[4];      // 22  u128; legacy and type 1: the gas price
    uint tip[4];          // 26  u128; legacy and type 1: the gas price
    uint data_off;        // 30  byte offset in the calldata arena, 4-byte aligned
    uint data_len;        // 31  bytes; the payload is followed by >= 36 zero bytes
    uint acl_off;         // 32  word offset in the aux arena
    uint acl_words;       // 33  words: repeated Addr, key count, U256 keys[]
    uint reserved[2];     // 34  first calldata word (scheduler), number of blob hashes or authorizations
};
// Behind the access list in the aux arena, at acl_off + acl_words. acl_off is valid without a list too.
// - Type 3: fee cap per blob gas as U256, then every versioned hash as U256 number.
// - Type 4: GE_AUTH_WORDS words per authorization, see GE_AUTH_*.
#define GE_AUTH_WORDS 24u
#define GE_AUTH_VALID 0u    // 1 when the signature gave a signer, else 0
#define GE_AUTH_NONCE 1u    // 2 words
#define GE_AUTH_SIGNER 3u   // Addr
#define GE_AUTH_ADDRESS 8u  // Addr, zero removes the delegation
#define GE_AUTH_CHAIN 16u   // U256
#define GE_BLOB_GAS 131072u

// A group is an ordered list of transactions that one GPU thread executes
// sequentially. order[first .. first+count] lists transaction indices, ascending.
struct Group { uint first; uint count; };

// ---------------------------------------------------------------------- state
struct AccountRec {       // 16 words, 64 bytes
    Addr addr;            // 0
    uint code;            // 5   index into CodeRec; 0 means no code
    uint nonce[2];        // 6
    U256 balance;         // 8
};
struct SlotRec {          // 24 words, 96 bytes
    Addr addr;            // 0
    uint reserved[3];     // 5
    U256 key;             // 8
    U256 value;           // 16
};
struct CodeRec {          // 16 words, 64 bytes; CodeRec 0 is the empty code
    uint off;             // 0   byte offset in the code arena, 4-byte aligned, >= 36 zero bytes follow
    uint len;             // 1   bytes
    uint jumpdests;       // 2   word offset in the jumpdest arena: bit pc of a bitmap
    uint jit;             // 3   compiled unit, 0 when only the interpreter can run it
    U256 hash;            // 4   keccak256(code) as a number
    uint flags;           // 12  GE_CODE_*
    uint reserved[3];     // 13
};
#define GE_CODE_DELEGATION 1u  // EIP-7702 designator (0xef0100 || address)
// Bits of a code id above the 24-bit CodeRec index.
// The loader sets GE_ACCT_STORAGE in AccountRec.code when an account holds storage although it
// has neither code nor nonce. Contract creation at that address fails (EIP-7610).
#define GE_ACCT_STORAGE 0x80000000u
// Code created by the running group: an index into the lane's own code directory.
#define GE_CODE_LANE 0x40000000u
#define GE_CODE_MASK 0x00ffffffu

// Open-addressing index: word 0 is empty, otherwise
//   bit 31 pending (id is an Access record) | bits 24..30 tag | bits 0..23 id + 1.
// Probe linearly from (hash & mask). tag = (hash >> 24) & 127.
#define GE_IX_PENDING 0x80000000u
#define GE_IX_ID_MASK 0x00ffffffu
#define GE_PROBE_MAX 256u

// -------------------------------------------------------------------- outputs
struct Receipt {          // 16 words, 64 bytes
    uint status;          // 0   GE_ST_*
    uint gas_used;        // 1   after refunds and the calldata floor
    uint gas_refund;      // 2
    uint out_off;         // 3   word offset in the output arena
    uint out_len;         // 4   bytes
    uint log_off;         // 5   word offset in the log arena
    uint log_count;       // 6
    uint log_words;       // 7
    Addr created;         // 8   address created by a creation transaction
    uint steps;           // 13  opcodes executed (statistics)
    uint detail;          // 14  opcode, precompile or limit behind the status
    uint group;           // 15  group id, plus GE_RC_COINBASE
};
#define GE_RC_COINBASE 0x80000000u  // the transaction observed the coinbase account
// One log in the arena: Addr (5 words), topic count, data bytes, topics as U256
// numbers, then the data bytes padded to a word.
#define GE_LOG_HEADER 7u

// One record per location a group observed or changed. The settle pass uses these
// records to detect conflicts and to commit. A location that a reverted or invalid
// transaction observed is recorded too: the outcome depended on it.
struct Access {           // 24 words, 96 bytes
    uint kind;            // 0   GE_ACC_*
    uint group;           // 1
    uint id;              // 2   table record, GE_NONE when the key is absent (GE_ACC_NEW)
    Addr addr;            // 3
    U256 key;             // 8   slot key; account: l[0..1] final nonce, l[2] final code
    U256 value;           // 16  final slot value or final balance
};
#define GE_ACC_SLOT 1u        // storage slot; otherwise an account
// Written flags are sticky: some transaction of the group ended with a changed value, even
// when a later transaction restored it. See DESIGN.md, correctness rule 2.
#define GE_ACC_WRITE 2u       // slot value, or balance/nonce, written
#define GE_ACC_BAL 4u         // account balance/nonce observed (implied by WRITE)
#define GE_ACC_CODE 8u        // account code observed
#define GE_ACC_CODE_WRITE 16u // account code written
#define GE_ACC_NEW 32u        // the key was absent from the table during execution
#define GE_ACC_ADD 64u        // blind credit: `value` is added to a balance nobody in the group observed
#define GE_ACC_SPEND 128u     // nonce owned, balance only known to suffice: `value` is the change (rule 11)
#define GE_ACC_PAY 256u       // like SPEND without the nonce: key.l[3] share, key.l[4] budget (rule 13)

// Counters: atomic words on the device, plain words on the host.
#define GE_CT_ACCESS 0u       // Access records reserved
#define GE_CT_LOG 1u          // log arena words reserved
#define GE_CT_OUT 2u          // output arena words reserved
#define GE_CT_ACCTS 3u        // live AccountRec entries (persists across batches)
#define GE_CT_SLOTS 4u        // live SlotRec entries (persists)
#define GE_CT_CODES 5u        // live CodeRec entries (persists)
#define GE_CT_CODE_BYTES 6u   // code arena bytes in use (persists)
#define GE_CT_JUMP_WORDS 7u   // jumpdest arena words in use (persists)
#define GE_CT_CONFLICTS 8u    // Access records that conflict with another group
#define GE_CT_UNSUPPORTED 9u  // transactions the engine refuses
#define GE_CT_RETRY 10u       // groups that hit a lane limit
#define GE_CT_COINBASE 11u    // groups that touched the coinbase account explicitly
#define GE_CT_FAULT 12u       // settle failures: full table or probe limit
#define GE_CT_COMMITTED 13u   // 1 after the commit kernel ran
#define GE_CT_NEXT 14u        // next group to hand out in this exec dispatch, zeroed by the host
#define GE_CT_SUSPENDED 15u   // lanes that stored their state because the step budget ran out
#define GE_CT_WORDS 16u

// ----------------------------------------------------------- transaction status
#define GE_ST_NONE 0u
#define GE_ST_SUCCESS 1u
#define GE_ST_REVERT 2u
// Exceptional halts: all gas consumed, state rolled back, fee charged.
#define GE_ST_OUT_OF_GAS 3u
#define GE_ST_STACK_UNDERFLOW 4u
#define GE_ST_STACK_OVERFLOW 5u
#define GE_ST_INVALID_JUMP 6u
#define GE_ST_INVALID_OPCODE 7u
#define GE_ST_STATIC_WRITE 8u
#define GE_ST_RETURNDATA_OOB 9u
#define GE_ST_CREATE_COLLISION 10u
#define GE_ST_CODE_TOO_LARGE 11u
#define GE_ST_CODE_PREFIX 12u
#define GE_ST_INITCODE_TOO_LARGE 13u
#define GE_ST_NONCE_LIMIT 14u
#define GE_ST_CALL_DEPTH 15u
#define GE_ST_CALL_BALANCE 16u
#define GE_ST_PRECOMPILE 17u
// Rejected by validation: no state change, no fee, the batch continues.
#define GE_ST_INVALID_FIRST 32u
#define GE_ST_BAD_NONCE 32u
#define GE_ST_BAD_BALANCE 33u
#define GE_ST_BAD_INTRINSIC 34u
#define GE_ST_BAD_FEE 35u        // max fee below the base fee
#define GE_ST_BAD_TIP 36u        // priority fee above the max fee
#define GE_ST_BAD_SENDER 37u     // sender has code (EIP-3607)
#define GE_ST_BAD_GAS_CAP 38u    // above the EIP-7825 cap
#define GE_ST_BAD_BLOCK_GAS 39u  // above the block gas limit
#define GE_ST_BAD_INITCODE 40u
#define GE_ST_BAD_NONCE_MAX 41u
#define GE_ST_BAD_TYPE 42u
#define GE_ST_BAD_BLOB 43u       // blob list, blob fee cap, or a creation with blobs
#define GE_ST_BAD_AUTH 44u       // empty authorization list, or a creation with one
// Refused by the engine: the batch is not applied.
#define GE_ST_UNSUPPORTED_FIRST 64u
#define GE_ST_UNSUPPORTED_PRECOMPILE 64u
#define GE_ST_UNSUPPORTED_OPCODE 65u
#define GE_ST_UNSUPPORTED_TX 66u
#define GE_ST_UNSUPPORTED_DELEGATION 67u
// Internal: a lane limit was reached, the host runs the group in a larger class.
// The host reports the status as a refusal only after the largest class failed.
#define GE_ST_RETRY_FIRST 96u
#define GE_ST_RETRY_STACK 96u
#define GE_ST_RETRY_MEMORY 97u
#define GE_ST_RETRY_OVERLAY 98u
#define GE_ST_RETRY_JOURNAL 99u
#define GE_ST_RETRY_FRAMES 100u
#define GE_ST_RETRY_STEPS 101u
#define GE_ST_RETRY_LOG 102u
#define GE_ST_RETRY_OUT 103u
#define GE_ST_RETRY_ACCESS 104u
#define GE_ST_RETRY_JIT 105u     // compiled code left its supported subset
#define GE_ST_RETRY_CODE 106u    // created code does not fit
#define GE_ST_RETRY_PRECOMPILE 107u  // needs the kernel variant with the large precompiles

// ------------------------------------------------------------------ parameters
struct Params {           // 64 words, 256 bytes
    // Block environment.
    Addr coinbase;        // 0
    uint fork;            // 5
    uint number[2];       // 6
    uint timestamp[2];    // 8
    uint block_gas[2];    // 10
    uint chain_id[2];     // 12
    uint base_fee[4];     // 14
    uint blob_fee[4];     // 18
    U256 prevrandao;      // 22
    // Batch.
    uint tx_count;        // 30
    uint group_base;      // 31  first group of this dispatch
    uint group_count;     // 32  groups in this dispatch
    uint lanes;           // 33  scratch lanes in this class, a multiple of 32
    uint epoch;           // 34  1..4095, tags the settle cells of this round
    uint flags;           // 35  GE_PF_*
    // State tables and pools.
    uint acct_mask;       // 36
    uint slot_mask;       // 37
    uint acct_cap;        // 38
    uint slot_cap;        // 39
    uint code_cap;        // 40  CodeRec entries
    uint code_bytes_cap;  // 41
    uint jump_words_cap;  // 42
    uint hash_seed;       // 43
    uint access_cap;      // 44
    uint log_cap;         // 45  words
    uint out_cap;         // 46  words
    // Lane class.
    uint stack_cap;       // 47  stack entries per lane, all frames
    uint mem_cap;         // 48  memory bytes per lane, all frames
    uint ov_acct_cap;     // 49  overlay accounts per lane
    uint ov_slot_cap;     // 50  overlay slots per lane, transient slots included
    uint journal_cap;     // 51  journal entries per lane
    uint frame_cap;       // 52  call frames per lane
    uint lane_log_cap;    // 53  log words per lane
    uint lane_code_cap;   // 54  created code bytes per lane
    uint step_budget;     // 55  opcodes per lane per dispatch
    uint reserved[8];     // 56
};
// One group holds the whole batch: fees are credited to the coinbase account after
// every transaction and explicit coinbase access is allowed.
#define GE_PF_SERIAL 1u
#define GE_PF_RESUME 2u   // continue the lanes that stored their state in lane_save
#define GE_PF_SUSPEND 4u  // store the state at the step budget instead of raising GE_ST_RETRY_STEPS

// Settle cells: one word per location, (epoch << 20) | group of the last writer of this round.
// A writer exchanges the cell; a previous writer of the same epoch is a conflict. After all
// writers finished, every observer loads the cell; a writer other than itself is a conflict.
// All writers of a location are chained and every observer is linked to the last one, so the
// reported pairs connect every group that must be merged.
// A slot has one cell. An account has GE_CELL_ACCT cells: last writer of balance/nonce, last
// writer of the code, last blind creditor of the balance, last observer of balance/nonce
// (writers included). See DESIGN.md, correctness rule 10.
#define GE_CELL_ACCT 4u
#define GE_CELL_BAL 0u
#define GE_CELL_CODE 1u
#define GE_CELL_ADD 2u
#define GE_CELL_SEEN 3u
#define GE_CELL_WORDS 1u
#define GE_CELL_SHIFT 20u
#define GE_CELL_MASK 0xfffffu

// ------------------------------------------------------------------------ hash
GE_FN uint ge_rotl(uint x, uint r) { return (x << r) | (x >> (32u - r)); }
GE_FN uint ge_mix(uint h, uint w) {
    w *= 0xcc9e2d51u;
    w = ge_rotl(w, 15u);
    w *= 0x1b873593u;
    h ^= w;
    h = ge_rotl(h, 13u);
    return h * 5u + 0xe6546b64u;
}
GE_FN uint ge_fmix(uint h) {
    h ^= h >> 16;
    h *= 0x85ebca6bu;
    h ^= h >> 13;
    h *= 0xc2b2ae35u;
    return h ^ (h >> 16);
}
GE_FN uint ge_hash_addr(uint seed, struct Addr a) {
    uint h = seed;
    for (int i = 0; i < 5; ++i) h = ge_mix(h, a.w[i]);
    return ge_fmix(h);
}
GE_FN uint ge_hash_slot(uint seed, struct Addr a, struct U256 k) {
    uint h = seed;
    for (int i = 0; i < 5; ++i) h = ge_mix(h, a.w[i]);
    for (int i = 0; i < 8; ++i) h = ge_mix(h, k.l[i]);
    return ge_fmix(h);
}

#ifdef __METAL_VERSION__
// ---------------------------------------------------------------------- buffers
// Bound at buffer(0) as 64-bit GPU addresses, in this order (abi.zig: Gpu).
struct Gpu {
    device const Tx* txs;
    device const uint* data;
    device const uint* aux;
    device const Group* groups;
    device const uint* order;
    device AccountRec* accts;
    device SlotRec* slots;
    device atomic_uint* acct_index;
    device atomic_uint* slot_index;
    device CodeRec* codes;
    device uint* code;
    device uint* jumpdests;
    device const U256* blockhashes;   // entry (number % 256); zero when unavailable
    device Receipt* receipts;
    device Access* access;
    device uint* logs;
    device uint* out;
    device atomic_uint* counters;
    device atomic_uint* acct_cells;
    device atomic_uint* slot_cells;
    // Scratch of the lane class. Only the execution kernel that owns a lane touches it.
    device uint* lane_stack;
    device uint* lane_mem;
    device uint* lane_overlay;
    device uint* lane_journal;
    device uint* lane_frames;
    device uint* lane_logs;
    device uint* lane_code;
    device uint* lane_save;
    device uint* spare[4];
};
constant uint GE_FORK [[function_constant(0)]];
// 0: execution kernels without the precompiles that need big private memory. They raise
// GE_ST_RETRY_PRECOMPILE and the host reruns the group with the variant built with 1.
constant uint GE_HEAVY [[function_constant(1)]];
#endif
#endif
