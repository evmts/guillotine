"""Nested call, creation and SELFDESTRUCT inputs. Some fixed cases carry results worked out by hand."""
import random

import ctx_cases
import ctx_engines as ce
import storage_cases as sc
from cases import push
from ctx_engines import ORIGIN, TARGET, WRAPPER, Account

CALL, CALLCODE, DELEGATECALL, STATICCALL = CALL_OPS = (0xF1, 0xF2, 0xF4, 0xFA)
CREATE, CREATE2 = 0xF0, 0xF5
GAS = 400_000
A = b"\xa1" + b"\x0a" * 18 + b"\x01"
B = b"\xb2" + b"\x0b" * 18 + b"\x02"
C = b"\xc3" + b"\x0c" * 18 + b"\x03"
FUNDED = b"\xd4" + b"\x0d" * 18 + b"\x04"
ABSENT = b"\xe5" + b"\x0e" * 18 + b"\x05"
KEYS = (0, 1, 2)
# The fee is zero, so that balances after a transaction are those after its frame.
WORLD = ctx_cases.world_of({**ctx_cases.WORLD, "gas_price": "0x0", "base_fee": 0})
ACCOUNTS = {
    ORIGIN: Account(1 << 100, 1, b""),
    TARGET: Account(1_000, 1, b""),
    WRAPPER: Account(1 << 100, 1, b""),
    A: Account(50, 1, b""),
    B: Account(60, 1, b""),
    C: Account(0, 1, b""),
    FUNDED: Account(9, 0, b""),
}
RETURN_TOP = sc.RETURN_TOP


# ------------------------------------------------------------------------------ addresses


