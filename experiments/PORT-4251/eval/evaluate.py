#!/usr/bin/env python3
"""Evaluate rewrite-cert against today's sampling workflow and against real EVMs.

    python3 eval/evaluate.py corpus  [--samples N]
    python3 eval/evaluate.py engines --pairs N --seed S [--lib libguillotine_ffi.so] [--ethereumjs]
    python3 eval/evaluate.py scale

`corpus` checks the pinned verdicts and measures which wrong rewrites random sampling
through the repository's own oracle (`guillotine-lean-ref`, command `BF`) lets through.
`engines` generates rewrites, then runs every PROVED pair on concrete stacks and replays
every REFUTED witness on Guillotine's compiled library and on EthereumJS.
"""

import argparse
import ctypes
import json
import pathlib
import random
import statistics
import subprocess
import sys
import time

HERE = pathlib.Path(__file__).resolve().parent
BIN = HERE.parent / ".lake" / "build" / "bin"
FORK = "CANCUN"
M = 1 << 256
BOUNDARY = [0, 1, 2, 3, 31, 32, 255, 256, 257, 1 << 64, 1 << 128, (1 << 160) - 1, 1 << 160,
            (1 << 255) - 1, 1 << 255, (1 << 255) + 1, M - 2, M - 1]
UNARY = [0x15, 0x19]
BINARY = [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x0B, 0x10, 0x11, 0x12, 0x13, 0x14, 0x16, 0x17,
          0x18, 0x1A, 0x1B, 0x1C, 0x1D]
TERNARY = [0x08, 0x09]


class Server:
    """One child process answering one line per line."""

    def __init__(self, argv, env=None):
        self.p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                                  env=env, bufsize=1)

    def ask(self, line):
        self.p.stdin.write(line + "\n")
        self.p.stdin.flush()
        answer = self.p.stdout.readline()
        if not answer:
            raise RuntimeError(f"server died on: {line[:200]}")
        return answer.rstrip("\n")


class Guillotine:
    """The compiled engine through its C ABI (`src/evm_c_api.zig`)."""

    class Block(ctypes.Structure):
        _fields_ = [("number", ctypes.c_uint64), ("timestamp", ctypes.c_uint64),
                    ("gas_limit", ctypes.c_uint64), ("coinbase", ctypes.c_uint8 * 20),
                    ("base_fee", ctypes.c_uint64), ("chain_id", ctypes.c_uint64),
                    ("difficulty", ctypes.c_uint64), ("prev_randao", ctypes.c_uint8 * 32)]

    class Call(ctypes.Structure):
        _fields_ = [("caller", ctypes.c_uint8 * 20), ("to", ctypes.c_uint8 * 20),
                    ("value", ctypes.c_uint8 * 32), ("input", ctypes.c_char_p),
                    ("input_len", ctypes.c_size_t), ("gas", ctypes.c_uint64),
                    ("call_type", ctypes.c_uint8), ("salt", ctypes.c_uint8 * 32)]

    class Head(ctypes.Structure):  # leading fields of EvmResult
        _fields_ = [("success", ctypes.c_bool), ("gas_left", ctypes.c_uint64),
                    ("output", ctypes.POINTER(ctypes.c_uint8)), ("output_len", ctypes.c_size_t)]

    GAS = 1_000_000

    def __init__(self, path):
        self.lib = lib = ctypes.CDLL(str(path))
        lib.guillotine_init()
        lib.guillotine_evm_create_with_fork.restype = ctypes.c_void_p
        lib.guillotine_evm_create_with_fork.argtypes = [ctypes.c_void_p, ctypes.c_uint8]
        lib.guillotine_set_code.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p,
                                            ctypes.c_size_t]
        lib.guillotine_set_code.restype = ctypes.c_bool
        lib.guillotine_simulate.restype = ctypes.POINTER(self.Head)
        lib.guillotine_simulate.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        lib.guillotine_free_result.argtypes = [ctypes.c_void_p]
        lib.guillotine_get_last_error.restype = ctypes.c_char_p
        block = self.Block(number=20_000_000, timestamp=1_710_400_000, gas_limit=30_000_000, chain_id=1)
        self.evm = lib.guillotine_evm_create_with_fork(ctypes.byref(block), 16)
        if not self.evm:
            raise RuntimeError(lib.guillotine_get_last_error().decode())

    def ask(self, code):
        raw = bytes.fromhex(code)
        to = b"\0" * 17 + b"\xc0\xde\x01"
        if not self.lib.guillotine_set_code(self.evm, to, raw, len(raw)):
            raise RuntimeError(self.lib.guillotine_get_last_error().decode())
        call = self.Call(gas=self.GAS, call_type=0)
        call.to[:] = to
        call.caller[:] = b"\0" * 19 + b"\xa1"
        res = self.lib.guillotine_simulate(self.evm, ctypes.byref(call))
        if not res:
            raise RuntimeError(self.lib.guillotine_get_last_error().decode())
        head = res.contents
        out = bytes(head.output[: head.output_len]).hex() if head.success else ""
        answer = f"{'S' if head.success else 'F'} {self.GAS - head.gas_left} {out or '-'}"
        self.lib.guillotine_free_result(res)
        return answer


