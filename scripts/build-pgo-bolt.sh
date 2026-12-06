#!/usr/bin/env bash
# Build guillotine-bench-blocks with LLVM PGO and BOLT, trained out of sample.
#
# Zig 0.17.1 has no -fprofile-generate / -fprofile-use, so this script drives
# an external LLVM toolchain around `zig build`:
#
#   1. zig build -Dbench-emit-relocs        stock binary; then the same compile
#      command with --verbose-llvm-bc       Zig's UNOPTIMIZED LLVM bitcode
#   2. clang -O3 -fprofile-generate <bitcode>                 instrumented object
#      zig build -Dbench-blocks-object -Dbench-profile-runtime    Zig links it with the usual native libraries
#   3. run the instrumented binary on the TRAINING bundle (interpreter + JIT), llvm-profdata merge
#   4. clang -O3 -fprofile-use <bitcode>, zig build -Dbench-blocks-object -Dbench-emit-relocs   PGO binary
#   5. llvm-bolt -instrument, run on the TRAINING bundle again, llvm-bolt -data   PGO+BOLT binary
#   6. replay the training bundle with every binary and require exact receipt parity
#
# Why unoptimized bitcode: `-femit-llvm-bc` gives the module after Zig's own
# LLVM 22 -O3 run. Optimizing that a second time is unsafe. It contains nested
# llvm.lifetime.start/end pairs on one alloca (for example the nested-call
# `Frame` in `executeNestedCallCode`), and after profile-guided relayout LLVM's
# stack coloring gave that frame and the JIT context the same stack slot: the
# JIT replay crashed. The frontend bitcode has no lifetime markers, so one
# LLVM version makes every optimization decision. See docs/performance/PGO-BOLT.md.
#
# The training bundle must not overlap the blocks you time. The numbers in
# docs/performance/PGO-BOLT.md train on mainnet 26,497,900..26,497,999 and time
# 26,498,000..26,498,999.
#
# Linux only (llvm-bolt rewrites ELF). Needs zig 0.17.1, cargo, python3, and an
# LLVM release at least as new as the one inside Zig (Zig 0.17.1 emits LLVM 22
# bitcode; the official LLVM 23.1.7 Linux tarball is tested). Run it from the
# repository root; the path must not contain spaces.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: scripts/build-pgo-bolt.sh --train <bundle.json> [options] [-- <zig build args>]

  --train <bundle.json>   Blocks used only for profiling (required). Fetch a
                          range with `node bench/blocks/fetch.mjs`.
  --llvm <dir>            LLVM bin directory with clang, llvm-profdata, llvm-bolt
                          and merge-fdata (default: $LLVM_BIN, then $PATH).
  --out <dir>             Output directory (default: zig-out/pgo-bolt).
  --jit-threshold <n>     Hot threshold of the JIT training run (default: 256).
  --no-jit-training       Train the interpreter only.
  --bolt-only             Also produce stock+BOLT (no PGO) for A/B comparison.
  -- <args>               Passed to every `zig build`, for example
                          -Dbench-keccak-cache=true or -Dcpu=x86_64_v3.

Environment:
  ZIG          zig executable (default: zig)
  PGO_CFLAGS   extra clang flags for both PGO compiles
  BOLT_FLAGS   replaces the default llvm-bolt optimization flags

Outputs in <out>/bin:
  guillotine-bench-blocks-stock      ReleaseFast, as `zig build bench-blocks-build`
  guillotine-bench-blocks-pgo        + PGO
  guillotine-bench-blocks-pgo-bolt   + PGO + BOLT   (the one to ship)
  guillotine-bench-blocks-bolt       stock + BOLT   (only with --bolt-only)
EOF
}

train=""
llvm="${LLVM_BIN:-}"
out="zig-out/pgo-bolt"
threshold=256
jit_training=1
bolt_only=0
zig_args=()
while [ $# -gt 0 ]; do
    case "$1" in
        --train) train="$2"; shift 2 ;;
        --llvm) llvm="$2"; shift 2 ;;
        --out) out="$2"; shift 2 ;;
        --jit-threshold) threshold="$2"; shift 2 ;;
        --no-jit-training) jit_training=0; shift ;;
        --bolt-only) bolt_only=1; shift ;;
        -h | --help) usage; exit 0 ;;
        --) shift; zig_args=("$@"); break ;;
        *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

fail() { echo "build-pgo-bolt: $*" >&2; exit 1; }

[ -n "$train" ] || { usage >&2; exit 2; }
[ -f "$train" ] || fail "training bundle not found: $train"
[ "$(uname -s)" = Linux ] || fail "llvm-bolt rewrites ELF binaries; run this on Linux"
[ -f build.zig ] && [ -f bench/bench_step.zig ] || fail "run from the Guillotine repository root"

