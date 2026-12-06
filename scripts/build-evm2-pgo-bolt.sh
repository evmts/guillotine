#!/usr/bin/env bash
# Build unmodified upstream alloy-rs/evm2 LLVM 23 JIT block runner with
# out-of-sample PGO and BOLT, Fat-LTO, nightly TCO, mimalloc, emptydb, and
# cold-started Keccak Cache 2^17 (default).
#
# Mirror of scripts/build-pgo-bolt.sh for evm2.
#
# Training bundle MUST NOT overlap the blocks you time (for example, train on
# mainnet 26,497,900..26,497,999 and time 26,498,000..26,498,999).
#
# Key design choices verified on AMD EPYC 7443P:
#   - Execution-focused PGO training (4 interp passes + 4 JIT passes without
#     draining the LLVM worker queue) prevents evm2-jit-codegen counters from
#     drowning out evm2's hot interpreter/state/host ProfileSummary thresholds.
#   - Balanced BOLT training (6 interp passes + 2 lightly-capped JIT passes
#     with JIT_WAIT_DRAIN=1 JIT_NORMAL_EXIT=1) lets llvm-bolt optimize both
#     evm2 execution and hot libLLVM paths while keeping evm2 first in .text.hot.
#   - mimalloc isolates executing-core allocations from the 4 LLVM worker threads.
#   - Generic x86-64 Rust codegen (-C opt-level=3) is used by default on Linux
#     x86_64 because -C target-cpu=native regresses evm2 TCO ~3.5% on Zen 3;
#     override via BASE_RUSTFLAGS="-C opt-level=3 -C target-cpu=native".
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: scripts/build-evm2-pgo-bolt.sh --train <bundle.json> --llvm <LLVM23 prefix> [options]

  --train <bundle.json>   Out-of-sample blocks used only for profiling (required).
  --llvm <prefix>         LLVM 23 install prefix (contains bin/llvm-bolt, bin/merge-fdata,
                          bin/llvm-config, lib/) (default: $LLVM_SYS_231_PREFIX).
  --out <dir>             Output directory (default: bench/blocks/bin/evm2-pgo-bolt).
  --toolchain <tc>        Rust nightly toolchain with explicit_tail_calls (default: nightly).
  --allocator <name>      mimalloc (default) | jemalloc | system.
  --kc-log2 <n>           Keccak cache log2 size during training (default: 17; 0 disables).
  --no-bolt               Build OOS PGO binary only (works on macOS too).

Environment:
  BASE_RUSTFLAGS   Base rustflags for both PGO stages (default: "-C opt-level=3")
  EXTRA_RUSTFLAGS  Extra linker flags (e.g. "-L native=/path/to/syslibs")
  BOLT_FLAGS       Replaces default llvm-bolt optimization flags
EOF
}

train=""
llvm_prefix="${LLVM_SYS_231_PREFIX:-}"
out="bench/blocks/bin/evm2-pgo-bolt"
toolchain="nightly"
allocator="mimalloc"
kc_log2="17"
do_bolt=1

while [ $# -gt 0 ]; do
    case "$1" in
        --train) train="$2"; shift 2 ;;
        --llvm) llvm_prefix="$2"; shift 2 ;;
        --out) out="$2"; shift 2 ;;
        --toolchain) toolchain="$2"; shift 2 ;;
        --allocator) allocator="$2"; shift 2 ;;
        --kc-log2) kc_log2="$2"; shift 2 ;;
        --no-bolt) do_bolt=0; shift ;;
        -h | --help) usage; exit 0 ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

fail() { echo "build-evm2-pgo-bolt: $*" >&2; exit 1; }

[ -n "$train" ] || { usage >&2; exit 2; }
[ -f "$train" ] || fail "training bundle not found: $train"
[ -n "$llvm_prefix" ] || fail "--llvm <LLVM 23 prefix> or LLVM_SYS_231_PREFIX is required"
[ -d "$llvm_prefix" ] || fail "LLVM prefix not found: $llvm_prefix"
[ -f bench/blocks/runners/evm2-jit/Cargo.toml ] || fail "run from the Guillotine repository root"
if [ "$do_bolt" = 1 ] && [ "$(uname -s)" != Linux ]; then
    fail "llvm-bolt requires Linux ELF binaries (pass --no-bolt on macOS)"