def create_address(sender, nonce):
    """The last 20 bytes of keccak256(rlp([sender, nonce]))."""
    raw = nonce.to_bytes((nonce.bit_length() + 7) // 8, "big")
    item = raw if len(raw) == 1 and raw[0] < 0x80 else bytes([0x80 + len(raw)]) + raw
    body = b"\x94" + sender + item
    return sc.keccak256(bytes([0xC0 + len(body)]) + body)[12:]


def create2_address(sender, salt, init):
    return sc.keccak256(b"\xff" + sender + ce.word(salt) + sc.keccak256(init))[12:]


# ------------------------------------------------------------------------------- programs


def store(data, at):
    """Write `data` to memory at `at`, padded with zeros to whole words."""
    code = b""
    for i in range(0, len(data), 32):
        code += b"\x7f" + data[i : i + 32].ljust(32, b"\x00") + push(at + i) + b"\x52"
    return code


def keep(at):
    """Pop the top of the stack into memory."""
    return push(at) + b"\x52"


def invoke(op, target, value=0, args=(0, 0), ret=(0, 0), gas=None):
    """A call that pushes its success flag. `target` is an address or code that pushes one."""
    to = b"\x73" + target if len(target) == 20 else target
    amount = push(value) if op in (CALL, CALLCODE) else b""
    limit = b"\x5a" if gas is None else push(gas)
    return push(ret[1]) + push(ret[0]) + push(args[1]) + push(args[0]) + amount + to + limit + bytes([op])


def deployer(runtime):
    """Init code that returns `runtime`: CODECOPY(0, 10, size) RETURN(0, size)."""
    return b"\x61" + len(runtime).to_bytes(2, "big") + bytes.fromhex("80600a5f395ff3") + runtime


def create(init, value=0, salt=None, at=0):
    """Store `init` at `at` and create from it, which pushes the address or 0."""
    tail = push(len(init)) + push(at) + push(value)
    return store(init, at) + (tail + b"\xf0" if salt is None else push(salt) + tail + b"\xf5")


def sstore(key, value):
    return push(value) + push(key) + b"\x55"


def tstore(key, value):
    return push(value) + push(key) + b"\x5d"


def halt(target):
    return b"\x73" + target + b"\xff"


def mapped(key):
    """Push keccak256(CALLER . key), the slot of a Solidity mapping entry. Overwrites 64 bytes at 0."""
    return b"\x33\x5f\x52" + push(key) + bytes.fromhex("602052" "60405f20")


RETURN_DATA = bytes.fromhex("3d5f5f3e3d5ff3")  # RETURNDATACOPY(0, 0, size) RETURN(0, size)
REVERT_WORD = push(0xBAD) + bytes.fromhex("5f5260205ffd")


# ---------------------------------------------------------------------------- case format


def make(code, data=b"", gas=GAS, read_only=0, value=0, slots=None, accounts=ACCOUNTS, name=None, expect=None):
    """`accounts` holds balances from before `value` arrives, and no code for TARGET or WRAPPER."""
    case = {
        "kind": "call", "bytecode_hex": code.hex(), "calldata_hex": data.hex(), "gas_limit": gas,
        "read_only": int(read_only), "value": hex(value),
        "slots": [[a.hex(), hex(k), hex(v)] for (a, k), v in (slots or {}).items()],
        "accounts": [[a.hex(), hex(x.balance), x.nonce, x.code.hex()] for a, x in accounts.items()],
    }
    if name is not None:
        case["name"] = name
    if expect is not None:
        case["expect"] = expect
    return case


def slots_of(case):
    return {(bytes.fromhex(a), int(k, 16)): int(v, 16) for a, k, v in case["slots"]}


def frame(case, nested):
    """The frame when ORIGIN calls it, or WRAPPER does. It lists what the case lists, and the coinbase."""
    code, data = bytes.fromhex(case["bytecode_hex"]), bytes.fromhex(case["calldata_hex"])
    gas, read_only, value = case["gas_limit"], case["read_only"], int(case["value"], 16)
    accounts = {
        bytes.fromhex(a): Account(int(balance, 16), nonce, bytes.fromhex(stored))
        for a, balance, nonce, stored in case["accounts"]
    }
    accounts.setdefault(WORLD.coinbase, Account(0, 0, b""))
    caller = ORIGIN
    if nested:
        if gas < ce.STIPEND:  # a CALL with value gives its callee at least the stipend
            value = 0
        caller = WRAPPER
        accounts[WRAPPER] = accounts[WRAPPER]._replace(code=ce.wrapper(gas, value, read_only))
    target = accounts[TARGET]
    accounts[TARGET] = target._replace(balance=target.balance + value, code=code)
    return ce.Frame(code, data, gas, read_only, value, caller, accounts, slots_of(case), WORLD)


def coded(**codes):
    """ACCOUNTS with code at A, B and C."""
    return {**ACCOUNTS, **{globals()[k]: ACCOUNTS[globals()[k]]._replace(code=v) for k, v in codes.items()}}


# ---------------------------------------------------------------------------- fixed cases


def priced():
    """Results from the gas schedule alone. A CALL's operands cost 16 gas, or 15 without value."""
    ok = lambda used, out, refund=0, **more: {
        "status": 0, "used": used, "refund": refund, "output_hex": ce.word(out).hex(), **more}
    row = lambda address, *rest: [address.hex(), *rest]
    add = bytes.fromhex("600554600101600555")  # SSTORE(5, SLOAD(5) + 1): 5,012 gas
    pay = invoke(CALL, A, 7) + RETURN_TOP
    # The 2,300 stipend is not the caller's gas: 16 + 2,600 + 9,000 + 5,012 - 2,300 + 13.
    yield make(pay, slots={(A, 5): 3}, accounts=coded(A=add), name="priced value call", expect=ok(
        14_341, 1, slots=[[A.hex(), "0x5", "0x4"]],
        accounts=[row(TARGET, 993, 1, pay.hex()), row(A, 57, 1, add.hex())]))
    clear = bytes.fromhex("5f6005555f5fa0")  # SSTORE(5, 0) LOG0(0, 0): 5,384 gas
    yield make(invoke(CALL, A) + RETURN_TOP, slots={(A, 5): 3}, accounts=coded(A=clear), name="priced clear and log",
               expect=ok(8_012, 1, 4_800, slots=[[A.hex(), "0x5", "0x0"]]))
    undo = clear + b"\x5f\x5f\xfd"
    yield make(pay, slots={(A, 5): 3}, accounts=coded(A=undo), name="priced child revert", expect=ok(
        14_717, 0, slots=[[A.hex(), "0x5", "0x3"]], accounts=[row(A, 50, 1, undo.hex())]))
    made = create_address(TARGET, 1)
    number = int.from_bytes(made, "big")
    # MSTORE(0, init) CREATE(5, 28, 4), whose init code is RETURN(0, 1).
    code = bytes.fromhex("6360015ff35f526004601c6005f0") + RETURN_TOP
    yield make(code, name="priced create", expect=ok(
        32_240, number, accounts=[row(TARGET, 995, 2, code.hex()), row(made, 5, 1, "00")]))
    # CREATE(5, 30, 2), whose init code is SELFDESTRUCT(CALLER).
    code = bytes.fromhex("6133ff5f526002601e6005f0") + RETURN_TOP
    yield make(code, name="priced create and destroy", expect=ok(
        37_034, number, accounts=[row(TARGET, 1_000, 2, code.hex()), row(made, 0, 0, "")]))


def unlisted():
    """Effects on accounts and slots that the case does not list. Both engines must report them."""
    row = lambda address, *rest: [address.hex(), *rest]
    done = lambda used, refund=0, out=b"", **more: {
        "status": 0, "used": used, "refund": refund, "output_hex": out.hex(), **more}
    # Operands 16, cold access 2,600, value 9,000, new account 25,000, less the stipend; then 13.
    pay = invoke(CALL, ABSENT, 7) + RETURN_TOP
    yield make(pay, name="unlisted recipient of a call", expect=done(
        34_329, out=ce.word(1), accounts=[row(TARGET, 993, 1, pay.hex()), row(ABSENT, 7, 0, "")]))
    # PUSH20, 5,000, cold access, new account.
    code = halt(ABSENT)
    yield make(code, name="unlisted recipient of a selfdestruct", expect=done(
        32_603, accounts=[row(TARGET, 0, 1, code.hex()), row(ABSENT, 1_000, 0, "")]))
    # MSTORE(0, init) CREATE(5, 27, 5), whose init code is SSTORE(1, 5): 22,106 gas.
    made = create_address(TARGET, 1)
    code = b"\x64" + sstore(1, 5) + bytes.fromhex("5f52" "6005601b6005f0") + RETURN_TOP
    yield make(code, name="unlisted slot of a created contract", expect=done(
        54_138, out=ce.word(int.from_bytes(made, "big")), slots=[row(made, "0x1", "0x5")],
        accounts=[row(TARGET, 995, 2, code.hex()), row(made, 5, 1, "")]))
    # m[7] = 42 with m in slot 3, as in `storage_cases.mappings`: 73 gas around the SSTORE.
    slot = int.from_bytes(sc.keccak256(ce.word(7) + ce.word(3)), "big")
    code = bytes.fromhex("60075f52" "6003602052" "602a60405f2055")
    yield make(code, name="unlisted computed slot", expect=done(22_173, slots=[row(TARGET, hex(slot), "0x2a")]))
    # Nothing is left to report after a write that is taken back, or after reads alone.
    code = sstore(9, 1) + sstore(9, 0)
    yield make(code, name="unlisted slot set and cleared", expect=done(
        22_211, 19_900, slots=[row(TARGET, "0x9", "0x0")]))
    code = b"\x73" + ABSENT + b"\x31\x50" + push(9) + b"\x54\x50"  # BALANCE(ABSENT) SLOAD(9)
    yield make(code, name="unlisted reads", expect=done(
        4_710, slots=[row(TARGET, "0x9", "0x0")], accounts=[row(ABSENT, 0, 0, "")]))
    undone = sstore(1, 5) + invoke(CALL, ABSENT, 1) + b"\x5f\x5f\xfd"
    yield make(invoke(CALL, A) + RETURN_TOP, accounts=coded(A=undone), name="unlisted effects undone", expect={
        "status": 0, "output_hex": ce.word(0).hex(), "slots": [row(A, "0x1", "0x0")],
        "accounts": [row(A, 50, 1, undone.hex()), row(ABSENT, 0, 0, "")]})
    # The mapping of each caller: the root's own, and A's when B calls it.
    write = push(5) + mapped(2) + b"\x55"
    code = write + invoke(CALL, B) + invoke(CALL, A, 1) + RETURN_TOP
    yield make(code, accounts=coded(A=write + invoke(CALL, ABSENT, 1), B=invoke(DELEGATECALL, A)), name="unlisted mappings")


DEEP_GAS = 1 << 40  # leaves about 100,000 gas after 1,024 calls that each keep 1/64


def countdown(leaf):
    """Calls itself CALLDATALOAD(0) times. The last frame runs `leaf`, which pushes a success
    flag, and every frame returns 0x100 plus that flag."""
    tail = leaf + bytes.fromhex("1515" "61010001") + RETURN_TOP
    head = bytes.fromhex("5f358061") + (7 + len(tail)).to_bytes(2, "big") + b"\x57"
    again = bytes.fromhex("5b" "60019003" "5f52") + invoke(CALL, TARGET, 0, (0, 32), (0, 32))
    return head + tail + again + bytes.fromhex("50" "60205ff3")


def depths():
    """Call chains at the depth limit: 1,025 frames may be active, and one more may not.

    These need more gas than an Osaka transaction can have, so `fixed` leaves them out.
    """
    row = lambda address, *rest: [address.hex(), *rest]
    # Each frame calls itself, then returns 1 plus what the call returned, or 1 if it was refused.
    # 16 gas of operands, 100 for the warm account, 3 for memory, 21 to add and return.
    count = invoke(CALL, TARGET, ret=(0, 32)) + bytes.fromhex("5f51600101") + RETURN_TOP
    yield make(count, gas=DEEP_GAS, name="depth: frames counted", expect={
        "status": 0, "used": 1_025 * 140, "refund": 0, "output_hex": ce.word(1_025).hex()})
    writes = sstore(5, 1)
    leaves = {
        "CALL": (invoke(CALL, A, 7), A), "CALLCODE": (invoke(CALLCODE, A, 7), TARGET),
        "DELEGATECALL": (invoke(DELEGATECALL, A), TARGET), "STATICCALL": (invoke(STATICCALL, FUNDED), None),
        "CREATE": (create(deployer(b"\x00"), 5), None), "CREATE2": (create(deployer(b"\x00"), 5, 3), None),
    }
    for name, (leaf, writer) in leaves.items():
        code = countdown(leaf)
        for calls in (1_023, 1_024):
            runs = calls == 1_023  # the leaf is in frame 1,024, so what it starts is frame 1,025
            paid = {"CALL": 7, "CREATE": 5, "CREATE2": 5}.get(name, 0) if runs else 0
            nonce = 2 if runs and name.startswith("CREATE") else 1
            yield make(
                code, ce.word(calls), DEEP_GAS, accounts=coded(A=writes), name=f"depth: {name} from frame {calls + 1}",
                expect={
                    "status": 0, "refund": 0, "output_hex": ce.word(0x100 + runs).hex(),
                    "slots": [row(writer, "0x5", hex(int(runs)))] if writer else [],
                    "accounts": [
                        row(TARGET, 1_000 - paid, nonce, code.hex()),
                        row(A, 50 + (paid if name == "CALL" else 0), 1, writes.hex()),
                    ],
                })


def callees():
    return {
        "stop": b"\x00",
        "writes": sstore(1, 5) + tstore(1, 6) + push(1) + b"\x5f\x5f\xa1",
        "clears": sstore(0, 0),
        "context": b"".join(bytes([op]) + keep(32 * i) for i, op in enumerate((0x30, 0x32, 0x33, 0x34, 0x36, 0x47)))
        + b"\x60\xc0\x5f\xf3",
        "echo": bytes.fromhex("365f5f37365ff3"),
        "revert": sstore(1, 5) + tstore(1, 6) + b"\x5f\x5f\xa0" + REVERT_WORD,
        "invalid": sstore(1, 5) + b"\xfe",
        "underflow": sstore(0, 0) + b"\x50",
        "loop": bytes.fromhex("5b5f56"),
        "transient": push(1) + b"\x5c" + RETURN_TOP,
        "destroy": halt(FUNDED),
        "destroy to absent": halt(ABSENT),
        "destroy to self": b"\x30\xff",
        "creates": create(deployer(b"\x5b\x00")) + RETURN_TOP,
    }


def calls():
    report = keep(0x100) + b"\x3d" + keep(0x120) + b"\x47" + keep(0x140) + bytes.fromhex("6101605ff3")
    slots = {(a, k): 7 if k == 0 else 0 for a in (TARGET, A, B) for k in KEYS}
    for kind, body in callees().items():
        for op in CALL_OPS:
            for value in (0, 7, 5_000) if op in (CALL, CALLCODE) else (0,):
                code = store(b"\x11" * 40, 0) + tstore(1, 9) + invoke(op, A, value, (3, 37), (64, 40), 60_000)
                name = f"{op:#04x} {kind} value {value}"
                yield make(code + report, slots=slots, accounts=coded(A=body), name=name)
        # The outer frame fails after the inner one succeeded.
        for title, end in (("revert", REVERT_WORD), ("invalid", b"\xfe")):
            middle = sstore(2, 3) + invoke(CALL, B, 2, gas=60_000) + b"\x50" + end
            code = invoke(CALL, A, 7, gas=150_000) + report
            yield make(code, slots=slots, accounts=coded(A=middle, B=body), name=f"{kind} under a {title}")
        for op in (CALL, DELEGATECALL):
            code = invoke(STATICCALL, A) + report
            middle = invoke(op, B, gas=60_000) + RETURN_TOP
            yield make(code, slots=slots, accounts=coded(A=middle, B=body), name=f"static {op:#04x} {kind}")
        yield make(invoke(CALL, A) + report, read_only=1, slots=slots, accounts=coded(A=body), name=f"static root {kind}")
        root = sstore(1, 1) + invoke(CALL, A, 7, gas=60_000)
        yield make(root + REVERT_WORD, slots=slots, accounts=coded(A=body), value=3, name=f"root revert {kind}")
        yield make(root + b"\xfe", slots=slots, accounts=coded(A=body), value=3, name=f"root halt {kind}")
    for title, target in (("funded", FUNDED), ("absent", ABSENT), ("origin", ORIGIN)):
        for op in CALL_OPS:
            for value in (0, 1) if op in (CALL, CALLCODE) else (0,):
                yield make(invoke(op, target, value) + report, name=f"{op:#04x} {title} value {value}")
        yield make(invoke(CALL, target, 1) * 2 + report, name=f"{title} paid twice")
    yield make(invoke(CALL, A, 1) + report, read_only=1, name="static root sends value")
    yield make(invoke(CALLCODE, A, 1) + report, read_only=1, name="static root CALLCODE with value")
    # Return data: exact copy, one byte too far, cleared by a later call.
    for size in (0, 31, 32, 33):
        copy = push(size) + b"\x5f\x5f\x3e" + push(64) + b"\x5f\xf3"
        code = invoke(CALL, A) + copy
        yield make(code, accounts=coded(A=push(5) + RETURN_TOP), name=f"returndatacopy {size} of 32")
    code = invoke(CALL, A) + invoke(CALL, FUNDED) + b"\x3d" + RETURN_TOP
    yield make(code, accounts=coded(A=push(5) + RETURN_TOP), name="return data replaced")
    # Exact forwarding: gas requests around the 63/64 cap, and gas that runs out in the caller.
    for gas in (0, 1, 2_299, 2_300, 2_301, 30_000, 1 << 64, (1 << 256) - 1):
        for value in (0, 1):
            code = invoke(CALL, A, value, gas=gas) + report
            yield make(code, gas=60_000, accounts=coded(A=b"\x5a" + RETURN_TOP), name=f"gas {gas:#x} value {value}")
    for gas in (*range(2_610, 2_630), *range(11_610, 11_630)):
        yield make(invoke(CALL, A, int(gas > 9_000)), gas=gas, name=f"caller with {gas} gas")
    # Reentrancy: the root writes, A calls back, and the second visit sees both storages.
    first = tstore(0, 1) + sstore(0, 8) + invoke(CALL, A) + b"\x50" + RETURN_DATA
    second = sstore(1, 4) + b"\x5f\x54" + RETURN_TOP
    # JUMPI(second, TLOAD(0)); the six bytes of this jump come first.
    body = b"\x5f\x5c\x61" + (6 + len(first)).to_bytes(2, "big") + b"\x57" + first + b"\x5b" + second
    back = invoke(CALL, TARGET, ret=(0, 32)) + b"\x50\x60\x20\x5f\xf3"
    yield make(body, slots=slots, accounts=coded(A=back), name="reentrant transient lock")
    # Mutual recursion until the gas runs out.
    yield make(invoke(CALL, A) + report, accounts=coded(A=sstore(0, 1) + invoke(CALL, TARGET)), name="mutual recursion")


def creations():
    # Return the word on top of the stack and RETURNDATASIZE.
    end = keep(0x3000) + b"\x3d" + keep(0x3020) + push(64) + push(0x3000) + b"\xf3"
    inits = {
        "empty": b"", "code": deployer(b"\x5b\x00"), "ef": deployer(b"\xef"), "ef00": deployer(b"\xef\x00"),
        "revert": sstore(1, 1) + REVERT_WORD, "invalid": sstore(1, 1) + b"\xfe",
        "writes": sstore(1, 1) + tstore(1, 2) + b"\x5f\x5f\xa0" + push(2) + b"\x5f\xf3",
        "destroy": halt(FUNDED), "destroy to self": b"\x30\xff", "destroy to absent": halt(ABSENT),
        "nested": create(deployer(b"\x00")) + RETURN_TOP,
        "calls the creator": invoke(CALL, TARGET, gas=5_000) + b"\x00",
        "limit": push(24_576) + b"\x5f\xf3", "above the limit": push(24_577) + b"\x5f\xf3",
    }
    for title, init in inits.items():
        gas = 6_000_000 if "limit" in title else GAS
        for salt in (None, 0, 1 << 255):
            for value in (0, 5, 5_000):
                name = f"create {title} salt {salt} value {value}"
                yield make(create(init, value, salt) + end, gas=gas, name=name)
        there = create2_address(TARGET, 3, init)
        for occupant, account, slots in (
            ("balance", Account(3, 0, b""), {}), ("nonce", Account(0, 1, b""), {}),
            ("code", Account(0, 0, b"\x00"), {}), ("storage", Account(1, 0, b""), {(there, 9): 1}),
            ("zero slot", Account(1, 0, b""), {(there, 9): 0}),
        ):
            code = create(init, 5, 3) + end
            yield make(code, gas=gas, slots=slots, accounts={**ACCOUNTS, there: account}, name=f"onto {occupant}: {title}")
        yield make(create(init, 0, 3) + create(init, 0, 3) + end, gas=gas, name=f"create2 twice {title}")
        yield make(create(init, 5) + b"\xfe", gas=gas, name=f"create then halt {title}")
        yield make(create(init) + end, gas=gas, read_only=1, name=f"static create {title}")
    # Init code size (EIP-3860), and deposits that need all the gas or one more.
    for size in (49_152, 49_153):
        for op in (b"\xf0", b"\xf5"):
            yield make(push(0) + push(size) + b"\x5f\x5f" + op + end, name=f"init size {size} {op.hex()}")
    for gas in range(32_230, 32_250):
        code = bytes.fromhex("6360015ff35f526004601c6005f0") + RETURN_TOP
        yield make(code, gas=gas, name=f"create with {gas} gas")
    top = (1 << 64) - 1
    for nonce in (0x7F, 0x80, 0xFF, 0x100, top - 1, top):
        accounts = {**ACCOUNTS, A: Account(50, nonce, create(deployer(b"\x00"), 1) + RETURN_TOP)}
        yield make(invoke(CALL, A, ret=(0, 32)) + b"\x5f\x51" + end, accounts=accounts, name=f"creator nonce {nonce:#x}")
    # A contract made in this transaction is destroyed by a later call, paid again, then called.
    for title, runtime in (("self", b"\x30\xff"), ("funded", halt(FUNDED)), ("caller", b"\x33\xff")):
        code = create(deployer(sstore(1, 2) + runtime), 5) + keep(0x400)
        for value in (0, 3, 4):
            code += invoke(CALL, bytes.fromhex("610400" "51"), value, gas=60_000) + b"\x50"
        code += bytes.fromhex("61040051" "3f") + end
        yield make(code, name=f"created, then destroyed to {title}")
        # The destruction is undone when the frame that asked for it reverts.
        relay = invoke(CALL, b"\x5f\x35", gas=60_000) + REVERT_WORD
        code = create(deployer(runtime), 5) + keep(0x400) + invoke(CALL, A, 0, (0x400, 32), gas=100_000) + end
        yield make(code, accounts=coded(A=relay), name=f"destruction to {title} undone")


def fixed():
    yield from priced()
    yield from unlisted()
    yield from calls()
    yield from creations()


# ----------------------------------------------------------------------- seeded programs

# Memory: call output below 0x300, init code from 0x400, the last created address at MADE.
MADE = 0x3E0
FETCH_MADE = push(MADE) + b"\x51"


def target_of(r):
    """An address, or code that loads the last created address: zero when there is none."""
    return FETCH_MADE if r.randrange(6) == 0 else r.choice((A, B, C, A, B, C, TARGET, FUNDED, ABSENT, ORIGIN))


def body(r, level):
    """Code that leaves the stack as it found it, then ends."""
    code, spot = b"", lambda: push(32 * r.randrange(16)) + b"\x52"
    for _ in range(r.randrange(1, 8)):
        kind = r.randrange(18)
        key = r.choice(KEYS)
        if kind < 2:
            code += sstore(key, r.choice((0, 0, 1, 2, 7)))
        elif kind == 2:
            code += tstore(key, r.choice((0, 1, 9)))
        elif kind == 3:
            code += push(key) + r.choice((b"\x54", b"\x5c")) + spot()
        elif kind == 4:
            topics = r.randrange(5)
            code += b"".join(push(r.randrange(300)) for _ in range(topics))
            code += push(r.randrange(70)) + push(r.randrange(200)) + bytes([0xA0 + topics])
        elif kind < 10:
            op = r.choice((*CALL_OPS, CALL))
            value = r.choice((0, 0, 0, 1, 5, 1 << 90))
            gas = r.choice((None, None, r.randrange(3_000), r.randrange(100_000)))
            args, ret = ((r.randrange(300), r.randrange(80)) for _ in range(2))
            code += invoke(op, target_of(r), value, args, ret, gas) + spot()
        elif kind == 10:
            code += b"\x3d" + spot()
        elif kind == 11:
            size = b"\x3d\x5f" if r.randrange(8) else push(r.randrange(40)) + push(r.randrange(3))
            code += size + push(r.randrange(64)) + b"\x3e"
        elif kind < 14 and level < 2:
            runtime = body(r, level + 1)
            init = r.choice((deployer(runtime), deployer(runtime), deployer(b"\xef" + runtime), runtime))
            salt = r.choice((None, None, 0, 1))
            code += create(init, r.choice((0, 0, 1, 1 << 90)), salt, 0x400) + push(MADE) + b"\x52"
        elif kind == 14:
            code += (b"\x73" + r.choice((A, FUNDED, ABSENT)) if r.randrange(3) else FETCH_MADE)
            code += r.choice((b"\x31", b"\x3b", b"\x3f")) + spot()
        elif kind == 15:  # a computed slot, which no case lists
            code += push(r.choice((0, 1, 3))) + mapped(key) + b"\x55"
        elif kind == 16:
            code += mapped(key) + b"\x54" + spot()
        else:
            code += r.choice((b"\x47", b"\x33", b"\x34", b"\x30", b"\x5a", b"\x38")) + spot()
    pick = r.randrange(16)
    if pick < 2:
        return code + halt(r.choice((A, FUNDED, ABSENT, TARGET)))
    if pick == 2:
        return code + b"\x30\xff"
    if pick == 3:
        return code + b"\xfe"
    if pick < 6:
        return code + b"\x00"
    return code + push(r.choice((0, 5, 32, 512))) + b"\x5f" + (b"\xf3" if pick < 13 else b"\xfd")


def generate(seed, index):
    """Case `index` of `seed`. Independent of every other case, so it can be replayed alone."""
    r = random.Random(f"call:{seed}:{index}")
    root, first, second, third = (body(r, 0) for _ in range(4))
    accounts = {
        a: x._replace(balance=x.balance if a in (ORIGIN, WRAPPER) else r.choice((0, 1, 6, 1_000)))
        for a, x in coded(A=first, B=second, C=third).items()
    }
    # Listed here even when zero. The harness also runs Blood with the zero ones left out.
    slots = {(a, k): r.choice((0, 0, 1, 7)) for a in (TARGET, A, B, C) for k in KEYS}
    read_only = r.randrange(12) == 0
    value = 0 if read_only else r.choice((0, 0, 1, 77))
    gas = r.randrange(40_000) if r.randrange(6) == 0 else r.randrange(100_000, 1_000_000)
    data = r.randbytes(r.randrange(1, 70)) if r.randrange(4) == 0 else b""
    return {"seed": seed, "index": index, **make(root, data, gas, read_only, value, slots, accounts)}