zig="${ZIG:-zig}"
tool() {
    if [ -n "$llvm" ]; then
        [ -x "$llvm/$1" ] || fail "$llvm/$1 not found"
        echo "$llvm/$1"
    else
        command -v "$1" || fail "$1 not found; pass --llvm <dir>"
    fi
}
clang=$(tool clang)
profdata=$(tool llvm-profdata)
bolt=$(tool llvm-bolt)
merge_fdata=$(tool merge-fdata)
command -v "$zig" >/dev/null || fail "$zig not found; set ZIG"
command -v python3 >/dev/null || fail "python3 not found"
runtime="$("$clang" --print-runtime-dir)/libclang_rt.profile.a"
[ -f "$runtime" ] || fail "profile runtime not found: $runtime"

train=$(realpath "$train")
mkdir -p "$out"
out=$(realpath "$out")
work="$out/work"
rm -rf "$work" "$out/bin"
mkdir -p "$work" "$out/bin" "$out/logs"
name=guillotine-bench-blocks

step() { printf '\n== %s\n' "$*"; }

# zig_build <prefix> <args...>: one `zig build bench-blocks-build` into its own prefix.
# Default to -Doptimize=ReleaseFast so every C/Rust dependency (blst, c-kzg-4844,
# bn254_wrapper) builds optimized unless the caller explicitly overrides -Doptimize=.
zig_build() {
    local prefix="$1"
    shift
    local has_opt=0 arg
    for arg in "$@" ${zig_args[@]+"${zig_args[@]}"}; do
        case "$arg" in
            -Doptimize=*) has_opt=1 ;;
        esac
    done
    if [ "$has_opt" = 0 ]; then
        "$zig" build bench-blocks-build -Doptimize=ReleaseFast --prefix "$prefix" "$@" ${zig_args[@]+"${zig_args[@]}"}
    else
        "$zig" build bench-blocks-build --prefix "$prefix" "$@" ${zig_args[@]+"${zig_args[@]}"}
    fi
}

# replay <binary> <label> <runner args...>: run the training bundle and require
# that every transaction matches the mainnet receipt (status and gas).
replay() {
    local binary="$1" label="$2"
    shift 2
    local json="$work/replay.json"
    rm -f "$json"
    "$binary" --bundle "$train" --iterations "${ITERATIONS:-1}" --warmup 0 --json "$json" "$@" > "$out/logs/replay-$label.log" 2>&1 ||
        fail "$label: replay failed, see $out/logs/replay-$label.log"
    python3 - "$json" "$label" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
ok = d["exact_matches"] == d["transactions"] > 0 and d["actual_gas_total"] == d["expected_gas_total"]
print(f"   {sys.argv[2]}: parity {d['exact_matches']}/{d['transactions']}, cold {d['cold_ms']:.0f} ms")
sys.exit(0 if ok else 1)
EOF
}

# train_runs <binary> <label>: the workloads both profilers see. Two passes per
# run cover the cold dispatch cache and the fully cached steady state; the JIT
# run covers Tier 2 compilation and the native-code bridge.
train_runs() {
    local binary="$1" label="$2"
    ITERATIONS=2 replay "$binary" "$label-interpreter"
    if [ "$jit_training" = 1 ]; then
        ITERATIONS=2 replay "$binary" "$label-jit" --jit --jit-threshold "$threshold"
    fi
}

# -Wno-override-module: clang reports that it replaces Zig's target triple
# spelling with its own. Function attributes carry the CPU and features, so
# code generation still targets what Zig selected.
cflags=(-O3 -c -fPIE -ffunction-sections -Wno-override-module)
# shellcheck disable=SC2206
[ -z "${PGO_CFLAGS:-}" ] || cflags+=($PGO_CFLAGS)

step "1/6 stock ReleaseFast build and unoptimized LLVM bitcode"
# `zig build` cannot pass --verbose-llvm-bc, so take the exact `zig build-exe`
# command that the build system runs (it is printed even when the step is
# cached) and run it again to write the frontend bitcode instead of a binary.
zig_build "$work/stock" -Dbench-emit-relocs=true --verbose 2> "$out/logs/zig-build-stock.log" ||
    fail "zig build failed, see $out/logs/zig-build-stock.log"
cp "$work/stock/bin/$name" "$out/bin/$name-stock"
command_line=$(grep -E "^info\(verbose\): .* build-exe .* --name $name( |\$)" "$out/logs/zig-build-stock.log" | tail -n 1 |
    sed -e 's/^info(verbose): //' -e 's/ --listen=-//' -e 's/ --emit-relocs//')
