# Changes needed upstream

Found while building this harness. Each entry names the run that shows it.

## VibeLang compiler

At the revision in `toolchain.json`. `node parity.mjs probes` checks every row below, and fails when
one changes, so this list and `probes/probes.json` cannot drift apart unnoticed.

**Wrong output without a diagnostic**, `--target=native --preview-native`:

| probe | what happens | needed |
| --- | --- | --- |
| `top-level-statements` | module-level statements are dropped, exit status 0 | run them, or refuse the program |
| `string-parameter` | a `string` parameter is emitted as `int64_t`; output is the pointer | carry the type, or refuse |

**Missing on the native target.** An EVM needs all of these; the order is that of a port:

1. Program input: `process-argv`, and no way to read stdin or a file.
2. 64-bit integers that wrap: `u64-wrap` and `u32-mul` stop with status 70 beyond 2^53, `math-imul`
   and `bigint` are refused. Without them a 256-bit word is sixteen 16-bit numbers.
3. Byte and limb storage: `uint8array`, `biguint64array`, `bytes-subarray`, `array-literal`, `array-push`.
4. Records and state: `object-literal`, `record-return`, `schema-record`, `class`, `map`, `optional`.
5. Dispatch: `switch`, `function-value`, `for-of`, `generic-function`.
6. A foreign function interface to vetted C libraries for Keccak, secp256k1, BLS12-381 and KZG. Until
   then no native port can have precompiles, because no cryptography may be written for a port.

**Both targets:**

- `private-names`: `aot` puts the top-level names of all modules in one scope, so two modules cannot
  each have a private `hex`. Rename per module, as a bundler does.
- `yield*` of an effect inside an expression is refused with AOT002 or AOT003; `try` works.
- An export for C callers. The baselines are libraries behind a C ABI; `aot` only makes programs, so a
  port cannot replace the library in an existing host.

## guillotine baseline

- `test-jump-table`, `test-erc20-gas` and `test-lean-diff` do not compile at the pinned commit
  (`suites.json`). The last passes the optional result of `activation` where an integer is needed
  (`test/fuzz/lean_differential_fuzz.zig:2857`), so nothing compares the EVM with its Lean model.
- `verify-smt` rewrites 83 committed proof files: the source excerpts in their comments are out of date.
  The proof obligations themselves do not change.
- `bundle-static` leaves out the vendored Brotli encoder its archive refers to, so a C program cannot
  link the bundle alone. `config.json` names the sources the oracle adds.
- `guillotine_dump_state` omits an account that a transaction created internally and left untouched
  afterwards.
- `generate-random-blocks.mjs --seed N` reads the seed as `NaN`.
- The formal runner starts Bitwuzla for theorems in integer arithmetic, which it refuses, and then waits
  for the whole time limit before Z3 answers.
- Building without network access needs `SVM_RELEASES_LIST_JSON` to point to a local solc release list.

## zevm baseline

- EIP-7702: a block is rejected with `InvalidSignature` when an authorization has a `yParity` out of
  range. The authorization must be skipped and the block is valid. Fixture
  `test_valid_tx_invalid_auth_signature`, 8 cases each in Prague and Osaka.
- `engine_newPayload` answers error -32602 where the fixture expects payload status `INVALID`:
  `test_invalid_multi_type_requests` (10 cases) and `test_reject_valid_full_blob_in_block_rlp` (3).
- `anvil_setBlockTimestampInterval` has no effect on blocks mined automatically for a transaction, so
  their time is the wall clock. The session workloads set each time explicitly.
- 1024 nested calls overflow an 8 MiB stack through the C ABI. A host needs a 16 MiB thread, which
  `zevm.h` does not say.
