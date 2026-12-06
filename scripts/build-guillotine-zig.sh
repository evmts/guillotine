#!/usr/bin/env bash
# Build the minimal Guillotine Zig 0.17.1 DSL compiler (evmts/guillotine-zig@guillotine-dsl)
# from a fresh GitHub clone on Debian/Ubuntu Linux (e.g., Cloudflare Container / CI).
#
# Usage:
#   ./scripts/build-guillotine-zig.sh [--prefix /opt/guillotine-zig] [--optimize ReleaseFast|Debug]
set -euo pipefail

PREFIX="/tmp/guillotine-zig-out"
OPTIMIZE="ReleaseFast"
BRANCH="guillotine-dsl"
REPO="https://github.com/evmts/guillotine-zig.git"

while [ $# -gt 0 ]; do
    case "$1" in
        --prefix) PREFIX="$2"; shift 2 ;;
        --optimize) OPTIMIZE="$2"; shift 2 ;;
        --branch) BRANCH="$2"; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 1 ;;
    esac
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "=== [1/4] Downloading bootstrap Zig 0.17.1 ==="
mkdir -p "$WORK/boot-zig"
curl -fsSL https://ziglang.org/download/0.17.1/zig-x86_64-linux-0.17.1.tar.xz \
    | tar --no-same-owner -xJ --strip-components=1 -C "$WORK/boot-zig"
export PATH="$WORK/boot-zig:$PATH"

echo "=== [2/4] Cloning $REPO ($BRANCH) fresh ==="
git clone --depth 1 -b "$BRANCH" "$REPO" "$WORK/src"
cd "$WORK/src"

echo "=== [3/4] Running Guillotine DSL compiler & SMT verifier test suite ==="
zig build test-guillotine-dsl -Dversion-string=0.17.1-guillotine

echo "=== [4/4] Building zigcpp (LLVM 22) + forked Zig 0.17.1-guillotine ($OPTIMIZE) ==="
cmake -S "$WORK/src" -B "$WORK/cmake" -GNinja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_PREFIX_PATH=/usr/lib/llvm-22 \
    -DZIG_SHARED_LLVM=ON \
    -DZIG_VERSION=0.17.1-guillotine
cmake --build "$WORK/cmake" --target zigcpp -j"$(nproc)"

zig build \
    -Denable-llvm \
    -Dconfig_h="$WORK/cmake/config.h" \
    -Dversion-string=0.17.1-guillotine \
    -Doptimize="$OPTIMIZE" \
    -Dno-langref \
    --prefix "$PREFIX"

echo "Built $PREFIX/bin/zig: $("$PREFIX/bin/zig" version)"
