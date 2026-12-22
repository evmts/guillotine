"""Context, account query and log inputs. Fixed cases carry results worked out from the EIPs."""
import hashlib
import itertools
import random

import cases
import ctx_engines as ce
import storage_cases as sc
from cases import MASK, push
from ctx_engines import ORIGIN, TARGET, WRAPPER, Account, Log, Outcome, World

ENVIRONMENT = [0x30, 0x32, 0x33, 0x34, 0x3A, *range(0x41, 0x49), 0x4A]  # push one word, pop none
QUERIES = [0x31, 0x3B, 0x3F]  # BALANCE, EXTCODESIZE, EXTCODEHASH
LOGS = [0xA0, 0xA1, 0xA2, 0xA3, 0xA4]
CONTEXT_OPS = [*ENVIRONMENT, *QUERIES, 0x3C, 0x40, 0x49, *LOGS]
UNDEFINED = [*cases.UNDEFINED, 0x4B, 0xA5]
STATIC_GAS = {**dict.fromkeys(ENVIRONMENT, 2), 0x47: 5, 0x40: 20, 0x49: 3}
COLD, WARM = 2_600, 100
GAS = 100_000

# Neighbours of CODED differ from it in one 64-bit limb each.
CODED = bytes.fromhex("8100000000000000c0de00000000000000000abc")
RICH = b"\x44" * 19 + b"\x45"
NONCED = b"\x55" * 19 + b"\x56"
EMPTY = b"\x66" * 19 + b"\x67"  # listed, with nothing in it
COINBASE = b"\xc0" + b"\x77" * 18 + b"\x78"
ABSENT = b"\x88" * 19 + b"\x89"
NEIGHBOURS = [(int.from_bytes(CODED, "big") ^ 1 << bit).to_bytes(20, "big") for bit in (0, 64, 128, 159)]
PRECOMPILES = [n.to_bytes(20, "big") for n in (*range(1, 0x12), 0x100)]
NOT_PRECOMPILES = [n.to_bytes(20, "big") for n in (0, 0x12, 0xFF, 0x101)]
STORED = bytes(i * 37 + 1 & 0xFF for i in range(100))  # the code of CODED

ACCOUNTS = {
    ORIGIN: Account((3 << 130) + 5, 1, b""),
    TARGET: Account((9 << 192) + 7, 1, b""),
    WRAPPER: Account((1 << 70) + 77, 1, b""),
    CODED: Account((1 << 64) + 11, 1, STORED),
    RICH: Account(MASK, 0, b""),
    NONCED: Account(0, 5, b""),
    EMPTY: Account(0, 0, b""),
}


def limbs(a, b, c, d):
    """A word with four different limbs, most significant first."""
    return a << 192 | b << 128 | c << 64 | d


# Hash lists are [salt, count], so that 256 hashes do not make a case 16 KB long.
WORLD = {
    "number": 1_000_000, "timestamp": 0x1122334455667788, "gas_limit": 36_000_001,
    "chain_id": 0xFEDCBA9876543210, "coinbase": COINBASE.hex(), "base_fee": 0xFEDCBA9876543211,
    "prev_randao": hex(limbs(1 << 63, 2, 3, 4)), "blob_base_fee": hex(limbs(1 << 62, 6, 7, 8)),
    "gas_price": hex(limbs(1, 10, 11, 12)), "block_hashes": ["b", 256], "blob_hashes": ["v", 3],
}
ZEROS = {
    "number": 0, "timestamp": 0, "gas_limit": 0, "chain_id": 0, "coinbase": "00" * 20, "base_fee": 0,
    "prev_randao": "0x0", "blob_base_fee": "0x0", "gas_price": "0x0", "block_hashes": ["b", 0], "blob_hashes": ["v", 0],
}
ONES = {
    "number": (1 << 64) - 1, "timestamp": (1 << 64) - 1, "gas_limit": (1 << 64) - 1, "chain_id": (1 << 64) - 1,
    "coinbase": "ff" * 20, "base_fee": (1 << 64) - 1, "prev_randao": hex(MASK), "blob_base_fee": hex(MASK),
    "gas_price": hex((1 << 200) - 1), "block_hashes": ["o", 256], "blob_hashes": ["o", 6],
}


