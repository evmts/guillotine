# Using the Metal engine from zEVM

## Local development nodes

zEVM can run Guillotine Metal alongside the CPU for locally mined batches.
Follow the [zEVM build and test guide](https://github.com/evmts/zevm/blob/main/tools/metal/README.md)
to build its Metal archive with Zig 0.17.1. Keep Zig 0.15.2 for zEVM. From
the zEVM root, link the archive with `zig build -Dgpu-metal=true` and run
`./zig-out/bin/zevm --config gpu.json` with the following file.

```json
{"mode":{"trusted":{"inMemory":true,"gpuShadow":true}}}
```

Both switches default to off. The node copies the pre-transaction state
after system calls, submits the batch to Metal and runs CPU validation and
execution. The [log visitor](https://github.com/evmts/zevm/commit/6b16dc3f120056433c409c12df1aa880cc7f20e0)
compares the address, topics, data and order of every log. The node also
checks status and gas used. The CPU owns all receipts and committed state,
including on refusals and mismatches.
This diagnostic mode requires a complete local state. It does not accelerate
block import or settle transactions from GPU output. Read [known issues](STATUS.md)
before experimenting.

## Checking imported blocks offline

The local mining hook does not run on imported blocks. For an offline replay,
export a closed pre-state after system calls, preserve transaction order
and recovered senders, and select the actual fork. Supply the parent hash
first in the block hash list. Use the [batch format](ref/file.zig) to keep
the two Zig versions separate.

Compare receipts, log payloads and final state with the CPU before measuring
speed. Count refusals separately. Include snapshot preparation, transfer,
waiting and readback in an end-to-end timer. See the [original replay
proposal](https://github.com/evmts/guillotine/blob/0495080a35e55fae33801c65f434ca6b575a2f0f/tools/gpu-evm/ZEVM.md#further-experiment-with-imported-blocks).
