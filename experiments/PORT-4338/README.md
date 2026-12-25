# PORT-4338: compare engines on any World Chain block

Experiment beside `bench/chains/worldchain/compare`. It changes no production file.

**Decision: EXPERIMENT.** Keep the original comparator; run this one next to it.

## The job

A developer who changes Guillotine, or chooses it for World Chain, asks: "Does it match
op-revm on the transactions I will see, and is it faster?" The original comparator answers
for eight fixed, successful, single-transaction workloads that are compiled into the
library. A mismatch stops it with a panic that prints two digests.

`test/fuzz/chains/worldchain_fuzz.zig` generates transactions, but it compares Guillotine
profiles with each other. It has no independent reference, so a rule that every profile
gets wrong the same way is outside its reach.

## What this adds

- A C ABI that runs any pre-state and any list of transactions (`gx_bridge.zig`).
- A generator of World Chain blocks: 1 to 8 transactions, types 0, 1, 2 and deposits,
  contracts, reverts, halts, rejected transactions, L1 fee settings from zero to 32 bits.
- A comparison after every transaction of status, gas, return data, logs, every account
  and every storage slot.
- Automatic reduction of a mismatch to a small JSON file that replays. The `accounts`
  object has the shape of a `prestateTracer` result, so your own state can go there.
- Paired timing with a 95% interval in place of one ratio of medians.

## Run it

Needs Zig 0.17.1, Rust and Python 3. From the repository root:

```sh
python3 experiments/PORT-4338/prepare.py . /tmp/port-4338
cd /tmp/port-4338
zig build bench-chain-worldchain-bridge -Dcpu=native
RUSTFLAGS="-C target-cpu=native" cargo build --release --locked --manifest-path experiments/PORT-4338/engine/Cargo.toml
export GUILLOTINE_WORLDCHAIN_LIB=$PWD/zig-out/lib/libguillotine_worldchain_bench.so
P=experiments/PORT-4338/engine/target/release/port-4338

$P verify --cases 20000                  # exit 0 agree, 1 diverge, 2 error
$P emit 5 > block.json && $P replay block.json && $P time block.json
$P time --cold                           # the original workloads, new host every round
$P control                               # op-revm against itself
```

To see a mismatch found and reduced, make a tree with `--defects`, build its library, and
run `PORT_4338_DEFECT=2 $P verify`. `defects.py` runs the whole table below.

## Results

Base `b3ceefa75f953820689e2cd2aa8bbbe917d2c387`, op-revm 20.0.0, 4-core Xeon at 2.10 GHz.

### Finding defects

Fifteen defects were chosen before any run and built into a copy of Guillotine. "Fixtures"
is the best version of the current design tried here: 16 more hand-written transactions
with the full comparison. The generator ran 20,000 blocks for each of three seeds.

| Seeded defect | Original | Fixtures | Generated |
| :-- | :-- | :-- | :-- |
| operator fee uses the Isthmus divisor | found | found | 3/3 |
| operator fee constant read as 32 bits | missed | missed | 3/3 |
| L1 base fee scalar read as 16 bits | missed | missed | 3/3 |
| FastLZ match window off by one | missed | missed | 3/3 (see below) |
| FastLZ long match charged two bytes | found | missed | 3/3 |
| tip not capped by the maximum fee | missed | found | 3/3 |
| balance check ignores the maximum fee | missed | missed | 3/3 |
| stale nonce accepted | missed | found | 3/3 |
| storage refunds dropped | missed | found | 3/3 |
| calldata floor not applied | found | found | 3/3 |
| coinbase not warm at start | missed | missed | 3/3 |
| access list keys not charged | missed | found | 3/3 |
| return data lost on revert | missed | found | 3/3 |
| refund kept after a revert | missed | missed | 0/3 (no visible effect) |
| transient storage survives the transaction | missed | missed | 0/3 (no visible effect) |
| **Defects with a visible effect** | **3 of 13** | **7 of 13** | **13 of 13** |

- The FastLZ window defect was missed in the first run (12 of 13). The generator then got a
  rule for repeats near 8,192 bytes, written with that miss in hand. Do not count it as an
  independent success.
- The last two are masked by a second safeguard in the engine, from reading the code:
  `Evm.resetForTx` also clears transient storage, and a failed frame restores its refund.
