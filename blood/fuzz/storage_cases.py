"""Storage and Keccak inputs, with an independent gas, refund and digest oracle in Python."""
import itertools
import random

import cases
from cases import MASK, push
from storage_engines import Outcome

STATE_OPS = [0x20, 0x54, 0x55, 0x5C, 0x5D]
OUT_OF_GAS, INVALID, WRITE_PROTECTION = 2, 6, 10
RETURN_TOP = bytes.fromhex("5f5260205ff3")  # 10 gas, plus memory
LIMBS = [1 << 64, 1 << 128, 1 << 192, 1 << 255, MASK]
MATRIX_VALUES = (0, 1, 2, 3)
RATE_SIZES = (0, 1, 31, 32, 33, 55, 56, 64, 135, 136, 137, 271, 272, 273, 407, 408, 409, 1023, 1024)


# ------------------------------------------------------------------------------- Keccak


def rol(x, n):
    n %= 64
    return (x << n | x >> (64 - n)) & ((1 << 64) - 1)


def permute(a):
    """Keccak-f[1600] on lanes a[x][y]."""
    r = 1
    for _ in range(24):
        c = [a[x][0] ^ a[x][1] ^ a[x][2] ^ a[x][3] ^ a[x][4] for x in range(5)]
        d = [c[(x + 4) % 5] ^ rol(c[(x + 1) % 5], 1) for x in range(5)]
        a = [[a[x][y] ^ d[x] for y in range(5)] for x in range(5)]
        x, y = 1, 0
        lane = a[x][y]
        for t in range(24):
            x, y = y, (2 * x + 3 * y) % 5
            lane, a[x][y] = a[x][y], rol(lane, (t + 1) * (t + 2) // 2)
        for y in range(5):
            row = [a[x][y] for x in range(5)]
            for x in range(5):
                a[x][y] = row[x] ^ (~row[(x + 1) % 5] & row[(x + 2) % 5])
        for j in range(7):
            r = (r << 1 ^ (r >> 7) * 0x71) % 256
            if r & 2:
                a[0][0] ^= 1 << ((1 << j) - 1)
    return a


def sponge(data, pad):
    rate = 136
    padded = bytearray(data + bytes(rate - len(data) % rate))
    padded[len(data)] ^= pad
    padded[-1] ^= 0x80
    a = [[0] * 5 for _ in range(5)]
    for at in range(0, len(padded), rate):
        for i in range(rate // 8):
            a[i % 5][i // 5] ^= int.from_bytes(padded[at + 8 * i : at + 8 * i + 8], "little")
        a = permute(a)
    return b"".join(a[i][0].to_bytes(8, "little") for i in range(4))


def keccak256(data):
    return sponge(data, 0x01)


# ------------------------------------------------------------------------- storage oracle


def sstore_price(original, current, new, cold):
    """(gas, refund change) of one SSTORE: EIP-2200 as amended by EIP-2929 and EIP-3529."""
    access = 2_100 if cold else 0
    if current == new:
        return access + 100, 0
    if original == current:
        if original == 0:
            return access + 20_000, 0
        return access + 2_900, 4_800 if new == 0 else 0
    refund = 0
    if original != 0 and current == 0:
        refund -= 4_800
    if original != 0 and new == 0:
        refund += 4_800
    if original == new:
        refund += 19_900 if original == 0 else 2_800
    return access + 100, refund


class Halt(Exception):
    pass


def encode(steps, end):
    """Bytecode of `steps`: ("sload" | "tload", key) discards its value, ("sstore" | "tstore", key, value).

    `end` is "stop", "revert", "invalid", or ("sload" | "tload", key) to return that value.
    """
    codes = {"sload": b"\x54", "tload": b"\x5c", "sstore": b"\x55", "tstore": b"\x5d"}
    out = b""
    for name, key, *value in steps:
        out += (push(value[0]) if value else b"") + push(key) + codes[name] + (b"" if value else b"\x50")
    if isinstance(end, tuple):
        return out + push(end[1]) + codes[end[0]] + RETURN_TOP
    return out + {"stop": b"\x00", "revert": b"\x5f\x5f\xfd", "invalid": b"\xfe"}[end]


def simulate(steps, end, gas, read_only, pre):
    """The Outcome of `encode(steps, end)`, from the EIPs alone."""
    left, refund, now, transient, warm = gas, 0, dict(pre), {}, set()

    def charge(n):
        nonlocal left
        if n > left:
            raise Halt(OUT_OF_GAS)
        left -= n

    def load(name, key):
        charge(3 if key else 2)
        if name == "tload":
            charge(100)
            return transient.get(key, 0)
        charge(100 if key in warm else 2_100)
        warm.add(key)
        return now[key]

    def store(name, key, value):
        nonlocal refund
        charge(3 if value else 2)
        charge(3 if key else 2)
        if read_only:
            raise Halt(WRITE_PROTECTION)
        if name == "tstore":
            charge(100)
            transient[key] = value
            return
        if left <= 2_300:
            raise Halt(OUT_OF_GAS)
        price, change = sstore_price(pre[key], now[key], value, key not in warm)
        charge(price)
        refund += change
        warm.add(key)
        now[key] = value

    try:
        for name, key, *value in steps:
            if value:
                store(name, key, value[0])
            else:
                load(name, key)
                charge(2)
        if isinstance(end, tuple):
            word = load(*end)
            charge(13)
            return Outcome(0, left, refund, word.to_bytes(32, "big"), now)
        if end == "revert":
            charge(4)
            return Outcome(1, left, 0, b"", dict(pre))
        if end == "invalid":
            raise Halt(INVALID)
        return Outcome(0, left, refund, b"", now)
    except Halt as halt:
        return Outcome(halt.args[0], 0, 0, b"", dict(pre))


# --------------------------------------------------------------------------- case format


def pairs(slots):
    return [[hex(k), hex(v)] for k, v in slots.items()]


def slots_of(rows):
    return {int(k, 16): int(v, 16) for k, v in rows}


def make(code, data, gas, read_only, pre, name=None, expect=None):
    case = {
        "kind": "storage", "bytecode_hex": code.hex(), "calldata_hex": data.hex(),
        "gas_limit": gas, "read_only": int(read_only), "slots": pairs(pre),
    }
    if name is not None:
        case["name"] = name
    if expect is not None:
        case["expect"] = {
            "status": expect.status, "gas_left": expect.left, "refund": expect.refund,
            "output_hex": expect.out.hex(), "slots": pairs(expect.slots),
        }
    return case


def expected(case):
    want = case["expect"]
    out = bytes.fromhex(want["output_hex"])
    return Outcome(want["status"], want["gas_left"], want["refund"], out, slots_of(want["slots"]))


def scripted(name, steps, end, gas, pre, read_only=0):
    return make(encode(steps, end), b"", gas, read_only, pre, name, simulate(steps, end, gas, read_only, pre))


# --------------------------------------------------------------------------- fixed cases


def matrix():
    """Every run of one to three writes over four values, cold and warm, kept and rolled back."""
    for original in MATRIX_VALUES[:3]:
        for count in (1, 2, 3):
            for writes in itertools.product(MATRIX_VALUES, repeat=count):
                for warm in (0, 1):
                    steps = [("sload", 1)] * warm + [("sstore", 1, v) for v in writes]
                    for end in ("stop", "revert", "invalid"):
                        name = f"matrix {original}->{writes} warm={warm} {end}"
                        yield scripted(name, steps, end, 100_000, {1: original})


def limbs():
    """Keys and values that differ from zero, or from each other, in one limb only."""
    everywhere = {k: i + 1 for i, k in enumerate([0, 1, *LIMBS])}
    for i, x in enumerate(LIMBS):
        for j, writes in enumerate(((0,), (0, x), (1, x), (x,), (x, 0), (x ^ 1, x))):
            for original in (0, x):
                steps = [("sstore", 1, v) for v in writes]
                yield scripted(f"limb value {i} writes {j} from {original:#x}", steps, "stop", 100_000, {1: original})
        yield scripted(f"limb key {i} write", [("sstore", x, 0)], "stop", 100_000, everywhere)
        yield scripted(f"limb key {i} transient", [("tstore", x, 9)], ("tload", 1), 100_000, everywhere)
        yield scripted(f"limb key {i} read", [], ("sload", x), 100_000, everywhere)


def boundaries():
    """The exact gas, one less, and 2,299 to 2,302 gas left at an SSTORE (EIP-2200 sentry)."""
    histories = [
        (original, prefix, new)
        for original in (0, 1)
        for prefix in ([], [("sload", 1)], [("sstore", 1, 2)], [("sstore", 1, 0)])
        for new in (0, 1, 2)
    ]
    for i, (original, prefix, new) in enumerate(histories):
        pre, last = {1: original}, ("sstore", 1, new)
        plenty = 1_000_000
        used = plenty - simulate([*prefix, last], "stop", plenty, 0, pre).left
        for gas in (used, used - 1):
            yield scripted(f"boundary {i} gas {gas}", [*prefix, last], "stop", gas, pre)
        before = plenty - simulate(prefix, "stop", plenty, 0, pre).left + (3 if new else 2) + 3
        for left in (2_299, 2_300, 2_301, 2_302):
            yield scripted(f"boundary {i} sentry {left}", [*prefix, last], "stop", before + left, pre)
    for name, steps in (
        ("cold sload", [("sload", 1)]), ("warm sload", [("sload", 1)] * 2),
        ("tload", [("tload", 1)]), ("tstore", [("tstore", 1, 5)]),
    ):
        used = 1_000_000 - simulate(steps, "stop", 1_000_000, 0, {1: 7}).left
        for short in (0, 1):
            yield scripted(f"boundary {name} short {short}", steps, "stop", used - short, {1: 7})


def frames():
    """Static frames, transient storage beside persistent storage, and refunds over several slots."""
    pre = {1: 7, 2: 0, 3: 9}
    rows = [
        ("static sstore", [("sstore", 1, 0)], "stop", 1),
        ("static sstore no-op", [("sstore", 1, 7)], "stop", 1),
        ("static tstore", [("tstore", 1, 1)], "stop", 1),
        ("static tstore zero", [("tstore", 1, 0)], "stop", 1),
        ("static sload", [("sload", 2)], ("sload", 1), 1),
        ("static tload", [("sload", 2)], ("tload", 1), 1),
        ("static revert", [("sload", 2)], "revert", 1),
        ("transient round trip", [("tstore", 1, 5)], ("tload", 1), 0),
        ("transient is not persistent", [("tstore", 1, 5)], ("sload", 1), 0),
        ("persistent is not transient", [("sstore", 1, 5)], ("tload", 1), 0),
        ("transient overwrite", [("tstore", 1, 5), ("tstore", 1, 0)], ("tload", 1), 0),
        ("tload does not warm", [("tload", 1)], ("sload", 1), 0),
        ("tstore does not warm", [("tstore", 1, 5)], ("sload", 1), 0),
        ("sstore warms", [("sstore", 1, 5)], ("sload", 1), 0),
        ("both roll back", [("tstore", 1, 5), ("sstore", 1, 0), ("sstore", 2, 1)], "revert", 0),
        ("two clears", [("sstore", 1, 0), ("sstore", 3, 0)], "stop", 0),
        ("clear and restore", [("sstore", 1, 0), ("sstore", 3, 0), ("sstore", 1, 7)], "stop", 0),
        ("set and reset", [("sstore", 2, 1), ("sstore", 2, 0), ("sstore", 1, 0)], "stop", 0),
    ]
    for name, steps, end, static in rows:
        yield scripted(name, steps, end, 100_000, pre, static)
    yield scripted("static sstore below the sentry", [("sstore", 1, 0)], "stop", 5, pre, 1)


def memory_gas(size):
    words = (size + 31) // 32
    return 3 * words + words * words // 512


def hash_program(size, at):
    """Copies `size` calldata bytes to memory at `at` and hashes them: (code, gas without memory)."""
    where, words = push(at), (size + 31) // 32
    code = b"\x36\x5f" + where + b"\x37\x36" + where + b"\x20"
    return code, 2 + 2 + 3 + 3 * words + 2 + 30 + 6 * words + 2 * (3 if at else 2)


def keccaks():
    """Every size from 0 to 1,024 bytes; unaligned offsets and exact gas at the rate boundaries."""
    for size in range(1_025):
        data = random.Random(f"keccak:{size}").randbytes(size)
        for at in (0, 1, 31) if size in RATE_SIZES else (0,):
            code, gas = hash_program(size, at)
            reach = at + size if size else 0
            spent = gas + 10 + memory_gas(max(reach, 32))
            want = Outcome(0, 100_000 - spent, 0, keccak256(data), {})
            yield make(code + RETURN_TOP, data, 100_000, 0, {}, f"keccak {size} at {at}", want)
            if size not in RATE_SIZES:
                continue
            spent = gas + memory_gas(reach)
            yield make(code, data, spent, 0, {}, f"keccak {size} at {at} exact gas", Outcome(0, 0, 0, b"", {}))
            short = Outcome(OUT_OF_GAS, 0, 0, b"", {})
            yield make(code, data, spent - 1, 0, {}, f"keccak {size} at {at} one gas short", short)


def mappings():
    """A Solidity mapping write, m[7] = 42 with m in slot 3, and a hash of memory never written."""
    slot = int.from_bytes(keccak256((7).to_bytes(32, "big") + (3).to_bytes(32, "big")), "big")
    # MSTORE(0, 7) MSTORE(32, 3) SSTORE(KECCAK256(0, 64), 42)
    code = bytes.fromhex("60075f52" "6003602052" "602a60405f2055")
    for original, price, refund in ((0, 22_100, 0), (9, 5_000, 0), (42, 2_200, 0)):
        want = Outcome(0, 100_000 - 73 - price, refund, b"", {slot: 42})
        yield make(code, b"", 100_000, 0, {slot: original}, f"mapping slot from {original}", want)
    # KECCAK256(0, 136): 3 + 2 + 30 + 30, memory 15, then 10 to return.
    want = Outcome(0, 100_000 - 90, 0, keccak256(bytes(136)), {})
    yield make(bytes.fromhex("60885f20") + RETURN_TOP, b"", 100_000, 0, {}, "keccak of fresh memory", want)
    # An empty range ignores an offset past 64 bits: 2 + 3 + 30, then 13 with one word of memory.
    want = Outcome(0, 100_000 - 48, 0, keccak256(b""), {})
    code = b"\x5f\x7f" + b"\xff" * 32 + b"\x20" + RETURN_TOP
    yield make(code, b"", 100_000, 0, {}, "keccak of nothing at a huge offset", want)


def fixed():
    return itertools.chain(matrix(), limbs(), boundaries(), frames(), keccaks(), mappings())


# ----------------------------------------------------------------------- seeded programs

KEYS = [0, 1, 2, 31, *LIMBS]
VALUES = [0, 0, 0, 1, 1, 2, *LIMBS]


def value_of(r):
    return r.choice(VALUES) if r.randrange(4) else cases.operand(r)


def structured(r, keys, writes):
    """Mostly valid code that tracks stack depth. `writes` allows SSTORE and TSTORE."""
    code, depth = bytearray(), 0
    key = lambda: push(r.choice(keys))
    for _ in range(r.randrange(1, 25)):
        kind = r.randrange(14)
        if kind < 4 and writes:
            code += push(value_of(r)) + key() + b"\x55"
        elif kind == 4 and writes:
            code += push(value_of(r)) + key() + b"\x5d"
        elif kind == 5 and writes:  # SSTORE(k2, SLOAD(k1) + x)
            code += push(value_of(r)) + key() + b"\x54\x01" + key() + b"\x55"
        elif kind == 6 and writes and depth:
            code += key() + r.choice((b"\x55", b"\x5d"))
            depth -= 1
        elif kind == 7 and writes:  # for (i = n; i != 0; i--) SSTORE(k, i)
            code += push(r.randrange(1, 12), 1)
            head = len(code)
            code += b"\x5b\x80" + key() + b"\x55\x60\x01\x90\x03\x80" + push(head, 2) + b"\x57\x50"
        elif kind == 8 and writes and depth:  # skip a write when the top of the stack is nonzero
            write = push(value_of(r)) + key() + b"\x55"
            code += push(len(code) + 4 + len(write), 2) + b"\x57" + write + b"\x5b"
            depth -= 1
        elif kind == 9:
            code += push(value_of(r)) + push(r.randrange(512), 2) + b"\x52"
            size = r.choice(RATE_SIZES) if r.randrange(2) else r.randrange(600)
            code += push(size, 2) + push(r.choice((0, 1, 31, 32, r.randrange(256))), 1) + b"\x20"
            depth += 1
        elif kind == 10 and depth >= 3:
            op = r.choice(list(cases.OPS))
            code.append(op)
            depth -= cases.OPS[op][0] - 1
        elif kind == 11:
            code += r.choice((b"\x5a", b"\x59", b"\x36"))
            depth += 1
        else:
            code += key() + r.choice((b"\x54", b"\x54", b"\x5c"))
            depth += 1
        if r.randrange(300) == 0:
            code.append(r.choice(cases.UNDEFINED))
    if r.randrange(10) == 0:
        return bytes(code + r.choice((b"\x00", b"\xfe", b"\x50" * (depth + 1))))
    words = min(depth, 8)
    for i in range(words):
        code += push(32 * i, 2) + b"\x52"
    return bytes(code + push(32 * words, 2) + b"\x5f" + (b"\xf3" if r.randrange(4) else b"\xfd"))


def soup(r):
    """Random opcodes, so keys and hash ranges are whatever the stack holds."""
    code = bytearray()
    for _ in range(r.randrange(1, 80)):
        pick = r.randrange(6)
        if pick < 2:
            code += push(value_of(r)) if r.randrange(3) else push(r.randrange(300))
        elif pick < 4:
            code.append(r.choice(STATE_OPS))
        else:
            op = r.choice(cases.SUPPORTED)
            code.append(op)
            if 0x60 <= op <= 0x7F:
                code += r.randbytes(op - 0x5F)
    return bytes(code[: r.randrange(1, len(code) + 1)])


def generate(seed, index):
    """Case `index` of `seed`. Independent of every other case, so it can be replayed alone."""
    r = random.Random(f"storage:{seed}:{index}")
    keys = r.sample(KEYS, r.randrange(1, 5))
    read_only = r.randrange(8) == 0
    writes = not read_only or r.randrange(4) == 0
    code = structured(r, keys, writes) if r.randrange(6) else soup(r)
    data = r.randbytes(r.randrange(1, 100)) if r.randrange(4) == 0 else b""
    gas = r.randrange(30_000) if r.randrange(4) == 0 else r.randrange(100_000, 1_000_000)
    pre = {k: value_of(r) for k in keys}
    return {"seed": seed, "index": index, **make(code, data, gas, read_only, pre)}
