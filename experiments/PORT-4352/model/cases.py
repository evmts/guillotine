#!/usr/bin/env python3
"""Writes synthetic cases in the suite's own fixture schema.

All bytecode is assembled here. Three independent knobs separate what a first call
pays for: `size` (bytes that never run), `loops` (work that does run) and `tail`
(what the unreachable bytes look like to a jump-destination scan).

  python3 cases.py sweep OUT_DIR            controlled size sweep, used to fit
  python3 cases.py field OUT_DIR --seed N   random contracts, never used to fit
  python3 cases.py plan OUT.json --cases DIR --count 120 --top 40
                                            mixed traffic: new contracts, Zipf call counts
"""
import argparse
import json
import pathlib
import random

SIZES = (512, 2048, 6144, 12288, 24000)
TAILS = ("mixed", "jumpdest", "push32")
CALLER, TARGET = "0x" + "c1" * 20, "0x" + "a7" * 20


def push(value, width=None):
    width = width or max(1, (value.bit_length() + 7) // 8)
    return bytes([0x5F + width]) + value.to_bytes(width, "big")


def program(loops, jumps=True):
    """Folds a counter into an accumulator and returns it.

    With `jumps` it is a real loop. Without, the body is unrolled `loops` times and the
    code contains no JUMP at all, so an engine that analyses lazily never has to.
    """
    # stack: acc, counter. acc = (acc * 31 + counter) ^ counter
    body = bytes.fromhex("80" "91" "601f" "02" "01" "81" "18" "90")
    if not jumps:
        code = push(1) + push(loops, 2)
        for _ in range(loops):
            code += body + push(1) + bytes.fromhex("9003")
    else:
        head = push(1) + push(loops, 2)
        target = len(head)
        code = head + b"\x5b" + body + push(1) + bytes.fromhex("9003") + b"\x80" + push(target, 2) + b"\x57"
    # drop the counter, store acc, return 32 bytes
    return code + bytes.fromhex("50" "5f" "52" "6020" "5f" "f3")


def filler(kind, length, rng):
    if kind == "jumpdest":
        return b"\x5b" * length
    if kind == "push32":
        # PUSH32 whose data is all 0x5b: every data byte looks like a destination.
        return (b"\x7f" + b"\x5b" * 32) * (length // 33) + b"\x00" * (length % 33)
    # Opcode mix typical of compiled code: short pushes, stack work, few destinations.
    out = bytearray()
    while len(out) < length:
        roll = rng.random()
        if roll < 0.30:
            width = rng.choice((1, 1, 1, 2, 2, 4, 20, 32))
            out += bytes([0x5F + width]) + rng.randbytes(width)
        elif roll < 0.36:
            out.append(0x5B)
        else:
            out.append(rng.choice((0x01, 0x03, 0x10, 0x14, 0x15, 0x16, 0x50, 0x51, 0x52, 0x80, 0x81, 0x90, 0x91)))
    return bytes(out[:length])


def case(name, code):
    word = "0x" + "00" * 32
    return {
        "name": name,
        "category": "port-4352",
        "hardfork": "OSAKA",
        "block": {
            "number": "0x1", "timestamp": "0x1", "coinbase": "0x" + "00" * 19 + "ff", "basefee": "0x7",
            "prevrandao": word, "gas_limit": "0x3b9aca00", "chain_id": "0x1",
        },
        "accounts": [
            {"address": TARGET, "balance": "0x0", "nonce": 1, "code": "0x" + code.hex(), "storage": []},
            {"address": CALLER, "balance": "0x56bc75e2d63100000", "nonce": 0, "code": "0x", "storage": []},
        ],
        "tx": {
            "caller": CALLER, "to": TARGET, "value": "0x0", "input": "0x", "gas_limit": "0xf42400",
            "gas_price": "0x7", "nonce": 0,
        },
    }


def build(name, size, loops, tail, rng, jumps=True):
    code = program(loops, jumps) + b"\xfe"
    if len(code) > size:
        raise ValueError(f"{name}: program needs {len(code)} bytes, size is {size}")
    return case(name, code + filler(tail, size - len(code), rng))


def sweep(rng):
    for tail in TAILS:
        for size in SIZES:
            yield build(f"sweep_{tail}_{size:05d}", size, 24, tail, rng)
    for size in SIZES:
        yield build(f"nojump_{size:05d}", size, 24, "mixed", rng, jumps=False)
    for loops in (1, 300, 4000):
        yield build(f"work_{loops:05d}", 2048, loops, "mixed", rng)


def field(rng, count):
    for index in range(count):
        size = int(round(2 ** rng.uniform(9.5, 14.55)))
        loops = int(round(2 ** rng.uniform(1, 9)))
        yield build(f"field_{index:02d}", size, loops, "mixed", rng)


def plan(names, count, top, skew, rng):
    """`count` distinct contracts; the r-th busiest gets top / r**skew calls, at least 1."""
    contracts = [rng.choice(names) for _ in range(count)]
    calls = [max(1, round(top / rank**skew)) for rank in range(1, count + 1)]
    rng.shuffle(calls)
    order = [index for index, times in enumerate(calls) for _ in range(times)]
    rng.shuffle(order)
    return {"contracts": contracts, "order": order}


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("family", choices=("sweep", "field", "plan"))
    parser.add_argument("out", type=pathlib.Path)
    parser.add_argument("--seed", type=int, default=4352)
    parser.add_argument("--count", type=int, default=24)
    parser.add_argument("--cases", type=pathlib.Path)
    parser.add_argument("--skip", default="", help="comma-separated case names to leave out of a plan")
    parser.add_argument("--top", type=int, default=40)
    parser.add_argument("--skew", type=float, default=1.2)
    args = parser.parse_args()
    rng = random.Random(f"{args.family}:{args.seed}")
    if args.family == "plan":
        skip = {"manifest", *args.skip.split(",")}
        names = sorted(p.stem for p in args.cases.glob("*.json") if p.stem not in skip)
        made = plan(names, args.count, args.top, args.skew, rng)
        args.out.write_text(json.dumps(made) + "\n")
        print(f"{args.count} contracts, {len(made['order'])} calls -> {args.out}")
        return
    args.out.mkdir(parents=True, exist_ok=True)
    made = list(sweep(rng) if args.family == "sweep" else field(rng, args.count))
    for item in made:
        (args.out / f"{item['name']}.json").write_text(json.dumps(item) + "\n")
    print(f"{len(made)} cases -> {args.out}")


if __name__ == "__main__":
    main()
