"""Rebuild, compare and reverify the original ABI fixture with no network."""
import base64
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from unittest import TestCase

from capsule import install, pack

HERE = Path(__file__).resolve().parent
REV = "fixture-v1"
TARGET = "x86_64-linux-gnu"
ENV = {"PATH": os.defpath, "LC_ALL": "C"}
CFLAGS = ["-O2", "-std=c11", "-Wall", "-Wextra", "-Werror"]
PROFILES = {"sysv": [], "ms-x64-on-elf": ["-DDEMO_MS_ABI"]}
METHODS = ("rebuild", "warm-cache", "capsule")
TRIALS = 12
CHECK = TestCase()


def call(*args, env=ENV, check=True):
    return subprocess.run(args, env=env, capture_output=True, check=check, text=True)


def rebuild(folder, flags, backend_cc="cc"):
    obj = folder / "backend.o"
    archive = folder / "backend.a"
    call(backend_cc, *CFLAGS, *flags, "-c", HERE / "fixture.c", "-o", obj)
    call("ar", "rcsD", archive, obj)
    return archive


def link(folder, archive, flags):
    exe = folder / "consumer"
    call("cc", *CFLAGS, *flags, "-DDEMO_CONSUMER", HERE / "fixture.c",
         archive, "-o", exe)
    return exe


def assert_runs(exe):
    CHECK.assertEqual(call(exe).stdout, "8 ABI cases passed\n")


def median_range(samples):
    return "/".join(f"{v:.2f}" for v in
                    (statistics.median(samples), min(samples), max(samples)))


def check_errors(folder, cap, abi, other_archive, flags):
    out = folder / "adverse.a"
    doc = json.loads(cap.read_text())
    payload = base64.b64decode(doc["archive"])
    bad = folder / "bad.cap"
    bad.write_text(json.dumps(doc | {
        "archive": base64.b64encode(payload[:-1] + bytes([payload[-1] ^ 1])).decode()
    }))
    truncated = folder / "truncated.cap"
    truncated.write_bytes(cap.read_bytes()[:28])
    for source, target, contract, rev, message in (
        (cap, "riscv64-linux-gnu", abi, REV, "target mismatch"),
        (cap, "x86_64-windows-msvc", abi, REV, "target mismatch"),
        (cap, TARGET, "wrong", REV, "abi mismatch"),
        (cap, TARGET, abi, "stale", "revision mismatch"),
        (bad, TARGET, abi, REV, "archive digest mismatch"),
        (truncated, TARGET, abi, REV, "invalid capsule manifest"),
    ):
        with CHECK.assertRaisesRegex(ValueError, message):
            install(source, out, target, contract, rev)
        CHECK.assertFalse(out.exists())
    with CHECK.assertRaises(FileNotFoundError):
        rebuild(folder, flags, backend_cc=folder / "missing-compiler")
    CHECK.assertFalse((folder / "backend.a").exists())
    # Install without any compiler, linker, archiver or shell on PATH.
    call(sys.executable, "-B", HERE / "capsule.py", "install", cap, out,
         "--target", TARGET, "--abi", abi, "--revision", REV,
         env={"PATH": str(folder / "absent"), "LC_ALL": "C"})
    CHECK.assertEqual(out.read_bytes(), payload)
    assert_runs(link(folder, out, flags))  # App compiler restored for this step.
    with CHECK.assertRaises(FileExistsError):
        install(cap, out, TARGET, abi, REV)
    CHECK.assertEqual(out.read_bytes(), payload)
    # Wrong calling convention rejected by the fixture before making the call.
    mismatch = call(link(folder, other_archive, flags), check=False)
    CHECK.assertEqual(mismatch.returncode, 3)
    CHECK.assertEqual(mismatch.stderr, "linked ABI tag mismatch\n")
    print(f"{abi}: 9 negative controls and compiler-free install passed")


def main():
    if platform.machine() != "x86_64" or call("cc", "-dumpmachine").stdout.strip() != TARGET:
        raise SystemExit("This demo requires x86_64 Linux GNU cc and GNU ar")
    root = Path(tempfile.mkdtemp(prefix="abi-capsule-"))
    print("compiler:", call("cc", "--version").stdout.splitlines()[0])
    upstream = {}
    for abi, flags in PROFILES.items():
        producer = root / abi
        producer.mkdir()
        archive = rebuild(producer, flags)
        cap = producer / "backend.cap"
        pack(archive, cap, TARGET, abi, REV)
        upstream[abi] = (archive, cap)

    for abi, flags in PROFILES.items():
        cache, cap = upstream[abi]
        other = next(path for key, (path, _) in upstream.items() if key != abi)
        reference = cache.read_bytes()
        samples = {name: [] for name in METHODS}
        phase = {name: [] for name in METHODS}
        for trial in range(TRIALS):
            order = METHODS[trial % 3:] + METHODS[:trial % 3]
            for method in order:
                folder = root / f"{abi}-{trial}-{method}"
                folder.mkdir()
                archive = folder / "backend.a"
                start = time.perf_counter_ns()
                if method == "rebuild":
                    rebuild(folder, flags)
                elif method == "warm-cache":
                    shutil.copyfile(cache, archive)
                else:
                    install(cap, archive, TARGET, abi, REV)
                staged = time.perf_counter_ns()
                assert_runs(link(folder, archive, flags))
                end = time.perf_counter_ns()
                CHECK.assertEqual(archive.read_bytes(), reference)
                samples[method].append((end - start) / 1e6)
                phase[method].append((staged - start) / 1e6)
        print(f"{abi}: {len(reference)} archive bytes, {cap.stat().st_size} capsule bytes,")
        print(f"  {TRIALS} independent rebuilds matched {hashlib.sha256(reference).hexdigest()}")
        print("  method      acquire median/min/max ms     acquire+link+run median/min/max ms")
        for method in METHODS:
            print(f"  {method:12} {median_range(phase[method]):26} {median_range(samples[method])}")
        adverse = root / f"{abi}-adverse"
        adverse.mkdir()
        check_errors(adverse, cap, abi, other, flags)
    count = len(PROFILES) * len(METHODS) * TRIALS
    print(f"PASS {count} fresh link-and-run checks and 2 adverse compiler-free installs")


if __name__ == "__main__":
    main()
