#!/usr/bin/env bash
# Unified Lean 4 formal verification & Trail of Bits `writing-lean-proofs` gate runner.
#
# Usage:
#   scripts/verify-lean.sh [--all | --verify | --zean | --ethlib | --lint] [--style-lint]
#
# Guarantees:
#   1. Runs static proof hygiene (`scripts/check-lean-hygiene.py --stats`).
#   2. Builds requested Lean libraries with `lake build`, enforcing warnings-as-errors
#      (filtering only the upstream `EthLib` module-system migration hint).
#   3. Builds `GuillotineLint` (in `--all` / `--lint`), running `#guillotine_axiom_audit`
#      (exhaustive `Lean.collectAxioms` + vacuity anchors across all 4 libraries) and
#      `#guillotine_env_lint` (Batteries `simpNF`, `simpComm`, `synTaut`, instances).
#   4. When `--style-lint` is passed, runs all 11 Lean 4.35 core/extra linters plus
#      12 Mathlib style/correctness linters across every hand-authored Lean file.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HOME/.elan/bin:$PATH"

MODE="all"
STYLE_LINT=0

while [ $# -gt 0 ]; do
  case "$1" in
    --all) MODE="all" ;;
    --verify) MODE="verify" ;;
    --zean) MODE="zean" ;;
    --ethlib) MODE="ethlib" ;;
    --lint) MODE="lint" ;;
    --style-lint) STYLE_LINT=1 ;;
    -h|--help)
      sed -n '2,18p' "$0"
      exit 0
      ;;
    *)
      echo "verify-lean.sh: unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

cd "$REPO_ROOT"

echo "==> [1/3] Lean 4 static proof hygiene"
python3 scripts/check-lean-hygiene.py --stats

if [ "$MODE" = "zean" ] || [ "$MODE" = "all" ]; then
  if [ -n "${ZEAN_BIN:-}" ] && [ -n "${ZEAN_TOOLCHAIN:-}" ]; then
    echo "==> [zean] Verifying Zig 0.17.1 AIR correspondence (zean --check)"
    ev=$(mktemp -d)
    rmdir "$ev"
    trap 'rm -rf "$ev"' EXIT
    "$ZEAN_BIN" . --check --toolchain "$ZEAN_TOOLCHAIN" --evidence "$ev"
  fi
fi

case "$MODE" in
  verify) TARGETS=(GuillotineVerify GuillotineSpec) ;;
  zean)   TARGETS=(GuillotineZean GuillotineEthLib) ;;
  ethlib) TARGETS=(GuillotineEthLib) ;;
  lint)   TARGETS=(GuillotineLint) ;;
  all)    TARGETS=(GuillotineVerify GuillotineSpec GuillotineZean GuillotineEthLib GuillotineLint) ;;
esac

echo "==> [2/3] lake build ${TARGETS[*]}"
BUILD_LOG="$(mktemp)"
trap 'rm -f "$BUILD_LOG"' EXIT

set +e
(
  cd "$REPO_ROOT/verify/lean"
  lake build "${TARGETS[@]}"
) 2>&1 | tee "$BUILD_LOG"
BUILD_RC=${PIPESTATUS[0]}
set -e

if [ "$BUILD_RC" -ne 0 ]; then
  echo "verify-lean.sh: lake build FAILED (exit $BUILD_RC)" >&2
  exit "$BUILD_RC"
fi

# Enforce zero unexpected warnings across all built modules (including GuillotineEthLib,
# which cannot set -DwarningAsError=true directly solely because upstream EthLib uses Lean's
# module system and triggers an informational import hint on non-module importers).
UNEXPECTED_WARNINGS="$(
  grep -E '(^| )warning:' "$BUILD_LOG" \
    | grep -v 'which is designed for use with the module system; consider adding `module`' \
    || true
)"
if [ -n "$UNEXPECTED_WARNINGS" ]; then
  echo "verify-lean.sh: FAILED on unexpected Lean warnings:" >&2
  echo "$UNEXPECTED_WARNINGS" >&2
  exit 1
fi