def block_hash(salt, i):
    return hashlib.sha256(f"block:{salt}:{i}".encode()).digest()


def blob_hash(salt, i):
    return b"\x01" + hashlib.sha256(f"blob:{salt}:{i}".encode()).digest()[1:]


def number(raw):
    return int.from_bytes(raw, "big")


# --------------------------------------------------------------------------- case format


def world_of(fields):
    number_, timestamp, gas_limit, chain_id = (fields[k] for k in ("number", "timestamp", "gas_limit", "chain_id"))
    randao, blob_fee, price = (int(fields[k], 16) for k in ("prev_randao", "blob_base_fee", "gas_price"))
    hashes = [
        tuple(make_hash(fields[k][0], i) for i in range(fields[k][1]))
        for k, make_hash in (("block_hashes", block_hash), ("blob_hashes", blob_hash))
    ]
    coinbase = bytes.fromhex(fields["coinbase"])
    return World(number_, timestamp, gas_limit, chain_id, coinbase, fields["base_fee"], randao, blob_fee, *hashes, price)


def make(code, data=b"", gas=GAS, read_only=0, value=0, slots=None, world=WORLD, accounts=ACCOUNTS, name=None, expect=None):
    """`accounts` holds balances from before `value` arrives, and no code for TARGET or WRAPPER."""
    case = {
        "kind": "context", "bytecode_hex": code.hex(), "calldata_hex": data.hex(), "gas_limit": gas,
        "read_only": int(read_only), "value": hex(value), "slots": sc.pairs(slots or {}), "world": world,
        "accounts": [[a.hex(), hex(x.balance), x.nonce, x.code.hex()] for a, x in accounts.items()],
    }
    if name is not None:
        case["name"] = name
    if expect is not None:
        case["expect"] = {
            "status": expect.status, "gas_left": expect.left, "refund": expect.refund,
            "output_hex": expect.out.hex(), "slots": sc.pairs(expect.slots),
            "logs": [[[t.hex() for t in log.topics], log.data.hex()] for log in expect.logs],
        }
    return case


def expected(case):
    """The result of the direct frame. TARGET emits every log."""
    want = case["expect"]
    logs = tuple(
        Log(TARGET, tuple(bytes.fromhex(t) for t in topics), bytes.fromhex(data)) for topics, data in want["logs"]
    )
    out = bytes.fromhex(want["output_hex"])
    return Outcome(want["status"], want["gas_left"], want["refund"], out, logs, sc.slots_of(want["slots"]))


def frame(case, nested, slots):
    """What the frame sees when ORIGIN calls it directly, or through WRAPPER."""
    code, data = bytes.fromhex(case["bytecode_hex"]), bytes.fromhex(case["calldata_hex"])
    gas, read_only, value = case["gas_limit"], case["read_only"], int(case["value"], 16)
    world = world_of(case["world"])
    accounts = {
        bytes.fromhex(a): Account(int(balance, 16), nonce, bytes.fromhex(stored))
        for a, balance, nonce, stored in case["accounts"]
    }
    # The fee recipient is always listed: the harness must reset what a transaction pays it.
    accounts.setdefault(world.coinbase, Account(0, 0, b""))
    caller = ORIGIN
    if nested:
        if gas < ce.STIPEND:  # a CALL with value gives its callee at least the stipend
            value = 0
        caller = WRAPPER
        accounts[WRAPPER] = accounts[WRAPPER]._replace(code=ce.wrapper(gas, value, read_only))
    target = accounts[TARGET]
    accounts[TARGET] = target._replace(balance=target.balance + value, code=code)
    return ce.Frame(code, data, gas, read_only, value, caller, accounts, dict(slots), world)


# --------------------------------------------------------------------------- fixed cases