fi

sysroot=$(rustc +"$toolchain" --print sysroot) || fail "rustc +$toolchain not available"
profdata=$(find "$sysroot/lib/rustlib" -name llvm-profdata -type f | head -n 1)
[ -x "$profdata" ] || fail "llvm-profdata not found in $toolchain (install llvm-tools component)"

bolt="$llvm_prefix/bin/llvm-bolt"
merge_fdata="$llvm_prefix/bin/merge-fdata"
if [ "$do_bolt" = 1 ]; then
    [ -x "$bolt" ] || fail "llvm-bolt not found in $llvm_prefix/bin"
    [ -x "$merge_fdata" ] || fail "merge-fdata not found in $llvm_prefix/bin"
fi

train=$(realpath "$train")
mkdir -p "$out"
out=$(realpath "$out")
work="$out/work"
rm -rf "$work" "$out/bin"
mkdir -p "$work/profraw" "$work/bolt" "$out/bin" "$out/logs"

feats="emptydb"
[ "$kc_log2" != "0" ] && feats="$feats kc"
case "$allocator" in
    mimalloc) feats="$feats mimalloc" ;;
    jemalloc) feats="$feats jemalloc" ;;
    system) ;;
    *) fail "invalid --allocator: $allocator (expected mimalloc|jemalloc|system)" ;;
esac

base_rf="${BASE_RUSTFLAGS:--C opt-level=3}"
extra_rf="${EXTRA_RUSTFLAGS:-}"
export LLVM_SYS_231_PREFIX="$llvm_prefix"
export CARGO_PROFILE_RELEASE_OPT_LEVEL=3
export CARGO_PROFILE_RELEASE_LTO=fat
export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1
export CARGO_PROFILE_RELEASE_PANIC=abort
export EVM2_DISPATCH_BACKEND=tco

runner_dir="$(realpath bench/blocks/runners/evm2-jit)"
step() { printf '\n== %s\n' "$*"; }

step "1/4 PGO-gen build (+$toolchain, Fat-LTO, TCO, features: $feats)"
(
    cd "$runner_dir"
    CARGO_TARGET_DIR="$work/target-gen" \
        RUSTFLAGS="$base_rf $extra_rf -Cprofile-generate=$work/profraw -C llvm-args=-vp-counters-per-site=16" \
        cargo +"$toolchain" build --release --no-default-features --features "$feats profgen" \
        > "$out/logs/build-gen.log" 2>&1
) || fail "PGO-gen build failed, see $out/logs/build-gen.log"
gen_bin="$work/target-gen/release/blocks-evm2-jit"

step "2/4 Execution-focused OOS PGO training on $(basename "$train")"
LLVM_PROFILE_FILE="$work/profraw/interp_%m_%p.profraw" \
    FABLE_KC_LOG2="$kc_log2" FABLE_FORK_DISCOVERY=0 \
    JIT_DISABLE=1 JIT_NORMAL_EXIT=1 \
    "$gen_bin" --bundle "$train" --iterations 3 --warmup 0 > "$out/logs/train-pgo-interp.log" 2>&1 ||
    fail "PGO interpreter training failed, see $out/logs/train-pgo-interp.log"
grep "exact receipts" "$out/logs/train-pgo-interp.log" | tail -n 1

LLVM_PROFILE_FILE="$work/profraw/jit_%m_%p.profraw" \
    FABLE_KC_LOG2="$kc_log2" FABLE_FORK_DISCOVERY=0 \
    JIT_WORKERS=4 JIT_THRESHOLD=128 JIT_WORKER_QCAP=16 JIT_DRAIN_US=1000 \
    JIT_CHAN_CAP=131072 JIT_MAX_DRAIN=131072 JIT_RECYCLE=0 JIT_NO_IDLE_EVICT=1 JIT_OPT=default \
    "$gen_bin" --bundle "$train" --iterations 3 --warmup 0 > "$out/logs/train-pgo-jit.log" 2>&1 ||
    fail "PGO JIT training failed, see $out/logs/train-pgo-jit.log"
