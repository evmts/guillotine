#!/bin/sh
# Builds the runner, the revm oracle and the corpus from pinned public sources.
#   sh scripts/build.sh WORK_DIR     needs: curl tar python3 cargo cc sha256sum, Zig 0.17.1 on PATH
# Engine sources are used exactly as archived; only the compare runner's main.zig
# is replaced by runner/main.zig in the extracted copy.
set -eu

sha=b3ceefa75f953820689e2cd2aa8bbbe917d2c387
archive_sha256=d15ea444d663e6ff6d12b55c2e96388623851306898a171d6a6664b4bb9f98ce
here=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
mkdir -p "$1/src" "$1/cache"
work=$(CDPATH= cd -- "$1" && pwd)
[ "$(zig version)" = 0.17.1 ] || { echo "Zig 0.17.1 is required" >&2; exit 1; }

if [ ! -f "$work/src/build.zig" ]; then
  curl -fsSL -o "$work/src.tgz" "https://codeload.github.com/evmts/guillotine/tar.gz/$sha"
  echo "$archive_sha256  $work/src.tgz" | sha256sum -c -
  tar xzf "$work/src.tgz" -C "$work/src" --strip-components=1
fi
cp "$here/runner/main.zig" "$work/src/bench/compare/runners/guillotine/main.zig"

# A build script in the tree's Rust workspace downloads the solc release list.
# This is the official mirror of the same file; no compiler is downloaded.
[ -f "$work/solc-list.json" ] || curl -fsSL -o "$work/solc-list.json" \
  https://raw.githubusercontent.com/ethereum/solc-bin/gh-pages/linux-amd64/list.json

cd "$work/src"
# --system: use the vendored zig-pkg/ and never fetch.
SVM_RELEASES_LIST_JSON="$work/solc-list.json" \
  zig build bench-compare-fast-build -Doptimize=ReleaseFast --prefix "$work/out" --system "$work/src/zig-pkg"
cargo build --release --locked --manifest-path bench/compare/runners/rust-revm/Cargo.toml

runner="$work/out/bin/guillotine-compare-fast"
corpus="$here/scripts/corpus.py"
python3 "$corpus" candidates --guillotine "$work/src" --cache "$work/cache" --out "$work/candidates.json"
"$runner" probe --corpus "$work/candidates.json" > "$work/probe.jsonl"
"$runner" check --corpus "$work/candidates.json" > "$work/timing.jsonl"
python3 "$corpus" select --candidates "$work/candidates.json" --probe "$work/probe.jsonl" \
  --timing "$work/timing.jsonl" --out "$work/corpus.json" --manifest "$here/corpus.manifest.json"
echo "runner: $runner"
echo "revm:   $work/src/bench/compare/runners/rust-revm/target/release/compare-revm"
echo "corpus: $work/corpus.json"