def call(op, *args):
    """(code, gas of the pushes). `args[0]` ends on top of the stack."""
    return b"".join(push(x) for x in reversed(args)) + bytes([op]), sum(3 if x else 2 for x in args)


def scripted(name, code, spent, out=b"", logs=(), status=0, refund=0, post=None, gas=GAS, **fields):
    """A case that uses `spent` gas, or that halts when `status` is above 1."""
    slots = fields.get("slots") or {}
    left = 0 if status > 1 else gas - spent
    want = Outcome(status, left, refund, out, tuple(logs), slots if post is None else post)
    return make(code, gas=gas, name=name, expect=want, **fields)


def returned(name, code, spent, expected, **fields):
    """A case that returns the word on top of the stack from untouched memory."""
    return scripted(name, code + sc.RETURN_TOP, spent + 13, ce.word(expected), **fields)


def exactly(name, code, spent, logs=(), **fields):
    """The same program with exactly enough gas, and one short."""
    yield scripted(f"{name} exact gas", code, spent, logs=logs, gas=spent, **fields)
    yield scripted(f"{name} one gas short", code, spent, status=sc.OUT_OF_GAS, gas=spent - 1, **fields)


def environment():
    for title, fields, value in (("patterns", WORLD, limbs(1, 2, 3, 4)), ("zeros", ZEROS, 0), ("ones", ONES, 1)):
        w = world_of(fields)
        words = {
            0x30: number(TARGET), 0x32: number(ORIGIN), 0x33: number(ORIGIN), 0x34: value, 0x3A: w.gas_price,
            0x41: number(w.coinbase), 0x42: w.timestamp, 0x43: w.number, 0x44: w.prev_randao, 0x45: w.gas_limit,
            0x46: w.chain_id, 0x47: ACCOUNTS[TARGET].balance + value, 0x48: w.base_fee, 0x4A: w.blob_base_fee,
        }
        for op, want in words.items():
            yield returned(f"environment {title} {op:#04x}", bytes([op]), STATIC_GAS[op], want, world=fields, value=value)
    for op in ENVIRONMENT:
        yield from exactly(f"environment {op:#04x}", bytes([op]), STATIC_GAS[op])
        full = b"\x5f" * 1023 + bytes([op])
        yield scripted(f"environment {op:#04x} fills the stack", full, 2 * 1023 + STATIC_GAS[op])
        yield scripted(f"environment {op:#04x} overflows", b"\x5f" + full, 0, status=4)


def query(op, account):
    balance, nonce, code = account
    if op == 0x31:
        return balance
    if op == 0x3B:
        return len(code)
    return number(sc.keccak256(code)) if balance or nonce or code else 0


