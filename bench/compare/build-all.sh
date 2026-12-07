#!/usr/bin/env bash
set -euo pipefail

# Builds all cross-EVM benchmark runners from pinned revisions in bench/compare/versions.json.
# Run from the repository root: ./bench/compare/build-all.sh

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$ROOT/../.." && pwd)"
BIN_DIR="$ROOT/bin"
mkdir -p "$BIN_DIR" "$ROOT/.cache"

ZIG_BIN="${ZIG_BIN:-$(command -v zig)}"
if [ -x "$HOME/.zvm/0.17.1/zig" ]; then
  ZIG_BIN="$HOME/.zvm/0.17.1/zig"
fi

echo "==> [1/8] Fetching/normalizing canonical workloads"
node "$ROOT/fetch-workloads.mjs"

echo "==> [2/8] Building Guillotine (Zig ReleaseFast)"
(cd "$REPO_ROOT" && "$ZIG_BIN" build bench-compare-build -Doptimize=ReleaseFast)

echo "==> [3/8] Building evm2 stable and nightly interpreters"
evm2_status=0
node "$ROOT/../build-evm2.mjs" compare || evm2_status=$?

# LLVM JIT defaults to nightly TCO + evm2/nightly + Fat-LTO + non-portable fast precompiles + mimalloc (override with EVM2_JIT_TOOLCHAIN).
LLVM23_PREFIX="${LLVM_SYS_231_PREFIX:-/opt/homebrew/opt/llvm}"
if [ -d "$LLVM23_PREFIX" ]; then
  EVM2_JIT_TOOLCHAIN="${EVM2_JIT_TOOLCHAIN:-nightly-2026-12-03}"
  if ! rustup toolchain list 2>/dev/null | grep -q "^${EVM2_JIT_TOOLCHAIN}"; then
    if rustup toolchain list 2>/dev/null | grep -q "^nightly"; then
      EVM2_JIT_TOOLCHAIN="nightly"
    else
      EVM2_JIT_TOOLCHAIN="1.100.1"
    fi
  fi
  EVM2_JIT_DISPATCH="${EVM2_JIT_DISPATCH:-$([ "$EVM2_JIT_TOOLCHAIN" = "1.100.1" ] && echo auto || echo tco)}"
  EVM2_JIT_FEATURES="$([ "$EVM2_JIT_TOOLCHAIN" = "1.100.1" ] && echo jit || echo jit,nightly)"
  LLVM_SYS_231_PREFIX="$LLVM23_PREFIX" EVM2_DISPATCH_BACKEND="$EVM2_JIT_DISPATCH" \
    CARGO_PROFILE_RELEASE_OPT_LEVEL=3 CARGO_PROFILE_RELEASE_LTO=fat \
    CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 CARGO_PROFILE_RELEASE_PANIC=abort \
    RUSTFLAGS="${RUSTFLAGS:--C target-cpu=native}" \
    cargo +"$EVM2_JIT_TOOLCHAIN" build --release --locked --no-default-features --features "$EVM2_JIT_FEATURES" \
      --target-dir "$ROOT/runners/rust-evm2/target/jit" --manifest-path "$ROOT/runners/rust-evm2/Cargo.toml"
  cp "$ROOT/runners/rust-evm2/target/jit/release/compare-evm2" "$BIN_DIR/compare-evm2-jit"
fi

echo "==> [4/8] Building bluealloy/revm"
RUSTFLAGS="-C target-cpu=native" \
  cargo build --release --manifest-path "$ROOT/runners/rust-revm/Cargo.toml"
cp "$ROOT/runners/rust-revm/target/release/compare-revm" "$BIN_DIR/compare-revm"
rm -rf "$ROOT/runners/rust-revm/target"

echo "==> [5/8] Building lambdaclass/ethrex (ethrex-levm)"
RUSTFLAGS="-C target-cpu=native" \
  cargo build --release --manifest-path "$ROOT/runners/rust-ethrex/Cargo.toml"
cp "$ROOT/runners/rust-ethrex/target/release/compare-ethrex" "$BIN_DIR/compare-ethrex"
rm -rf "$ROOT/runners/rust-ethrex/target"

echo "==> [6/8] Building ipsilon/evmone (Advanced + Baseline)"
if [ ! -f "$ROOT/.cache/evmone/CMakeLists.txt" ]; then
  mkdir -p "$ROOT/.cache/evmone"
  curl -fsSL "https://github.com/ipsilon/evmone/archive/ba22a659174e.tar.gz" \
    | tar -xz --strip-components=1 -C "$ROOT/.cache/evmone"
fi
cmake -S "$ROOT/.cache/evmone" -B "$ROOT/.cache/evmone/build" \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=OFF \
  -DEVMONE_TOOLS=ON \
  -DEVMONE_TESTING=OFF \
  -DEVMONE_PRECOMPILES_LIBSECP256K1=ON \
  -DCMAKE_PROJECT_evmone_INCLUDE="$ROOT/runners/cpp-evmone/compare_target.cmake"
cmake --build "$ROOT/.cache/evmone/build" --target compare-evmone -j8
cp "$ROOT/.cache/evmone/build/compare-evmone" "$BIN_DIR/compare-evmone"
rm -rf "$ROOT/.cache/evmone/build"

echo "==> [7/8] Building Go runners (gevm + geth) and optional revmc (LLVM 22)"
(cd "$ROOT/runners/go-evms" && go build -o "$BIN_DIR/compare-gevm" ./cmd/gevm && go build -o "$BIN_DIR/compare-geth" ./cmd/geth)

LLVM22_PREFIX="${LLVM_SYS_221_PREFIX:-/opt/homebrew/opt/llvm@22}"
if [ -d "$LLVM22_PREFIX" ]; then
  PATH="$LLVM22_PREFIX/bin:$PATH" LLVM_SYS_221_PREFIX="$LLVM22_PREFIX" RUSTFLAGS="-C target-cpu=native" \
    cargo build --release --manifest-path "$ROOT/runners/rust-revmc/Cargo.toml"
  cp "$ROOT/runners/rust-revmc/target/release/compare-revmc" "$BIN_DIR/compare-revmc"
  rm -rf "$ROOT/runners/rust-revmc/target"
fi

echo "==> [8/8] Building cleverlang/clever-evm (interpreter; ARM64 JIT on Apple Silicon)"
"$ROOT/runners/c-clever/build.sh"

echo "==> All benchmark binaries built in $BIN_DIR and zig-out/bin/guillotine-compare"
exit "$evm2_status"
