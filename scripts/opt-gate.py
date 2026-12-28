#!/usr/bin/env python3
"""Diff-aware fast verification gate for Guillotine EVM optimizations.

Detects changed files via `jj --no-pager diff --name-only` (or `--files` / `--profile`),
maps them to Guillotine subsystems (`jit`, `crypto`, `storage`, `tier0`, `l2`, `bench`, `verify`),
and runs the minimum sufficient high-assurance verification stack for the selected tier:

  --tier fast      (~15s)  Static/TigerStyle/SMT-pin gate + filtered SMT proofs + subsystem unit/JIT tests
  --tier standard  (~45s)  + LLVM 20 IR Alive2 translation validation + targeted 5s ReleaseSafe fuzz campaign
  --tier full      (full)  + Lean 4 kernel proofs + opcode/fusion/fuzz suites

Usage:
  python3 scripts/opt-gate.py [--tier fast|standard|full] [--profile NAME] [--dry-run]
  zig build opt-gate -- --tier standard
"""

from __future__ import annotations

import argparse
import os
import shlex
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

VALID_PROFILES = ("jit", "crypto", "storage", "tier0", "l2", "bench", "verify")


@dataclass(frozen=True)
class GateStep:
    label: str
    cmd: tuple[str, ...]


PROFILE_SMT_REGEX: dict[str, str] = {
    "jit": r"jit_",
    "crypto": r"barrett_|bn254_|modexp_|eip7623_",
    "storage": r"database_|evmc_|block_stm_|created_contracts_|journal_|undo_|slot_",
    "tier0": r"addmod_|byte_|clz_|block_stack_|charge_gas_|dense_jump_|dispatch_|exp_|flat_memory_|fused_|fusion_|memory_|signextend_|sar_|sdiv_",
    "l2": r"arbitrum_|base_native_|b20_|eip1559_|eip3529_|eip4895_|eip7623_",
}


def classify_paths(paths: list[str]) -> set[str]:
    profiles: set[str] = set()
    for raw in paths:
        p = raw.strip().lstrip("./")
        if not p:
            continue
        if p.startswith(("src/jit/", "test/jit/")) or p == "test/fuzz/jit_cross_isa_fuzz.zig":
            profiles.add("jit")
        if (
            p == "src/core/barrett_mulmod.zig"
            or p.startswith(("src/crypto/", "lib/voltaire/src/crypto/", "lib/voltaire/src/precompiles/", "src/eips_and_hardforks/"))
            or p in ("src/instructions/handlers_keccak.zig", "test/fuzz/perf_kernels_fuzz.zig")
        ):
            profiles.add("crypto")
        if (
            p.startswith(("src/storage/", "src/block/"))
            or p in ("src/evmc_host_db.zig", "src/evm_c_api.zig", "src/evm_c_api_block.zig", "src/evmc_c_api.zig")
        ):
            profiles.add("storage")
        if (
            p.startswith(("src/frame/", "src/instructions/", "src/preprocessor/", "src/bytecode/", "src/tracer/"))
            or p in ("src/core/verified_ops.zig", "src/evm.zig", "src/tx_runner.zig", "src/evm_config.zig")
        ):
            profiles.add("tier0")
        if p.startswith(("src/layer2/", "src/chains/")):
            profiles.add("l2")
        if p.startswith("bench/") or p in (
            "scripts/bench-compare.py",
            "scripts/bench-pinned.py",
            "scripts/ab-perf-gate.py",
            "scripts/test_bench_pinned.py",
            "scripts/test_ab_perf_gate.py",
            "scripts/audit-handler-asm.py",
            "scripts/test_bench_compare.py",
            "scripts/test_audit_handler_asm.py",
        ):
            profiles.add("bench")
        if p.startswith("verify/"):
            profiles.add("verify")
        if p == "build.zig":
            profiles.add("tier0")
    return profiles