def queries():
    nothing = Account(0, 0, b"")
    rows = [
        ("contract", CODED, ACCOUNTS[CODED], COLD), ("funded", RICH, ACCOUNTS[RICH], COLD),
        ("nonce only", NONCED, ACCOUNTS[NONCED], COLD), ("listed but empty", EMPTY, nothing, COLD),
        ("absent", ABSENT, nothing, COLD), ("origin", ORIGIN, ACCOUNTS[ORIGIN], WARM),
        ("wrapper outside its own call", WRAPPER, ACCOUNTS[WRAPPER], COLD), ("coinbase", COINBASE, nothing, WARM),
    ]
    rows += [(f"neighbour {i}", a, nothing, COLD) for i, a in enumerate(NEIGHBOURS)]
    rows += [(f"precompile {number(a):#x}", a, nothing, WARM) for a in PRECOMPILES]
    rows += [(f"not a precompile {number(a):#x}", a, nothing, COLD) for a in NOT_PRECOMPILES]
    for name, address, account, access in rows:
        for op in QUERIES:
            code, pushes = call(op, number(address))
            yield returned(f"query {op:#04x} {name}", code, pushes + access, query(op, account))
    dirty = number(CODED) | MASK >> 160 << 160
    for op in QUERIES:
        code, pushes = call(op, dirty)
        yield returned(f"query {op:#04x} high bits", code, pushes + COLD, query(op, ACCOUNTS[CODED]))
        for name, address, access in (("cold", CODED, COLD), ("warm", COINBASE, WARM)):
            code, pushes = call(op, number(address))
            yield from exactly(f"query {op:#04x} {name}", code, pushes + access)
        yield scripted(f"query {op:#04x} underflow", bytes([op]), 0, status=3)
        # The first access warms the account, whichever opcode makes it and however it is spelled.
        for first in (*QUERIES, 0x3C):
            args = (dirty, 0, 0, 0) if first == 0x3C else (dirty,)
            (one, a), (two, b) = call(first, *args), call(op, number(CODED))
            one, a = (one, a) if first == 0x3C else (one + b"\x50", a + 2)
            yield returned(f"query {op:#04x} after {first:#04x}", one + two, a + COLD + b + WARM, query(op, ACCOUNTS[CODED]))
    # The running account sees its own code.
    for op, want in ((0x3B, len), (0x3F, lambda code: number(sc.keccak256(code)))):
        code = bytes([0x30, op])
        yield returned(f"query {op:#04x} self", code, 2 + WARM, want(code + sc.RETURN_TOP))
    code, value = b"\x30\x31", 1 << 100
    yield returned("query 0x31 self", code, 2 + WARM, ACCOUNTS[TARGET].balance + value, value=value)


def words(size):
    return (size + 31) // 32


def copies():
    rows = [
        (0, 0, 32), (1, 0, 3), (5, 98, 10), (0, 99, 1), (0, 100, 32), (0, 1 << 64, 32), (0, MASK, 7),
        (33, 0, 100), (31, 1, 2), (0, 0, 0), (MASK, MASK, 0), (1 << 64, 0, 0),
    ]
    for title, address, stored in (("contract", CODED, STORED), ("no code", RICH, b"")):
        for at, start, size in rows:
            # MSTORE(0, MASK) first, so that padding with zeros is visible.
            code, pushes = call(0x3C, number(address), at, start, size)
            reach = 32 * max(1, words(at + size) if size else 0)
            memory = bytearray(b"\xff" * 32 + bytes(reach - 32))
            if size:
                memory[at : at + size] = stored[start : start + size].ljust(size, b"\x00")
            spent = 3 + 2 + 3 + pushes + COLD + 3 * words(size) + sc.memory_gas(reach) + 3 + 2
            program = push(MASK) + b"\x5f\x52" + code + push(reach) + b"\x5f\xf3"
            yield scripted(f"extcodecopy {title} {at:#x} {start:#x} {size}", program, spent, bytes(memory))
    code, pushes = call(0x3C, number(CODED), 1, 0, 33)
    yield from exactly("extcodecopy", code, pushes + COLD + 3 * 2 + sc.memory_gas(64))
    yield scripted("extcodecopy underflow", b"\x5f" * 3 + b"\x3c", 0, status=3)
    # The ABI does not say whether gas or the memory limit is checked first: no exact status.
    for at, size in ((MASK, 1), (1 << 64, 1), (0, MASK), ((1 << 64) - 1, 2)):
        yield make(call(0x3C, number(CODED), at, 0, size)[0], name=f"extcodecopy out of range {at:#x} {size:#x}")