- Controls: no defect, and an equivalent rewrite, raised no alarm in any comparator.
- Every reduced file diverged again with its defect and agreed without it.
- Most defects were found within 80 blocks and reduced to one or two transactions.

The same author chose the defects, the fixtures and the generator. That favours the
generator, and the threshold below asks for defects written by someone else.

### Agreement on the unmodified engine

Guillotine and op-revm agreed on 500,000 generated blocks (2,251,564 transactions, seeds 11
to 15, all seven profiles in rotation) at about 20,000 transactions a second through both
engines, including the comparison. No Guillotine defect was found.

### One op-revm behaviour to know about

After op-revm 20.0.0 rejects a user transaction, accounts it loaded stay warm if the caller
reuses the same EVM. The next transaction is undercharged, here by 2,600 gas. revm's own
error handler calls `discard_tx`; op-revm overrides it without that call. Guillotine charges
the full price. The comparator makes the missing call itself. To see the raw behaviour:

```sh
$P replay experiments/PORT-4338/after-rejection.json --raw-reference   # 53,603 against 51,003 gas
```

Only sequences of transactions show this, so the original comparator cannot.

### Speed answers

op-revm timed against itself should give 1.00x. Twenty runs of eight workloads:

| | Original protocol (best of 7 against 1) | Paired |
| :-- | --: | --: |
| Results more than 2% away from 1.00x | 87 of 160 | 0 of 160 |
| Worst result | 1.35x | 1.01x |
| Wrong "faster" or "slower" verdicts | gives no verdict | 7 of 160 (5% expected) |

With four busy processes the paired method gave 12 of 160 wrong verdicts, none by more than
2%; the original's worst result was 2.01x. Real speedups still moved by up to 33% between
paired runs under that load, so time on a quiet machine. The paired method also takes 400
samples where the original takes 80, so not all of the gain comes from pairing.

Guillotine against op-revm on the original workloads:

| Workload | Original table, best profile | `optimized`, warm host | `optimized`, new host each time |
| :-- | --: | --: | --: |
| eth_transfer_fee_vaults | 1.33x | 1.29x | 1.09x |
| compute_loop_200 | 5.60x | 3.07x | 2.07x |
| keccak_mapping_slot_64 | 7.38x | 1.36x | 1.26x |
| amm_constant_product_64 | 4.66x | 2.48x | 1.59x |
| p256_verify_rip7212 | 5.00x | 4.83x | 4.75x |
| pbh_bundle_2_userops | 1.18x | 1.10x | 1.03x |
| pbh_spend_nullifier_hashes_2 | 1.95x | 1.33x | 1.07x |
| deposit_mint_transfer | 2.06x | 1.62x | 1.33x |

The columns answer different questions. The original picks the best of seven profiles after
repeating one transaction on a warm host. The last column is closer to a contract that the
host sees for the first time. With `keccak-cached` and a new host, the keccak workload is
4.33x. The new host is created outside the timer.

## Three options

| | Today | More fixtures | Generated search |
| :-- | :-- | :-- | :-- |
| Inputs | 8, fixed at compile time | 24, fixed at compile time | any block, or your own file |
| Visible defects found | 3 of 13 | 7 of 13 | 13 of 13 (12 before tuning) |
| On a mismatch | panic with two digests | name of the fixture | a small file that replays |
| Several transactions in a block | no | no | yes |

## When to change the decision

**Switch** the World Chain comparator to this one if both hold:

1. Someone else writes at least 10 visible defects, without reading `generate.rs`, and
   20,000 blocks find at least 80% of them and at least twice as many as the original does.
2. At least 100 captured World Chain Mainnet blocks replay with no unexplained divergence.

**Stay** with the original and add the fixtures if the search finds fewer than 60% of those
defects, or raises a false alarm that cannot be traced to a documented op-revm behaviour.

## Limits

- World Chain Mainnet at Jovian only. No type 4 (EIP-7702) transactions.
- PBH proof checks are not compared: op-revm has no counterpart.
- No captured Mainnet block has been run. Envelopes carry placeholder signatures.
- Senders are given, so signature recovery is outside the comparison.
- Measured on one shared x86-64 Linux machine. macOS and ARM were not tried.
