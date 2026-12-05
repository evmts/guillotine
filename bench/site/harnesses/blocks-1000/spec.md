# `harnesses/blocks-1000` — 1,000-Block Mainnet Multi-Config Protocol

## Dataset
- **Range:** Ethereum Mainnet Osaka blocks `26,498,000..26,498,999` (`1,000` consecutive blocks).
- **Scale:** `298,346` transactions, `30,287,119,142` gas (`30.29 GGas`), `176,360` pre-state accounts, `15,136` unique contracts.
- **Fetcher:** `bench/blocks/fetch.mjs` (chunked ordered fetch + streaming JSON writer; `sha256=77bf4bfd961b7b20...`).

## Execution Protocol
- **Cold First-Pass:** First replay (`warmup=1`, pass 0) starting from empty bytecode, dispatch, and JIT caches.
- **Warm Steady-State:** Median of `iterations >= 2` subsequent passes with bytecode/dispatch/JIT caches populated and database state reset to exact block `26,497,999` pre-state before every pass.
- **Multi-Configuration Requirement:** Each EVM champion agent explores and benchmarks **>= 2 configurations** (compiler flags, feature flags, JIT thresholds, execution tiers, allocators) to find both the fastest warm configuration and the best cold/RSS configuration, outputting a JSON record + justification paragraph for each.