def hashes():
    top = (1 << 64) - 1
    for current, count in ((1_000_000, 256), (1_000_000, 3), (1_000_000, 0), (5, 256), (0, 256), (top, 256)):
        world = {**WORLD, "number": current, "block_hashes": ["n", count]}
        asked = {current - d for d in (0, 1, 2, 3, 4, 255, 256, 257)} | {0, current + 1, MASK}
        asked |= {(1 << bit) + max(current - 1, 0) for bit in (64, 128, 192, 255)}
        for n in sorted(x for x in asked if x >= 0):
            age = current - n
            want = number(block_hash("n", age - 1)) if 1 <= age <= min(count, 256) else 0
            code, pushes = call(0x40, n)
            yield returned(f"blockhash {n:#x} at {current} of {count}", code, pushes + 20, want, world=world)
    for count in (0, 1, 3, 6):
        world = {**WORLD, "blob_hashes": ["n", count]}
        for i in sorted({0, 1, 2, 5, 6, count, 1 << 64, (1 << 128) + 1, 1 << 192, MASK}):
            want = number(blob_hash("n", i)) if i < count else 0
            code, pushes = call(0x49, i)
            yield returned(f"blobhash {i:#x} of {count}", code, pushes + 3, want, world=world)
    for op in (0x40, 0x49):
        code, pushes = call(op, 1)
        yield from exactly(f"hash {op:#04x}", code, pushes + STATIC_GAS[op])
        yield scripted(f"hash {op:#04x} underflow", bytes([op]), 0, status=3)


TOPICS = [limbs(1 << 63, 2, 3, 4), 0, MASK, limbs(5, 6, 7, 8)]


def entry(topics, data=b""):
    return Log(TARGET, tuple(ce.word(t) for t in topics), data)


def logs():
    data = random.Random("logs").randbytes(100)
    # CALLDATACOPY(0, 0, CALLDATASIZE)
    fill, filled = b"\x36\x5f\x5f\x37", 3 * 2 + 3 + 3 * words(len(data)) + sc.memory_gas(len(data))
    for n in range(5):
        topics = TOPICS[:n]
        for size in (0, 1, 31, 32, 33, 100, 150):
            for at in (0, 1, 31, 99):
                code, pushes = call(0xA0 + n, at, size, *topics)
                grown = max(sc.memory_gas(at + size) if size else 0, sc.memory_gas(len(data)))
                spent = filled + pushes + 375 * (n + 1) + 8 * size + grown - sc.memory_gas(len(data))
                want = entry(topics, (data + bytes(200))[at : at + size])
                yield scripted(f"log{n} {size} bytes at {at}", fill + code, spent, logs=[want], data=data)
        code, pushes = call(0xA0 + n, 1, 33, *topics)
        spent = pushes + 375 * (n + 1) + 8 * 33 + sc.memory_gas(64)
        yield from exactly(f"log{n}", code, spent, logs=[entry(topics, bytes(33))])
        # A static frame pays for the log before it is refused (execution-specs log.py).
        yield scripted(f"log{n} static", code, 0, status=sc.WRITE_PROTECTION, gas=spent, read_only=1)
        yield scripted(f"log{n} static one gas short", code, 0, status=sc.OUT_OF_GAS, gas=spent - 1, read_only=1)
        yield scripted(f"log{n} underflow", b"\x5f" * (n + 1) + bytes([0xA0 + n]), 0, status=3)
        code, pushes = call(0xA0 + n, MASK, 0, *topics)
        yield scripted(f"log{n} of nothing at a huge offset", code, pushes + 375 * (n + 1), logs=[entry(topics)])
    for at, size in ((MASK, 1), (1 << 64, 1), (0, MASK), (0, 1 << 64), (MASK - 9, 20), ((1 << 64) - 1, 2)):
        yield make(call(0xA0, at, size)[0], name=f"log0 out of range {at:#x} {size:#x}")


def rollbacks():
    """Several logs, and logs beside storage writes, kept and dropped."""
    parts = [((0, 0), []), ((0, 32), [1]), ((0, 32), [1]), ((31, 1), [2, 1]), ((0, 0), [1, 2]), ((0, 0), [])]
    body, spent, kept = push(0x2A) + b"\x5f\x52", 3 + 2 + 3 + 3, []
    memory = ce.word(0x2A)
    for (at, size), topics in parts:
        code, pushes = call(0xA0 + len(topics), at, size, *topics)
        body += code
        spent += pushes + 375 * (len(topics) + 1) + 8 * size
        kept.append(entry(topics, memory[at : at + size]))
    yield scripted("logs keep their order", body, spent, logs=kept)
    # SSTORE(1, 0) clears a cold slot: 5,000 gas and a 4,800 refund.
    body, spent, before, after = body + b"\x5f\x60\x01\x55", spent + 2 + 3 + 5_000, {1: 7}, {1: 0}
    back = b"\x60\x20\x5f"
    yield scripted("logs and a write", body + back + b"\xf3", spent + 5, memory, kept, 0, 4_800, after, slots=before)
    yield scripted("logs then revert", body + back + b"\xfd", spent + 5, memory, status=1, slots=before)
    yield scripted("logs then invalid", body + b"\xfe", 0, status=6, slots=before)
    yield scripted("logs then underflow", body + b"\x50", 0, status=3, slots=before)
    yield scripted("logs then a bad jump", body + b"\x5f\x56", 0, status=5, slots=before)
    yield scripted("logs then out of gas", body + b"\x5b", spent, status=2, slots=before, gas=spent)


