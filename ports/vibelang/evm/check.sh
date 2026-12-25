#!/bin/bash
# Builds the port for both targets and runs every check. Exits 1 when one fails.
# usage: check.sh <compiler> <native compiler> <oracle> <cases dir> [fixtures dir]
#   compiler         the pinned `vibelang` binary (README.md, "Toolchain")
#   native compiler  the same with the native emitter patch
#   oracle           vibe-oracle, the Zig engines (oracle/oracle.zig)
#   cases dir        *.case files, as the generators in oracle/ write them
#   fixtures dir     fixtures/ of ethereum/execution-spec-tests v5.1.0
# JOBS engines run at a time (default 2). OUT keeps the build (default a new directory).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd) tsc=$1 native=$2 oracle=$3 cases=$4 fixtures=${5:-}
jobs=${JOBS:-2} out=${OUT:-$(mktemp -d)} bad=0
export oracle out CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$out/cargo}
mkdir -p "$out" || exit 1
out=$(cd "$out" && pwd) || exit 1
cases=$(cd "$cases" && pwd) || exit 1
if [ -n "$fixtures" ]; then fixtures=$(cd "$fixtures" && pwd) || exit 1; fi
cd "$here" || exit 1
fail() { echo "FAILED $1"; bad=1; }

"$tsc" lint -p tsconfig.json > "$out/lint.log" 2>&1 & lint=$!
"$tsc" aot engine.vibe -o "$out/engine-bun" > "$out/bun.log" 2>&1 & bun=$!
(native/build.sh "$native" "$out/engine-native" "$out/n1" && native/build.sh "$native" "$out/tests-native" "$out/n2" tests.vibe) > "$out/native.log" 2>&1 & nat=$!
wait $lint || fail "lint: $out/lint.log"
wait $bun || fail "Bun build: $out/bun.log"
"$tsc" aot tests.vibe -o "$out/tests-bun" > "$out/tests.log" 2>&1 || fail "Bun build of the tests: $out/tests.log"
wait $nat || fail "native build: $out/native.log"
[ $bad = 0 ] || exit 1

for t in bun native; do "$out/tests-$t" || fail "unit tests, $t"; done
node parity.mjs || fail "parity.json"
[ "$(z3 oracle/check-frames.smt2)" = "$(printf 'unsat\nunsat\nunsat')" ] || fail "SMT model checks"

# Every case must print the same on the Zig engines and on both targets.
one() {
  c=$1
  b=$(mktemp -d "$out/case.XXXXXXXX") || { echo "FAILED scratch for $c"; return; }
  b=${b##*/}/result
  # A case may bring its expected output from another implementation.
  if [ -f "${c%.case}.want" ]; then cp "${c%.case}.want" "$out/$b.zig"
  else "$oracle" run "$c" > "$out/$b.zig" 2> "$out/$b.zig.err"; fi || { echo "FAILED $c ($b) oracle failed"; return; }
  [ -s "$out/$b.zig" ] || { echo "FAILED $c produced no oracle output"; return; }
  for t in bun native; do
    "$out/engine-$t" run "$c" > "$out/$b.$t" 2> "$out/$b.$t.err" && cmp -s "$out/$b.zig" "$out/$b.$t" || { echo "FAILED $c ($b) on $t"; return; }
  done
  echo "same $(wc -l < "$out/$b.zig")"
  rm -f "$out/$b".{zig,bun,native}* && rmdir "$out/${b%/*}"
}
export -f one
find "$cases" -name '*.case' -print0 | xargs -0 -P"$jobs" -I{} bash -c 'one "$1"' _ '{}' > "$out/cases.log" || fail "case runner"
grep -q '^same ' "$out/cases.log" || fail "no passing differential cases"
grep FAILED "$out/cases.log" && bad=1
awk '/^same/ { n++; l += $2 } END { print n + 0 " cases the same on the reference, Bun and native, " l + 0 " lines" }' "$out/cases.log"

if [ -n "$fixtures" ]; then
  node oracle/headers.mjs "$fixtures/blockchain_tests" "$out/headers" || fail "changed headers: no cases"
  for t in bun native; do
    "$out/engine-$t" run "$out/headers.case" | cmp - "$out/headers.want" || fail "changed headers, $t: $out/headers.want"
    node oracle/eest.mjs "$fixtures/state_tests" "$out/engine-$t" "" "$jobs" | cut -c1-600 | tee "$out/eest-$t.log" | tail -4
    [ "${PIPESTATUS[0]}" = 0 ] || fail "state tests, $t: $out/eest-$t.log"
    node oracle/blocks.mjs "$fixtures/blockchain_tests" "$out/engine-$t" "" "$jobs" | cut -c1-600 | tee "$out/blocks-$t.log" | tail -5
    [ "${PIPESTATUS[0]}" = 0 ] || fail "blockchain tests, $t: $out/blocks-$t.log"
    node oracle/rawblocks.mjs "$fixtures/blockchain_tests" "$out/engine-$t" "" "$jobs" | cut -c1-600 | tee "$out/raw-$t.log" | tail -5
    [ "${PIPESTATUS[0]}" = 0 ] || fail "raw blocks, $t: $out/raw-$t.log"
  done
fi
[ $bad = 0 ] && echo "all checks passed"
exit $bad
