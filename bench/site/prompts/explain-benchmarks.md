# Prompt: Generate Telemetry-Grounded AI Explanations for EVM Benchmarks

Given a benchmark debug artifact (`artifacts/workloads/<name>.json`, `artifacts/diffs/<pair>.json`, or `artifacts/blocks-1000-debug.json`), write a concise, deeply technical explanation of **WHY** each EVM achieves its measured speed relative to peers.

## Hard Rules (Zero Hallucination)
1. **Cite exact measured numbers only:** Every latency (`ns`/`µs`/`ms`/`s`), `MGas/s`, ratio (`×`), compile time, RSS, opcode count, fusion compression %, and loop count MUST match the supplied JSON verbatim. Never invent numbers.
2. **Connect bytecode to microarchitecture:** Explain performance through concrete mechanisms:
   - Bytecode structure (tight ALU loop vs storage-heavy vs Keccak-heavy vs precompile vs large cold contract)
   - Guillotine Tier 1 superinstruction fusion (`PUSH+ADD/MUL`, `AND_MASK160`, `EQ/ISZERO+PUSH+JUMPI`, static JUMP) + basic-block gas/stack batching + `preserve_none` tail calls
   - Zero-LLVM native JIT (sub-ms compile, register allocation, host-trampoline cost) vs LLVM 23 `-O2` JIT (50–1,300 ms compile, loop unrolling/GVN/narrowing)
   - Kingfisher single-probe HotSlot storage + lazy Tier 0 JUMPDEST scan vs pure-Zig precompiles
   - `evm2` Nightly `--cfg tco` (`become`) vs `revm` switch-loop vs `evmone-advanced` basic-block table vs Go GC/jump-table overhead (`gevm`/`geth`)
   - Harness & cache policy disclosures (`Keccak cache ON vs OFF`, `Direct-Tx`, `simulate()` snapshot inside timer, core count)
3. **Call out where peers win and where bugs/anti-JIT regressions exist:** Never spin a loss as a win. Explicitly name actionable optimization targets (e.g., anti-JIT host-trampoline spill overhead, warm-slot probing, cold schedule build cost).

## Required JSON Output Schema
```json
{
  "summary": "2-3 sentence technical synthesis of what the workload does and why the speed ranking looks the way it does.",
  "why_fastest": "Concrete architectural explanation of why the #1 engine wins this workload.",
  "why_slowest": "Concrete explanation of why trailing engines (including geth/revm/others) lag here.",
  "guillotine_vs_peers": "Direct comparison of Guillotine (T1 & JIT) vs Kingfisher, evm2 (TCO/LLVM), and revm with exact ratios.",
  "optimization_opportunities": [
    "Actionable engineering target 1 grounded in bytecode/telemetry",
    "Actionable engineering target 2"
  ]
}
```
