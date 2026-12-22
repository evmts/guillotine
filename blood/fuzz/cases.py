"""Test inputs: the bigint operation oracle, fixed cases, boundary cases and seeded programs."""
import itertools
import random

MASK = (1 << 256) - 1
OP_GAS = 100_000


def signed(x):
    return x - (1 << 256) if x >> 255 else x


def sdiv(a, b):
    a, b = signed(a), signed(b)
    if b == 0:
        return 0
    q = abs(a) // abs(b)
    return (-q if (a < 0) != (b < 0) else q) & MASK


def smod(a, b):
    a, b = signed(a), signed(b)
    if b == 0:
        return 0
    r = abs(a) % abs(b)
    return (-r if a < 0 else r) & MASK


def signextend(a, b):
    if a >= 31:
        return b
    bits = 8 * (a + 1)
    low = b & ((1 << bits) - 1)
    return (low - (1 << bits)) & MASK if low >> (bits - 1) else low


# opcode: (arity, static gas, function of a = top of stack, b, c). EXP adds 50 per exponent byte.
OPS = {
    0x01: (2, 3, lambda a, b, c: (a + b) & MASK),
    0x02: (2, 5, lambda a, b, c: (a * b) & MASK),
    0x03: (2, 3, lambda a, b, c: (a - b) & MASK),
    0x04: (2, 5, lambda a, b, c: a // b if b else 0),
    0x05: (2, 5, lambda a, b, c: sdiv(a, b)),
    0x06: (2, 5, lambda a, b, c: a % b if b else 0),
    0x07: (2, 5, lambda a, b, c: smod(a, b)),
    0x08: (3, 8, lambda a, b, c: (a + b) % c if c else 0),
    0x09: (3, 8, lambda a, b, c: a * b % c if c else 0),
    0x0A: (2, 10, lambda a, b, c: pow(a, b, 1 << 256)),
    0x0B: (2, 5, lambda a, b, c: signextend(a, b)),
    0x10: (2, 3, lambda a, b, c: int(a < b)),
    0x11: (2, 3, lambda a, b, c: int(a > b)),
    0x12: (2, 3, lambda a, b, c: int(signed(a) < signed(b))),
    0x13: (2, 3, lambda a, b, c: int(signed(a) > signed(b))),
    0x14: (2, 3, lambda a, b, c: int(a == b)),
    0x15: (1, 3, lambda a, b, c: int(a == 0)),
    0x16: (2, 3, lambda a, b, c: a & b),
    0x17: (2, 3, lambda a, b, c: a | b),
    0x18: (2, 3, lambda a, b, c: a ^ b),
    0x19: (1, 3, lambda a, b, c: a ^ MASK),
    0x1A: (2, 3, lambda a, b, c: (b >> (8 * (31 - a))) & 0xFF if a < 32 else 0),
    0x1B: (2, 3, lambda a, b, c: (b << a) & MASK if a < 256 else 0),
    0x1C: (2, 3, lambda a, b, c: b >> a if a < 256 else 0),
    0x1D: (2, 3, lambda a, b, c: (signed(b) >> min(a, 256)) & MASK),
    0x1E: (1, 5, lambda a, b, c: 256 - a.bit_length()),
}

SUPPORTED = [
    0x00, *OPS, *range(0x35, 0x3A), *range(0x50, 0x54), *range(0x56, 0x5C), 0x5E, *range(0x5F, 0xA0), 0xF3, 0xFD,
]
UNDEFINED = [0x0C, 0x0F, 0x1F, 0x21, 0xFE]

EDGES = [
    0, 1, 2, 7, 30, 31, 32, 255, 256, 257, (1 << 64) - 1, 1 << 64, (1 << 128) - 1, 1 << 128,
    1 << 192, (1 << 255) - 1, 1 << 255, (1 << 255) + 1, MASK - 1, MASK,
]
TERNARY_EDGES = [0, 1, 2, (1 << 64) - 1, 1 << 128, (1 << 255) - 1, 1 << 255, MASK - 1, MASK]


def push(x, width=None):
    size = (x.bit_length() + 7) // 8 if width is None else width
    return bytes([0x5F + size]) + x.to_bytes(size, "big")


def opcodes(code):
    """The instructions of `code`, without push data. Jumps cannot land inside push data."""
    pc = 0
    while pc < len(code):
        yield code[pc]
        pc += 1 + (code[pc] - 0x5F if 0x60 <= code[pc] <= 0x7F else 0)


def comparable(code, data):
    """Whether some Zig fork gives exact gas however little the program uses: see engines.Zig.prepare."""
    return not data or 0x1E not in opcodes(code)


# ---------------------------------------------------------------------------- operations


def op_case(op, a, b, c):
    return {"kind": "op", "op": op, "a": hex(a), "b": hex(b), "c": hex(c)}


def op_program(op, a, b, c):
    """Bytecode returning op(a, b, c), and the gas it leaves out of OP_GAS."""
    arity, gas, _ = OPS[op]
    if op == 0x0A:
        gas += 50 * ((b.bit_length() + 7) // 8)
    code = b"".join(push(x, 32) for x in reversed((a, b, c)[:arity]))
    # PUSH0 MSTORE (one new word) PUSH1 32 PUSH0 RETURN
    return code + bytes([op]) + bytes.fromhex("5f5260205ff3"), OP_GAS - 3 * arity - gas - 13


def boundaries():
    for op, (arity, _, _) in OPS.items():
        edges = TERNARY_EDGES if arity == 3 else EDGES
        for args in itertools.product(edges, repeat=arity):
            yield op_case(op, *args, *[0] * (3 - arity))


# --------------------------------------------------------------------------- fixed cases


def fixed():
    """Programs whose status, gas and output were worked out by hand from the gas schedule."""
    word = lambda x: x.to_bytes(32, "big").hex()
    ret = "5f5260205ff3"  # return the top of the stack
    rows = [
        ("empty code", "", "", 100, 0, 100, ""),
        ("stop", "00", "", 0, 0, 0, ""),
        ("add and return", "6002600301" + ret, "", 100, 0, 78, word(5)),
        ("clz and return", "60011e" + ret, "", 100, 0, 79, word(255)),
        # Osaka's calldata floor exceeds the standard price by 24 gas per nonzero byte and 6 per
        # zero byte. PUSH0 POP lifts the first program from 23 gas to 27, above that floor.
        ("clz of a nonzero calldata byte", "5f351e5f50" + ret, "01", 100, 0, 73, word(7)),
        ("clz of a zero calldata byte", "5f351e" + ret, "00", 100, 0, 77, word(256)),
        ("clz of calldata with exact gas", "5f351e5f50" + ret, "01", 27, 0, 0, word(7)),
        ("clz of calldata one gas short", "5f351e5f50" + ret, "01", 26, 2, 0, ""),
        ("empty return keeps gas", "5f5ff3", "", 100, 0, 96, ""),
        ("empty return ignores its offset", "5f7f" + "ff" * 32 + "f3", "", 100, 0, 95, ""),
        ("revert with output","60015f5260205ffd", "", 100, 1, 84, word(1)),
        ("empty revert keeps gas", "5f5ffd", "", 100, 1, 96, ""),
        ("exact gas", "6001600201", "", 9, 0, 0, ""),
        ("one gas short", "6001600201", "", 8, 2, 0, ""),
        ("underflow", "01", "", 100, 3, 0, ""),
        ("underflow by one", "5f01", "", 100, 3, 0, ""),
        ("full stack", "5f" * 1024, "", 10_000, 0, 7_952, ""),
        ("overflow", "5f" * 1025, "", 10_000, 4, 0, ""),
        ("jump", "600456fe5b00", "", 100, 0, 88, ""),
        ("jump to a non-JUMPDEST", "5f56", "", 100, 5, 0, ""),
        ("jump into push data", "600456605b00", "", 100, 5, 0, ""),
        ("jump past 64 bits", "6801000000000000000b565b00", "", 100, 5, 0, ""),
        ("untaken jumpi ignores its target", "5f60ff5700", "", 100, 0, 85, ""),
        ("undefined opcode", "0c", "", 100, 6, 0, ""),
        ("invalid", "fe", "", 100, 6, 0, ""),
        ("truncated push", "6101", "", 100, 0, 97, ""),
        ("calldataload pads", "5f35" + ret, "0102", 100, 0, 82, "0102" + "00" * 30),
        ("exp charges two exponent bytes", "61010060020a00", "", 200, 0, 84, ""),
        ("mcopy expands", "60205f60205e00", "", 100, 0, 80, ""),
        ("infinite loop runs out of gas", "5b5f56", "", 5_000, 2, 0, ""),
        # The ABI does not say whether gas or the memory limit is checked first: no exact status.
        ("memory offset past 64 bits", "5f7f" + "ff" * 32 + "52", "", 100_000, None, 0, ""),
        ("return size past 64 bits", "7f" + "ff" * 32 + "5ff3", "", 100_000, None, 0, ""),
    ]
    for name, code, data, gas, status, left, out in rows:
        case = {"kind": "bytecode", "name": name, "bytecode_hex": code, "calldata_hex": data, "gas_limit": gas}
        if not comparable(bytes.fromhex(code), bytes.fromhex(data)):
            case["osaka"] = True
        if status is not None:
            case["expect"] = {"status": status, "gas_left": left, "output_hex": out}
        yield case


# ----------------------------------------------------------------------- seeded programs


def operand(r):
    pick = r.randrange(5)
    if pick == 0:
        return r.choice(EDGES)
    if pick == 1:
        return (r.choice(EDGES) + r.randrange(-3, 4)) & MASK
    if pick == 2:
        return r.randrange(300)
    if pick == 3:
        return r.getrandbits(256)
    return r.getrandbits(r.randrange(1, 257))


def soup(r):
    code = bytearray()
    for _ in range(r.randrange(1, 80)):
        op = r.choice(SUPPORTED) if r.randrange(20) else r.choice(UNDEFINED)
        if r.randrange(3) == 0:
            op = r.choice((0x5F, 0x60, 0x61))
        code.append(op)
        if 0x60 <= op <= 0x7F:
            code += r.randbytes(op - 0x5F)
    # Cutting the end off can leave a PUSH without all of its data.
    return bytes(code[: r.randrange(1, len(code) + 1)])


def structured(r):
    """Mostly valid code: tracks stack depth, then returns or reverts what it computed."""
    code, depth = bytearray(), 0

    def offset():
        return push(r.randrange(2048), 2) if r.randrange(40) else push(operand(r))

    for _ in range(r.randrange(1, 50)):
        kind = r.randrange(10)
        if kind <= 1 or depth < 3:
            code += push(operand(r))
            depth += 1
        elif kind <= 4:
            op = r.choice(list(OPS))
            code.append(op)
            depth -= OPS[op][0] - 1
        elif kind == 5:
            n = r.randrange(1, min(depth, 17))
            dup = r.randrange(2)
            code.append((0x7F if dup else 0x8F) + n)
            depth += dup
        elif kind == 6:
            code.append(r.choice((0x36, 0x38, 0x58, 0x59, 0x5A)))
            depth += 1
        elif kind == 7:
            op = r.choice((0x35, 0x51, 0x52, 0x53, 0x37, 0x39, 0x5E))
            if op in (0x37, 0x39, 0x5E):
                code += push(r.randrange(200), 1) + offset() + offset()
            else:
                code += offset()
                depth += 1 if op in (0x35, 0x51) else -1
            code.append(op)
        elif kind == 8:
            # Forward jump over junk that must not run: JUMP, or JUMPI on a computed condition.
            conditional = r.randrange(2)
            junk = b"" if conditional else bytes([0xFE, 0x60, 0x5B])
            target = len(code) + 4 + len(junk)
            if r.randrange(25) == 0:
                target += r.choice((-1, 1, 1 << 15))
            code += push(target & 0xFFFF, 2) + (b"\x57" if conditional else b"\x56") + junk + b"\x5b"
            depth -= conditional
        else:
            # Countdown loop: i * k is stored to memory on every pass.
            code += push(r.randrange(1, 40), 1)
            head = len(code)
            code += b"\x5b" + push(r.randrange(256), 1) + b"\x81\x02" + push(r.randrange(1024), 2) + b"\x52"
            code += push(1, 1) + b"\x90\x03\x80" + push(head, 2) + b"\x57\x50"
        if r.randrange(400) == 0:
            code.append(r.choice(UNDEFINED))

    words = min(depth, 8)
    for i in range(words):
        code += push(32 * i, 2) + b"\x52"
    return bytes(code + push(32 * words, 2) + b"\x5f" + (b"\xf3" if r.randrange(4) else b"\xfd"))


def program(r):
    code = structured(r) if r.randrange(5) else soup(r)
    data = r.randbytes(r.randrange(1, 100)) if r.randrange(3) == 0 else b""
    return code, data if comparable(code, data) else b""


def operations(seed, start, count):
    """`count` seeded operations: the even case indices of `seed` from `start` on."""
    first = start + start % 2
    return (generate(seed, i) for i in range(first, first + 2 * count, 2))


def generate(seed, index):
    """Case `index` of `seed`. Independent of every other case, so it can be replayed alone."""
    r = random.Random(f"{seed}:{index}")
    if index % 2:
        code, data = program(r)
        gas = r.randrange(1500) if r.randrange(4) == 0 else r.randrange(20_000, 1_000_000)
        case = {"kind": "bytecode", "bytecode_hex": code.hex(), "calldata_hex": data.hex(), "gas_limit": gas}
    else:
        op = r.choice(list(OPS))
        args = [operand(r) if i < OPS[op][0] else 0 for i in range(3)]
        case = op_case(op, *args)
    return {"seed": seed, "index": index, **case}