if [ "$STYLE_LINT" -eq 1 ]; then
  echo "==> [3/3] Full 23-linter style & correctness sweep (core + Mathlib)"
  (
    cd "$REPO_ROOT/verify/lean"
    lake env python3 - <<'PY'
import glob, os, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

CORE_OPTS = [
    "-DwarningAsError=true",
    "-Dlinter.unusedVariables=true",
    "-Dlinter.unusedSimpArgs=true",
    "-Dlinter.deprecated=true",
    "-Dlinter.unnecessarySimpa=true",
    "-Dlinter.unnecessaryRwa=true",
    "-Dlinter.unusedRCasesPattern=true",
    "-Dlinter.tactic.unusedName=true",
    "-Dlinter.extra.unreachableTactic=true",
    "-Dlinter.extra.dupNamespace=true",
    "-Dlinter.extra.unusedDecidableInType=true",
    "-Dlinter.loopingSimpArgs=true",
]
MATHLIB_IMPORTS = """import Mathlib.Tactic.Linter.AuxLemma
import Mathlib.Tactic.Linter.DeprecatedSyntaxLinter
import Mathlib.Tactic.Linter.Multigoal
import Mathlib.Tactic.Linter.Style
import Mathlib.Tactic.Linter.UnusedInstancesInType
"""
MATHLIB_OPTS = [
    "-Dweak.linter.auxLemma=true",
    "-Dweak.linter.style.nativeDecide=true",
    "-Dweak.linter.style.native=true",
    "-Dweak.linter.style.admit=true",
    "-Dweak.linter.style.maxHeartbeats=true",
    "-Dweak.linter.style.multiGoal=true",
    "-Dweak.linter.style.setOption=true",
    "-Dweak.linter.style.show=true",
    "-Dweak.linter.style.missingEnd=true",
    "-Dweak.linter.style.openClassical=true",
    "-Dweak.linter.unusedDecidableInType=true",
    "-Dweak.linter.unusedFintypeInType=true",
]

files = sorted(
    glob.glob("GuillotineVerify/**/*.lean", recursive=True)
    + glob.glob("GuillotineSpec/**/*.lean", recursive=True)
    + glob.glob("GuillotineZean/**/*.lean", recursive=True)
    + glob.glob("GuillotineEthLib/**/*.lean", recursive=True)
    + glob.glob("GuillotineLint/**/*.lean", recursive=True)
    + ["GuillotineZean.lean", "GuillotineEthLib.lean", "GuillotineLint.lean"]
)
files = [f for f in files if not f.endswith("/Generated.lean")]

def check_file(path):
    with open(path, encoding="utf-8") as f:
        lines = f.readlines()
    last_imp = -1
    for i, line in enumerate(lines):
        if line.startswith("import "):
            last_imp = i
    if last_imp >= 0:
        content = "".join(lines[: last_imp + 1]) + "\n" + MATHLIB_IMPORTS + "".join(lines[last_imp + 1 :])
    else:
        content = MATHLIB_IMPORTS + "".join(lines)
    # GuillotineEthLib imports EthLib (module-system package), which emits an informational
    # import warning; inspect diagnostics directly instead of -DwarningAsError=true on EthLib.
    opts = list(CORE_OPTS)
    if path.startswith("GuillotineEthLib") or path.startswith("GuillotineLint"):
        opts = [o for o in opts if o != "-DwarningAsError=true"]
    with tempfile.NamedTemporaryFile("w", suffix=".lean", dir=".", delete=False, encoding="utf-8") as tf:
        tf.write(content)
        tmp = tf.name
    try:
        res = subprocess.run(["lean", *opts, *MATHLIB_OPTS, tmp], capture_output=True, text=True)
        out_lines = [
            l.replace(tmp, path)
            for l in (res.stdout + res.stderr).splitlines()
            if "which is designed for use with the module system" not in l and l.strip()
        ]
        return path, res.returncode, "\n".join(out_lines)
    finally:
        os.unlink(tmp)

workers = min(8, max(2, os.cpu_count() or 4))
with ThreadPoolExecutor(max_workers=workers) as ex:
    results = list(ex.map(check_file, files))

bad = 0
for path, rc, out in results:
    if rc != 0 or out:
        bad += 1
        print(f"=== {path} (rc={rc}) ===", file=sys.stderr)
        print(out, file=sys.stderr)

if bad:
    print(f"style-lint: FAILED ({bad}/{len(files)} files reported diagnostics)", file=sys.stderr)
    sys.exit(1)
print(f"style-lint: OK ({len(files)} hand-authored Lean files, 0 warnings across 23 linters)")
PY
  )
else
  echo "==> [3/3] Skipped --style-lint (pass --style-lint to run full 23-linter Mathlib pass)"
fi

echo "verify-lean.sh: OK ($MODE)"