def fixed():
    return itertools.chain(environment(), queries(), copies(), hashes(), logs(), rollbacks())


# ----------------------------------------------------------------------- seeded programs

POOL = [ORIGIN, TARGET, WRAPPER, CODED, CODED, RICH, NONCED, EMPTY, COINBASE, ABSENT, *NEIGHBOURS]
SMALL = [PRECOMPILES[0], PRECOMPILES[-2], PRECOMPILES[-1], *NOT_PRECOMPILES]


def address_word(r):
    pick = r.randrange(8)
    raw = r.choice(SMALL) if pick == 0 else r.randbytes(20) if pick == 1 else r.choice(POOL)
    return number(raw) | (r.getrandbits(96) << 160 if r.randrange(3) == 0 else 0)


def block_word(r, current):
    if r.randrange(8) == 0:
        return cases.operand(r)
    near = max(0, current - r.choice((-1, 0, 1, 2, 254, 255, 256, 257, 258, r.randrange(300))))
    return near + (1 << r.choice((64, 128, 192)) if r.randrange(10) == 0 else 0)


def structured(r, keys, writes, current):
    """Mostly valid code that tracks stack depth. `writes` allows LOG, SSTORE and TSTORE."""
    code, depth = bytearray(), 0
    offset = lambda: push(r.randrange(300)) if r.randrange(40) else push(cases.operand(r))
    size = lambda: push(r.choice((0, 1, 31, 32, 33, r.randrange(300))))
    for _ in range(r.randrange(1, 30)):
        kind = r.randrange(16)
        if kind < 3:
            code.append(r.choice(ENVIRONMENT))
            depth += 1
        elif kind < 6:
            code += push(address_word(r)) + bytes([r.choice(QUERIES)])
            depth += 1
        elif kind == 6:
            code += push(block_word(r, current)) + b"\x40"
            depth += 1
        elif kind == 7:
            code += push(r.randrange(8) if r.randrange(5) else cases.operand(r)) + b"\x49"
            depth += 1
        elif kind == 8:
            code += size() + offset() + offset() + push(address_word(r)) + b"\x3c"
        elif kind < 12 and writes:
            topics = r.randrange(5)
            have = r.randrange(min(depth, topics) + 1)  # the deepest topics come from the program
            code += b"".join(push(cases.operand(r)) for _ in range(topics - have))
            code += size() + offset() + bytes([0xA0 + topics])
            depth -= have
        elif kind == 12:
            code += push(cases.operand(r)) + offset() + b"\x52"
        elif kind == 13:
            if writes:
                code += push(sc.value_of(r)) + push(r.choice(keys)) + r.choice((b"\x55", b"\x55", b"\x5d"))
            code += push(r.choice(keys)) + r.choice((b"\x54", b"\x5c"))
            depth += 1
        elif kind == 14 and depth >= 3:
            op = r.choice(list(cases.OPS))
            code.append(op)
            depth -= cases.OPS[op][0] - 1
        elif depth:  # use a computed word as an address, block number or index
            code.append(r.choice((*QUERIES, 0x40, 0x49)))
        if r.randrange(300) == 0:
            code.append(r.choice(UNDEFINED))
    if r.randrange(10) == 0:
        return bytes(code + r.choice((b"\x00", b"\xfe", b"\x50" * (depth + 1))))
    count = min(depth, 8)
    for i in range(count):
        code += push(32 * i, 2) + b"\x52"
    return bytes(code + push(32 * count, 2) + b"\x5f" + (b"\xf3" if r.randrange(4) else b"\xfd"))