[ -n "$command_line" ] || fail "no build-exe command for $name in $out/logs/zig-build-stock.log"
bitcode="$work/$name.bc"
read -r -a compile <<< "$command_line"
"${compile[@]}" -fno-emit-bin --verbose-llvm-bc="$bitcode" 2> "$out/logs/zig-bitcode.log" ||
    fail "zig build-exe --verbose-llvm-bc failed, see $out/logs/zig-bitcode.log"
[ -s "$bitcode" ] || fail "zig did not write $bitcode"

step "2/6 instrumented build (clang -fprofile-generate)"
# The default of two value-profile counters per site runs out on the opcode
# dispatch sites; sixteen records every indirect-call target that matters.
"$clang" "${cflags[@]}" -fprofile-generate -mllvm -vp-counters-per-site=16 "$bitcode" -o "$work/generate.o" 2> "$out/logs/clang-generate.log" ||
    fail "clang -fprofile-generate failed, see $out/logs/clang-generate.log"
zig_build "$work/generate" -Dbench-blocks-object="$work/generate.o" -Dbench-profile-runtime="$runtime"

step "3/6 PGO training on $(basename "$train")"
LLVM_PROFILE_FILE="$work/profraw/%p.profraw" train_runs "$work/generate/bin/$name" pgo-train
"$profdata" merge -o "$out/merged.profdata" "$work"/profraw/*.profraw

step "4/6 optimized build (clang -fprofile-use)"
"$clang" "${cflags[@]}" -fprofile-use="$out/merged.profdata" "$bitcode" -o "$work/use.o" 2> "$out/logs/clang-use.log" ||
    fail "clang -fprofile-use failed, see $out/logs/clang-use.log"
zig_build "$work/use" -Dbench-blocks-object="$work/use.o" -Dbench-emit-relocs=true
cp "$work/use/bin/$name" "$out/bin/$name-pgo"

# bolt_optimize <input with relocations> <output> <label>
bolt_optimize() {
    local input="$1" output="$2" label="$3"
    local dir="$work/bolt-$label"
    mkdir -p "$dir"
    cp "$input" "$dir/input"
    # Zig symbol names embed comptime configuration such as `.cold_sload_cost`;
    # llvm-bolt reads ".cold" as a split-function fragment and aborts.
    python3 scripts/bolt-sanitize-symbols.py "$dir/input"
    "$bolt" "$dir/input" -instrument -o "$dir/instrumented" \
        --instrumentation-file="$dir/profile" -instrumentation-file-append-pid > "$out/logs/bolt-instrument-$label.log" 2>&1 ||
        fail "llvm-bolt -instrument failed, see $out/logs/bolt-instrument-$label.log"
    train_runs "$dir/instrumented" "bolt-train-$label"
    "$merge_fdata" "$dir"/profile.*.fdata -o "$out/$label.fdata" 2>> "$out/logs/bolt-instrument-$label.log"
    # shellcheck disable=SC2086
    "$bolt" "$dir/input" -o "$output" -data="$out/$label.fdata" $bolt_flags > "$out/logs/bolt-optimize-$label.log" 2>&1 ||
        fail "llvm-bolt failed, see $out/logs/bolt-optimize-$label.log"
    grep -E "executed instructions|taken branches|have non-empty execution profile" "$out/logs/bolt-optimize-$label.log" | sed 's/^ */   /'
}
bolt_flags="${BOLT_FLAGS:--reorder-blocks=ext-tsp -reorder-functions=cdsort -split-functions -split-all-cold -icf=1 -use-gnu-stack -dyno-stats}"

step "5/6 BOLT on the PGO binary"
bolt_optimize "$out/bin/$name-pgo" "$out/bin/$name-pgo-bolt" pgo-bolt
if [ "$bolt_only" = 1 ]; then
    step "5/6 BOLT on the stock binary"
    bolt_optimize "$out/bin/$name-stock" "$out/bin/$name-bolt" bolt
fi

step "6/6 receipt parity on the training bundle"
for binary in "$out/bin/$name"-*; do
    label=$(basename "$binary")
    replay "$binary" "$label-interpreter"
    replay "$binary" "$label-jit" --jit --jit-threshold "$threshold"
done
rm -rf "$work"

printf '\nBuilt:\n'
ls -l "$out/bin"
printf '\nTime them on blocks the profile never saw, for example:\n  %s --bundle <timed-bundle.json> --warmup 1 --iterations 3\n' "$out/bin/$name-pgo-bolt"
