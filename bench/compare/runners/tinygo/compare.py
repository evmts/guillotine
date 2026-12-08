"""Build bytecode-specialized binaries and compare their warm results to Zig."""
import argparse
import json
import shutil
import statistics
import subprocess
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
WORKLOADS = ROOT / "bench/compare/workloads"
DEFAULT = ["loop_arithmetic", "loop_memory", "loop_transient_storage",
           "loop_keccak_unique", "fibonacci", "factorial", "bswap64", "bswap64_opt"]


def run(args, cwd=None):
    result = subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE, text=True)
    if result.returncode:
        raise RuntimeError(f"{Path(args[0]).name} exited with status {result.returncode}")
    return result.stdout


def workload(path):
    w = json.loads(path.read_text())
    tx = w["tx"]
    if (w["hardfork"] != "OSAKA" or int(tx["value"], 16) or tx.get("access_list")
            or not tx.get("to")):
        raise ValueError(f"{path}: requires Osaka zero-value call and empty access list")
    address = int(tx["to"], 16)
    if 1 <= address <= 0x11 or address == 0x100:
        raise ValueError(f"{path}: native precompile call")
    account = next(a for a in w["accounts"] if a["address"].lower() == tx["to"].lower())
    if account["code"].startswith("0xef0100"):
        raise ValueError(f"{path}: delegated account call")
    return w["name"], account["code"][2:], tx["input"][2:], tx["gas_limit"]


def check_runtime_inputs(binary, fixtures):
    # Reuse each compiled contract with different runtime inputs. Compare frame
    # gas too, since the transaction calldata floor can hide an opcode gas error.
    keys = ("status_code", "frame_gas_used", "gas_used", "output_hex")
    for name, code, data, limit in fixtures:
        tokens = sum(1 if b == 0 else 4 for b in bytes.fromhex(data))
        floor = 21000 + 10 * tokens
        for calldata, gas in [(data, str(floor)), ("", limit), ("00" * 31 + "11", limit)]:
            args = [code, calldata, gas, "1"]
            try:
                interp = json.loads(run([binary, "interp", *args]))
                aot = json.loads(run([binary, "aot", *args]))
            except RuntimeError as err:
                raise ValueError(f"{name}: alternate-input check failed") from err
            if any(interp[k] != aot[k] for k in keys):
                raise ValueError(f"{name}: alternate-input frame mismatch at gas limit {gas}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zig", type=Path, default=ROOT / "zig-out/bin/guillotine-compare")
    parser.add_argument("--tinygo", default="tinygo")
    parser.add_argument("--samples", type=int, default=101)
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("workloads", nargs="*", default=DEFAULT,
                        help="canonical fixture names or JSON paths")
    args = parser.parse_args()
    if not 0 < args.samples <= 100000 or args.rounds < 1:
        parser.error("require 1..100000 samples and positive rounds")
    paths = [Path(s).resolve() if s.endswith(".json") else WORKLOADS / (s + ".json")
             for s in args.workloads]
    fixtures = [workload(p) for p in paths]
    zig = str(args.zig.resolve(strict=True))
    with tempfile.TemporaryDirectory(prefix="tinygo-evm-") as directory:
        tmp = Path(directory)
        for src in [*HERE.glob("*.go"), HERE / "go.mod", HERE / "go.sum"]:
            shutil.copy2(src, tmp / src.name)
        codes = list(dict.fromkeys(f[1] for f in fixtures))
        start = time.monotonic()
        (tmp / "contracts.go").write_text(run(["go", "run", "-tags", "generator",
                                              "vm.go", "generate.go", *codes], tmp))
        print(f"code generation (including Go tool): {time.monotonic()-start:.2f} s", flush=True)
        for name, cmd in [("tinygo", [args.tinygo, "build", "-tags=purego", "-opt=2", "-scheduler=none"]),
                          ("go", ["go", "build"])]:
            start = time.monotonic()
            run([*cmd, "-o", str(tmp / name), "."], tmp)
            print(f"{name} build: {time.monotonic()-start:.2f} s, "
                  f"{(tmp/name).stat().st_size} bytes", flush=True)
        check_runtime_inputs(str(tmp / "tinygo"), fixtures)
        print("workload,zig_dispatch_ns,zig_jit_ns,tinygo_interp_ns,tinygo_aot_ns,go_interp_ns,go_aot_ns")
        for path, (name, code, data, gas) in zip(paths, fixtures):
            engines = [[zig, "--workload", str(path), "--engine", e, "--mode", "warm",
                        "--iterations", str(args.samples)] for e in ("guillotine", "guillotine-jit")]
            engines += [[str(tmp / compiler), mode, code, data, gas, str(args.samples)]
                        for compiler in ("tinygo", "go") for mode in ("interp", "aot")]
            medians = [[] for _ in engines]
            expected = None
            jit_native = True
            for r in range(args.rounds):
                order = list(range(len(engines)))
                if r % 2:
                    order.reverse()
                for i in order:
                    result = json.loads(run(engines[i]))
                    if not result["success"]:
                        raise ValueError(f"{name} engine {i} failed: {result}")
                    actual = tuple(result[k] for k in ("success", "gas_used", "output_hex"))
                    if expected is not None and actual != expected:
                        raise ValueError(f"{name} engine {i}: {actual} != {expected}")
                    expected = actual
                    medians[i].append(result["median_ns"])
                    if i == 1:
                        jit_native &= bool(result.get("jit_native_frames", 0))
            values = [str(round(statistics.median(group))) for group in medians]
            if not jit_native:
                values[1] = "interpreted:" + values[1]
            print(",".join([name, *values]), flush=True)


if __name__ == "__main__":
    main()