grep "exact receipts" "$out/logs/train-pgo-jit.log" | tail -n 1

"$profdata" merge -o "$out/merged.profdata" "$work/profraw"/*.profraw
rm -rf "$work/target-gen"

step "3/4 PGO-use build (+ --emit-relocs on Linux)"
relocs_flag=""
[ "$do_bolt" = 1 ] && relocs_flag="-C link-arg=-Wl,--emit-relocs"
(
    cd "$runner_dir"
    CARGO_TARGET_DIR="$work/target-pgo" \
        RUSTFLAGS="$base_rf $extra_rf -Cprofile-use=$out/merged.profdata $relocs_flag" \
        cargo +"$toolchain" build --release --no-default-features --features "$feats" \
        > "$out/logs/build-pgo.log" 2>&1
) || fail "PGO-use build failed, see $out/logs/build-pgo.log"
cp "$work/target-pgo/release/blocks-evm2-jit" "$out/bin/blocks-evm2-jit-pgo"
rm -rf "$work/target-pgo"

if [ "$do_bolt" = 1 ]; then
    step "4/4 Balanced OOS BOLT instrument + train + optimize"
    "$bolt" "$out/bin/blocks-evm2-jit-pgo" -instrument -o "$work/bolt/inst" \
        --instrumentation-file="$work/bolt/prof" --instrumentation-file-append-pid \
        > "$out/logs/bolt-inst.log" 2>&1 || fail "llvm-bolt -instrument failed"

    FABLE_KC_LOG2="$kc_log2" FABLE_FORK_DISCOVERY=0 \
        JIT_DISABLE=1 JIT_NORMAL_EXIT=1 \
        "$work/bolt/inst" --bundle "$train" --iterations 5 --warmup 0 > "$out/logs/train-bolt-interp.log" 2>&1 ||
        fail "BOLT interpreter training failed"
    grep "exact receipts" "$out/logs/train-bolt-interp.log" | tail -n 1

    FABLE_KC_LOG2="$kc_log2" FABLE_FORK_DISCOVERY=0 \
        JIT_WORKERS=4 JIT_THRESHOLD=256 JIT_WORKER_QCAP=4 JIT_DRAIN_US=1000 \
        JIT_CHAN_CAP=131072 JIT_MAX_DRAIN=131072 JIT_RECYCLE=0 JIT_NO_IDLE_EVICT=1 JIT_OPT=default \
        JIT_WAIT_DRAIN=1 JIT_NORMAL_EXIT=1 \
        "$work/bolt/inst" --bundle "$train" --iterations 1 --warmup 0 > "$out/logs/train-bolt-jit.log" 2>&1 ||
        fail "BOLT JIT training failed"
    grep "exact receipts" "$out/logs/train-bolt-jit.log" | tail -n 1

    "$merge_fdata" "$work/bolt"/prof*.fdata -o "$out/bolt.fdata" > "$out/logs/bolt-merge.log" 2>&1
    bolt_flags="${BOLT_FLAGS:--reorder-blocks=ext-tsp -reorder-functions=cdsort -split-functions -split-all-cold -icf=1 -use-gnu-stack -dyno-stats}"
    # shellcheck disable=SC2086
    "$bolt" "$out/bin/blocks-evm2-jit-pgo" -o "$out/bin/blocks-evm2-jit-pgo-bolt" \
        -data="$out/bolt.fdata" $bolt_flags > "$out/logs/bolt-opt.log" 2>&1 || fail "llvm-bolt failed"
    grep -E "executed instructions|taken branches|splitting separates" "$out/logs/bolt-opt.log" | sed 's/^ */   /'
fi

rm -rf "$work"
printf '\nBuilt:\n'
ls -lh "$out/bin"
