"""Builds the bridges the experiment loads. Changes no file of the repository.

    python3 -I bridge/build.py OUT_DIR

`zig build bench-rust-bridge` is the repository's own step and builds bench-jit's
bridges. The experiment's bridge is then compiled with the very command that step
used for the fast bridge, with only the root source, name and output replaced, so
both libraries hold the same engine built with the same flags.

At b3ceefa the suite's bridge sends legacy transactions with EIP-1559 fee fields.
`tx_runner.validateTxEnvelope` rejects those, so bench-jit stops at its first
workload. A corrected copy, libguillotine_rust_suite_fixed.so, is built next to
the original. Once the bridge is fixed the copy equals it.

$ZIG names the compiler (default: zig). The Rust workspace behind that step pulls
in `svm-rs-builds`, which downloads a list of solc releases unless
SVM_RELEASES_LIST_JSON names one. No bridge runs solc, so a list with one unusable
entry is passed and the build needs no access to that host.
"""
import os
import pathlib
import shlex
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parents[2]
SUITE = "bench/rust-suite/guillotine_bridge.zig"
FEE_FIELDS = (".max_fee_per_gas = gas_price,", ".max_priority_fee_per_gas = gas_price,")


def compile_command(log):
    """The `zig build-lib` command that built the fast suite bridge."""
    for line in log.splitlines():
        if SUITE in line and "--name guillotine_rust_suite_fast " in line:
            command = shlex.split(line.removeprefix("info(verbose): "))
            # A command with its own directory or variables starts with them.
            return command[next(i for i, word in enumerate(command) if word == "build-lib") - 1 :]
    raise SystemExit("the build log has no command for the fast suite bridge")


def retarget(command, source, name, output):
    out, skip = [], False
    for word in command:
        if skip:
            skip = False
        elif word == "--name":
            out += ["--name", name]
            skip = True
        elif word.startswith("--listen"):
            continue
        elif SUITE in word:
            out.append(f"-Mroot={source}" if word.startswith("-Mroot=") else str(source))
        else:
            out.append(word)
    return out + [f"-femit-bin={output}"]


def corrected(text):
    """The suite bridge without the fee fields a legacy transaction may not have."""
    return "".join(line for line in text.splitlines(keepends=True) if line.strip() not in FEE_FIELDS)


def main():
    out = pathlib.Path(sys.argv[1]).resolve()
    out.mkdir(parents=True, exist_ok=True)
    env = {**os.environ, "SVM_RELEASES_LIST_JSON": str(HERE / "no-solc-releases.json")}
    step = [env.get("ZIG", "zig"), "build", "bench-rust-bridge", "--verbose", "--prefix", str(out)]
    log = out / "build.log"
    with log.open("w") as sink:
        failed = subprocess.run(step, cwd=REPO, env=env, stderr=sink).returncode
    if failed:
        # The ReleaseSafe bridge needs over 5 GB and may fail alone; the fast one is enough here.
        print(log.read_text()[-3000:] + f"\nbench-rust-bridge FAILED, full log: {log}", file=sys.stderr)
        if not (out / "lib/libguillotine_rust_suite_fast.so").exists():
            raise SystemExit(1)
    command = compile_command(log.read_text())
    fixed = out / "guillotine_bridge_fixed.zig"
    fixed.write_text(corrected((REPO / SUITE).read_text()))
    for source, name in ((HERE / "frontier_bridge.zig", "jit_frontier"), (fixed, "guillotine_rust_suite_fixed")):
        library = out / f"lib/lib{name}.so"
        subprocess.run(retarget(command, source, name, library), cwd=REPO, env=env, check=True)
        print(library)


if __name__ == "__main__":
    main()