def detect_changed_files(cwd: Path = ROOT) -> list[str]:
    proc = subprocess.run(
        ["jj", "--no-pager", "diff", "--name-only"],
        cwd=cwd,
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return []
    return [ln.strip() for ln in proc.stdout.splitlines() if ln.strip()]


def build_plan(
    profiles: set[str],
    *,
    tier: str = "fast",
    fuzz_seconds: int = 5,
    fuzz_threads: int = 4,
    skip_static: bool = False,
) -> list[GateStep]:
    steps: list[GateStep] = []
    seen_cmds: set[tuple[str, ...]] = set()

    def add(label: str, cmd: tuple[str, ...]) -> None:
        if cmd not in seen_cmds:
            seen_cmds.add(cmd)
            steps.append(GateStep(label=label, cmd=cmd))

    active = set(profiles) if profiles else {"tier0"}

    if not skip_static:
        add("static-hygiene-gate", ("bash", "scripts/check-fast.sh"))

    # 1. Filtered SMT proofs (fast) or full SMT suite (verify / full)
    if tier == "full" or ("verify" in active and tier == "standard"):
        add("smt-full-strict", ("python3", "verify/smt/run_smt_suite.py", "--strict-audit"))
    else:
        regex_parts = [PROFILE_SMT_REGEX[p] for p in sorted(active) if p in PROFILE_SMT_REGEX]
        if regex_parts:
            combined = "|".join(dict.fromkeys(regex_parts))
            add(
                "smt-filtered",
                ("python3", "verify/smt/run_smt_suite.py", "--solver", "auto", "--only", combined, "--strict-audit"),
            )

    # 2. Fast subsystem tests
    if "jit" in active:
        add("jit-tests", ("zig", "build", "test-jit"))
    if "crypto" in active:
        add("crypto-barrett-unit", ("zig", "build", "test-unit", "-Dtest-filter=barrett"))
        add("crypto-precompiles", ("zig", "build", "test-precompiles"))
        add("crypto-modexp", ("zig", "build", "test-modexp"))
    if "storage" in active:
        add("storage-unit", ("zig", "build", "test-unit", "-Dtest-filter=storage"))
        add("storage-evmc", ("zig", "build", "test-evmc"))
    if "tier0" in active:
        add("tier0-verified-ops", ("zig", "build", "test-unit", "-Dtest-filter=verified_ops"))
        add("tier0-fusions", ("zig", "build", "test-fusions"))
    if "l2" in active:
        add("l2-tests", ("zig", "build", "test-layer2"))
    if "bench" in active:
        add("bench-zig-tests", ("zig", "build", "test-bench"))
        add(
            "bench-python-tests",
            ("python3", "-m", "unittest", "scripts/test_bench_compare.py", "scripts/test_audit_handler_asm.py",
             "scripts/test_bench_pinned.py", "scripts/test_ab_perf_gate.py"),
        )

    # 3. Standard tier: LLVM 20 IR Alive2 translation validation + targeted ReleaseSafe fuzzing
    if tier in ("standard", "full"):
        if active & {"jit", "crypto", "storage", "tier0", "l2", "verify"}:
            add("llvm-ir-alive2", ("zig", "build", "verify-ir"))

        fuzz_targets: list[tuple[str, str, str]] = []
        if "jit" in active:
            fuzz_targets.append(("fuzz-jit-dual-isa", "evm", "jit_dual_isa"))
        if "crypto" in active:
            fuzz_targets.append(("fuzz-perf-kernels", "evm", "perf_"))
        if "storage" in active:
            fuzz_targets.append(("fuzz-storage", "core", "storage"))
        if "tier0" in active:
            fuzz_targets.append(("fuzz-differential", "evm", "differential"))
        for label, suite, target_prefix in fuzz_targets:
            add(
                label,
                (
                    "zig",
                    "build",
                    "fuzz-campaign",
                    "-Doptimize=ReleaseSafe",
                    f"-Dfuzz-suite={suite}",
                    "--",
                    f"--seconds={fuzz_seconds}",
                    f"--threads={fuzz_threads}",
                    f"--target={target_prefix}",
                ),
            )

    # 4. Full tier: Lean 4 kernel proofs + broad suites
    if tier == "full":
        add("lean4-kernel-proofs", ("zig", "build", "verify-lean"))
        add("opcode-differential", ("zig", "build", "test-opcodes"))
        add("fuzz-corpus-replay", ("zig", "build", "test-fuzz"))

    return steps


def _resolve_env() -> dict[str, str]:
    env = dict(os.environ)
    extra_paths = [
        str(Path.home() / ".zvm" / "0.17.1"),
        str(Path.home() / ".elan" / "bin"),
    ]
    current = env.get("PATH", "")
    prefix = [p for p in extra_paths if Path(p).is_dir() and p not in current.split(":")]
    if prefix:
        env["PATH"] = ":".join(prefix) + (":" + current if current else "")
    return env


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--tier", choices=("fast", "standard", "full"), default="fast")
    ap.add_argument(
        "--profile",
        action="append",
        choices=(*VALID_PROFILES, "all"),
        help="Explicit subsystem profile(s); overrides jj diff auto-detection",
    )
    ap.add_argument("--files", nargs="*", default=None, help="Explicit changed file list")
    ap.add_argument("--fuzz-seconds", type=int, default=5)
    ap.add_argument("--fuzz-threads", type=int, default=4)
    ap.add_argument("--skip-static", action="store_true")
    ap.add_argument("--dry-run", action="store_true", help="Print planned commands without running")
    args = ap.parse_args(argv)

    if args.profile:
        if "all" in args.profile:
            profiles = set(VALID_PROFILES)
        else:
            profiles = set(args.profile)
    else:
        changed = args.files if args.files is not None else detect_changed_files(ROOT)
        profiles = classify_paths(changed)
        if not profiles:
            print("opt-gate: no subsystem-specific changes detected; defaulting to profile={tier0}")
            profiles = {"tier0"}

    steps = build_plan(
        profiles,
        tier=args.tier,
        fuzz_seconds=args.fuzz_seconds,
        fuzz_threads=args.fuzz_threads,
        skip_static=args.skip_static,
    )

    print(f"opt-gate: tier={args.tier} profiles={sorted(profiles)} steps={len(steps)}")
    for idx, step in enumerate(steps, 1):
        cmd_str = " ".join(shlex.quote(c) for c in step.cmd)
        print(f"  [{idx}/{len(steps)}] {step.label}: {cmd_str}")

    if args.dry_run:
        return 0

    env = _resolve_env()
    t0_all = time.monotonic()
    for idx, step in enumerate(steps, 1):
        t0 = time.monotonic()
        print(f"\n==> [{idx}/{len(steps)}] {step.label}", flush=True)
        proc = subprocess.run(step.cmd, cwd=ROOT, env=env, check=False)
        dt = time.monotonic() - t0
        if proc.returncode != 0:
            sys.stderr.write(
                f"\nopt-gate: FAILED step [{idx}/{len(steps)}] {step.label} "
                f"(exit={proc.returncode}, {dt:.2f}s)\n"
            )
            return proc.returncode
        print(f"    OK ({dt:.2f}s)", flush=True)

    print(f"\nopt-gate: ALL {len(steps)} STEPS PASSED in {time.monotonic() - t0_all:.2f}s")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