# --- code construction -------------------------------------------------------------------


def push(v, width=None):
    n = width or max(1, (v.bit_length() + 7) // 8)
    return bytes([0x5F + n]) + v.to_bytes(n, "big")


def instructions(code):
    i = 0
    while i < len(code):
        n = code[i] - 0x5F if 0x60 <= code[i] <= 0x7F else 0
        yield code[i], code[i : i + 1 + n]
        i += 1 + n


def effect(op):
    """(needed, removed, added)"""
    if 0x5F <= op <= 0x7F:
        return 0, 0, 1
    if op == 0x50:
        return 1, 1, 0
    if 0x80 <= op <= 0x8F:
        return op - 0x7F, 0, 1
    if 0x90 <= op <= 0x9F:
        return op - 0x8E, 0, 0
    if op in UNARY:
        return 1, 1, 1
    if op in TERNARY:
        return 3, 3, 1
    if op in BINARY or op == 0x0A:
        return 2, 2, 1
    raise ValueError(hex(op))


def shape(code):
    """(input items needed, net growth)"""
    need = height = 0
    for op, _ in instructions(code):
        n, pop, add = effect(op)
        need = max(need, n - height)
        height += add - pop
    return need, height


def observe(depth):
    """Return the top `depth` stack items as the call's output."""
    if depth > 200:
        return b"\x00"
    store = b"".join(push(32 * i, 2) + b"\x52" for i in range(depth))
    return store + push(32 * depth, 2) + push(0) + b"\xf3"


def stack_code(stack):
    return b"".join(push(v) for v in reversed(stack))


def random_word(rng, seen=()):
    k = rng.randrange(8)
    if k < 4:
        return rng.choice(BOUNDARY)
    if k == 4 and seen:
        return rng.choice(seen)
    v = rng.getrandbits(256)
    return v >> rng.randrange(256) if k < 6 else v


# --- corpus ------------------------------------------------------------------------------


def corpus():
    for line in (HERE / "corpus.txt").read_text().splitlines():
        if line and not line.startswith("#"):
            verdict, old, new, note = line.split(" ", 3)
            dehex = lambda s: b"" if s == "-" else bytes.fromhex(s)
            yield verdict, dehex(old), dehex(new), note


def sample(oracle, old, new, count, rng, strong):
    """Accept when no concrete stack shows a difference; `BF` reports depth and top item.

    Plain mode is today's workflow with uniform words. Strong mode is the best version of
    it: boundary words, repeats, constants from the code, and a completely full stack.
    """
    need = shape(old)[0]
    peak = height = 0
    for op, _ in instructions(old):
        height += effect(op)[2] - effect(op)[1]
        peak = max(peak, height)
    near = [(int.from_bytes(raw[1:], "big") + d) % M
            for _, raw in instructions(old + new) if len(raw) > 1 for d in (-1, 0, 1)]
    for n in range(count):
        stack = []
        for _ in range(need):
            v = rng.getrandbits(256)
            if strong:
                v = rng.choice(near) if near and rng.randrange(4) == 0 else random_word(rng, stack)
            stack.append(v)
        if strong and n == 0:
            stack = [0] * (1024 - peak)
        pre = stack_code(stack)
        a = oracle.ask(f"BF {FORK} {(pre + old).hex() or '-'}")
        b = oracle.ask(f"BF {FORK} {(pre + new).hex() or '-'}")
        if a != "FAULT" and a != b:
            return False
    return True


def cmd_corpus(args):
    cert = Server([str(BIN / "rewrite-cert"), "serve"])
    oracle = Server([str(BIN / "guillotine-lean-ref")])
    bad, rows = 0, list(corpus())
    accepted = {"uniform": [], "strong": [], "cert": []}
    undecided, spent = [], {"uniform": 0.0, "strong": 0.0, "cert": []}
    false_notes = {n for v, _, _, n in rows if v == "REFUTED" or n.startswith("wrong")}
    for verdict, old, new, note in rows:
        t = time.perf_counter()
        got = cert.ask(f"{FORK} {old.hex() or '-'} {new.hex() or '-'}")
        spent["cert"].append(time.perf_counter() - t)
        if got.split()[0] != verdict:
            bad += 1
            print(f"FAIL {note}: expected {verdict}, got {got[:160]}")
        if verdict == "UNSUPPORTED":
            continue
        if note in false_notes and got.startswith("PROVED"):
            accepted["cert"].append(note)
        if got.startswith("UNKNOWN"):
            undecided.append(note)
        for mode in ("uniform", "strong"):
            t = time.perf_counter()
            ok = sample(oracle, old, new, args.samples, random.Random(4251), mode == "strong")
            spent[mode] += time.perf_counter() - t
            if ok and note in false_notes:
                accepted[mode].append(note)
            if not ok and note not in false_notes:
                bad += 1
                print(f"FAIL {note}: labelled correct, but {mode} sampling found a difference")
    print(f"pairs={len(rows)} wrong={len(false_notes)} pinned-verdict failures={bad}")
    for mode in ("uniform", "strong"):
        print(f"{mode} sampling x{args.samples}: {len(accepted[mode])} wrong rewrites accepted, "
              f"{spent[mode]:.2f} s")
        for n in accepted[mode]:
            print(f"    accepted: {n}")
    times = sorted(spent["cert"])
    print(f"rewrite-cert: {len(accepted['cert'])} wrong rewrites accepted, {sum(times):.3f} s, "
          f"median {statistics.median(times) * 1e3:.2f} ms, max {times[-1] * 1e3:.1f} ms")
    print(f"    undecided: {undecided}")
    return bad or len(accepted["cert"])


# --- generated rewrites on real engines -----------------------------------------------------


def random_op(rng):
    k = rng.randrange(20)
    if k < 6:
        v = rng.choice(BOUNDARY + [4, 5, 7, 0xE0, 0x60])
        return push(v)
    if k < 9:
        return bytes([0x80 + rng.randrange(3)])
    if k < 12:
        return bytes([0x90 + rng.randrange(2)])
    if k == 12:
        return b"\x50"
    if k < 15:
        return bytes([rng.choice(UNARY)])
    if k == 15 and rng.randrange(2):
        return bytes([rng.choice(TERNARY)])
    return bytes([rng.choice(BINARY)])


COMMUTES = {0x01, 0x02, 0x14, 0x16, 0x17, 0x18}
FLIP = {0x10: 0x11, 0x11: 0x10, 0x12: 0x13, 0x13: 0x12}


def mutate(ops, rng):
    """One edit: usually meaning-preserving, sometimes not. Labels are not trusted."""
    ops = list(ops)
    i = rng.randrange(len(ops) + 1)
    k = rng.randrange(9)
    here = ops[i] if i < len(ops) else None
    if k == 0:
        ops[i:i] = [b"\x90", b"\x90"]
    elif k == 1:
        ops[i:i] = [push(rng.choice(BOUNDARY)), b"\x50"]
    elif k == 2 and here and here[0] in COMMUTES:
        ops[i:i] = [b"\x90"]
    elif k == 3 and here and here[0] in FLIP:
        ops[i : i + 1] = [b"\x90", bytes([FLIP[here[0]]])]
    elif k == 4 and here and here[0] == 0x03:
        ops[i : i + 1] = [b"\x90", push(M - 1), b"\x02", b"\x01"]
    elif k == 5 and here and here[0] == 0x19:
        ops[i : i + 1] = [push(M - 1), b"\x18"]
    elif k == 6 and here and here[0] == 0x15:
        ops[i:i] = [b"\x15", b"\x15"]
    elif k == 7 and here:
        ops[i] = random_op(rng)
    elif k == 8 and here:
        del ops[i]
    return ops


def cmd_engines(args):
    rng = random.Random(args.seed)
    cert = Server([str(BIN / "rewrite-cert"), "serve"])
    engines = {}
    if args.lib:
        engines["guillotine"] = Guillotine(args.lib)
    if args.ethereumjs:
        engines["ethereumjs"] = Server(["node", str(HERE / "ethereumjs.mjs")])
    if not engines:
        raise SystemExit("name at least one engine")
    count = {}
    runs = {e: 0 for e in engines}
    gas_checked = {e: 0 for e in engines}
    failures, times = [], []

    def compare(old, new, stack, expect_same, gas):
        after = [len(stack) + shape(code)[1] for code in (old, new)]
        # Unequal final heights show up as a fault when the taller result is read.
        heights = sorted({after[0], max(after)})
        for name, engine in engines.items():
            same = True
            for height in heights:
                tail = observe(height)
                a = engine.ask((stack_code(stack) + old + tail).hex()).split()
                b = engine.ask((stack_code(stack) + new + tail).hex()).split()
                runs[name] += 2
                same = same and (a[0], a[2]) == (b[0], b[2])
                if a[0] != "S" and height == after[0]:
                    failures.append((name, "old code faulted", old.hex(), new.hex(), a))
            if same != expect_same:
                failures.append((name, "same" if same else "differs", old.hex(), new.hex(), a, b))
            elif gas is not None and after[0] <= 200:
                gas_checked[name] += 1
                if int(a[1]) - int(b[1]) != gas:
                    failures.append((name, "gas", old.hex(), new.hex(), a[1], b[1], gas))

    for _ in range(args.pairs):
        ops = [random_op(rng) for _ in range(rng.randint(1, 10))]
        new_ops = ops
        for _ in range(rng.randint(1, 3)):
            new_ops = mutate(new_ops, rng)
        old, new = b"".join(ops), b"".join(new_ops)
        t = time.perf_counter()
        answer = cert.ask(f"{FORK} {old.hex() or '-'} {new.hex() or '-'}")
        times.append(time.perf_counter() - t)
        verdict = answer.split()[0]
        count[verdict] = count.get(verdict, 0) + 1
        if verdict == "PROVED":
            fields = dict(f.split("=") for f in answer.split()[1:])
            before, after = fields["gas"].split("->")
            lo, hi = map(int, fields["depth"].split(".."))
            for _ in range(args.stacks):
                stack = []
                for _ in range(lo + 2):
                    stack.append(random_word(rng, stack))
                compare(old, new, stack, True, int(before) - int(after))
            compare(old, new, [0] * hi, True, None)
        elif verdict == "REFUTED":
            witness = bytes.fromhex(answer.rsplit("witness=", 1)[1].replace("-", ""))
            stack = [int.from_bytes(raw[1:], "big") for _, raw in instructions(witness)][::-1]
            compare(old, new, stack, False, None)
    print(json.dumps({"seed": args.seed, "pairs": args.pairs, "verdicts": count, "engine_runs": runs,
                      "gas_deltas_checked": gas_checked, "failures": len(failures),
                      "verdict_ms_median": round(statistics.median(times) * 1e3, 3),
                      "verdict_ms_p99": round(sorted(times)[int(len(times) * 0.99)] * 1e3, 2)}))
    for f in failures[:10]:
        print("FAIL", f)
    return len(failures)


# --- scale -------------------------------------------------------------------------------


def cmd_scale(_):
    """Equivalent pairs of growing length: `old` computes with redundant stack traffic."""
    cert = Server([str(BIN / "rewrite-cert"), "serve"])
    for n in (10, 50, 100, 500, 1000, 2000):
        old = b"".join(b"\x90\x90" + push(i % 200 + 1) + b"\x01" + push(3) + b"\x02" for i in range(n))
        new = b"".join(push(i % 200 + 1) + b"\x01" + push(3) + b"\x02" for i in range(n))
        ts = []
        for _ in range(5):
            t = time.perf_counter()
            answer = cert.ask(f"{FORK} {old.hex()} {new.hex()}")
            ts.append(time.perf_counter() - t)
        print(f"{len(old):6d} bytes {6 * n:6d} instructions  {statistics.median(ts) * 1e3:9.2f} ms  {answer[:70]}")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("corpus")
    c.add_argument("--samples", type=int, default=2000)
    e = sub.add_parser("engines")
    e.add_argument("--pairs", type=int, default=2000)
    e.add_argument("--stacks", type=int, default=4)
    e.add_argument("--seed", type=int, default=4251)
    e.add_argument("--lib")
    e.add_argument("--ethereumjs", action="store_true")
    sub.add_parser("scale")
    args = ap.parse_args()
    sys.exit(1 if {"corpus": cmd_corpus, "engines": cmd_engines, "scale": cmd_scale}[args.cmd](args) else 0)


if __name__ == "__main__":
    main()