def soup(r, current):
    """Random opcodes, so addresses, ranges and topics are whatever the stack holds."""
    code = bytearray()
    for _ in range(r.randrange(1, 80)):
        pick = r.randrange(8)
        if pick < 3:
            code += push(r.choice((r.randrange(300), cases.operand(r), address_word(r), block_word(r, current))))
        elif pick < 6:
            code.append(r.choice(CONTEXT_OPS))
        else:
            op = r.choice(sc.STATE_OPS if pick == 6 else cases.SUPPORTED)
            code.append(op)
            if 0x60 <= op <= 0x7F:
                code += r.randbytes(op - 0x5F)
    return bytes(code[: r.randrange(1, len(code) + 1)])


def random_world(r):
    u64 = lambda: r.choice((0, 1, (1 << 64) - 1, r.getrandbits(64), r.getrandbits(32)))
    return {
        "number": r.choice((0, 1, 5, 255, 256, 257, (1 << 64) - 1, r.getrandbits(64), r.getrandbits(24))),
        "timestamp": u64(), "gas_limit": u64(), "chain_id": u64(), "base_fee": u64(),
        "coinbase": r.choice((COINBASE, COINBASE, TARGET, CODED, ORIGIN, ABSENT)).hex(),
        "prev_randao": hex(cases.operand(r)), "blob_base_fee": hex(cases.operand(r)),
        # The fee, price * gas, has to fit a balance.
        "gas_price": hex(r.choice((0, 1, r.getrandbits(64), r.getrandbits(200)))),
        "block_hashes": [f"{r.getrandbits(32):x}", r.choice((0, 1, 3, 255, 256, 256))],
        "blob_hashes": [f"{r.getrandbits(32):x}", r.choice((0, 0, 1, 3, 6))],
    }


def random_accounts(r):
    balance = lambda: r.choice((0, 1, r.getrandbits(64), r.getrandbits(128), r.getrandbits(250)))
    code = bytes([r.choice((0x00, 0x60, 0xFE))]) + r.randbytes(r.choice((0, 1, 31, 32, 135, 136, r.randrange(300))))
    return {
        ORIGIN: Account(balance(), r.choice((1, 2, 1 << 40)), b""),
        TARGET: Account(balance(), 1, b""),
        WRAPPER: Account(balance(), 1, b""),
        CODED: Account(balance(), r.randrange(2), code),
        RICH: Account(r.choice((MASK, 1, r.getrandbits(256))), 0, b""),
        NONCED: Account(0, r.choice((1, (1 << 64) - 1)), b""),
        EMPTY: Account(0, 0, b""),
    }


def generate(seed, index):
    """Case `index` of `seed`. Independent of every other case, so it can be replayed alone."""
    r = random.Random(f"context:{seed}:{index}")
    world, accounts = random_world(r), random_accounts(r)
    keys = r.sample(sc.KEYS, r.randrange(1, 4))
    read_only = r.randrange(8) == 0
    writes = not read_only or r.randrange(4) == 0
    structure = r.randrange(6)
    code = structured(r, keys, writes, world["number"]) if structure else soup(r, world["number"])
    data = r.randbytes(r.randrange(1, 100)) if r.randrange(4) == 0 else b""
    gas = r.randrange(30_000) if r.randrange(4) == 0 else r.randrange(GAS, 1_000_000)
    value = 0 if read_only or r.randrange(2) else r.choice((1, r.getrandbits(64), r.getrandbits(250)))
    slots = {k: sc.value_of(r) for k in keys}
    return {"seed": seed, "index": index, **make(code, data, gas, read_only, value, slots, world, accounts)}
