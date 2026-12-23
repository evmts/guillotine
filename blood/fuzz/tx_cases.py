"""Whole transactions. The hand-computed fixed cases carry exact gas, refunds and balances.

A case holds the prestate, the block and the transaction. Three optional fields judge it:

- `expect`: what Blood must return, worked out from the EIPs.
- `zig_error`: the rule by which Zig must reject the transaction.
- `blood_only`: why Zig cannot judge it. Such a case must expect a refusal.
"""
import random

import call_cases as cc
import ctx_cases
import tx_engines as te
from call_cases import A, ABSENT, B, C, FUNDED, create_address
from cases import push
from ctx_engines import ORIGIN, TARGET, Account, word

GAS = 100_000
GAS_CAP = 1 << 24  # EIP-7825
INIT_CAP = 49_152  # EIP-3860
COINBASE = ctx_cases.COINBASE
RICH = 1 << 100
BASE_FEE, FEE, TIP = 10, 12, 1
WORLD = {
    **ctx_cases.WORLD, "chain_id": 1, "gas_limit": 30_000_000, "base_fee": BASE_FEE, "gas_price": "0x0",
    "blob_hashes": ["v", 0],
}
ACCOUNTS = {a: x for a, x in cc.ACCOUNTS.items() if a != cc.WRAPPER}
DESIGNATOR = b"\xef\x01\x00" + B
CLEAR_LOG = bytes.fromhex("5f6005555f5fa0")  # SSTORE(5, 0) LOG0(0, 0): 5,384 gas, 4,800 refunded
MADE = create_address(ORIGIN, 1)


# ---------------------------------------------------------------------------- gas oracle


def tokens(data):
    return sum(4 if b else 1 for b in data)


def intrinsic(create, data, access_list=()):
    """EIP-2028, EIP-2930 and EIP-3860."""
    gas = 21_000 + 4 * tokens(data) + sum(2_400 + 1_900 * len(keys) for _, keys in access_list)
    return gas + 32_000 + 2 * ((len(data) + 31) // 32) if create else gas


def floor(data):
    """EIP-7623."""
    return 21_000 + 10 * tokens(data)


def price_of(kind, base_fee, max_fee, max_priority):
    return max_fee if kind < 2 else min(max_fee, base_fee + max_priority)


# --------------------------------------------------------------------------- case format


def with_code(codes, accounts=ACCOUNTS):
    out = dict(accounts)
    for address, code in codes.items():
        out[address] = out.get(address, Account(0, 0, b""))._replace(code=code)
    return out


def make(
    kind=2, create=False, sender=ORIGIN, to=TARGET, nonce=1, gas=GAS, chain=1, value=0, fee=FEE, tip=TIP, data=b"",
    access=(), world=None, accounts=ACCOUNTS, slots=None, name=None, **judges,
):
    """`tip` is ignored for types 0 and 1, whose tip cap has to equal the gas price."""
    case = {
        "kind": "tx",
        "tx": {
            "type": kind, "create": bool(create), "sender": sender.hex(), "to": "" if create else to.hex(),
            "nonce": nonce, "gas_limit": gas, "chain_id": chain, "value": hex(value), "max_fee": hex(fee),
            "max_priority": hex(tip if kind >= 2 else fee), "data_hex": data.hex(),
            "access_list": [[a.hex(), [hex(k) for k in keys]] for a, keys in access],
        },
        "world": {**WORLD, **(world or {})},
        "accounts": [[a.hex(), hex(x.balance), x.nonce, x.code.hex()] for a, x in accounts.items()],
        "slots": [[a.hex(), hex(k), hex(v)] for (a, k), v in (slots or {}).items()],
    }
    if name is not None:
        case["name"] = name
    return {**case, **judges}


def sent(case):
    """The `Sent` a case describes."""
    t, raw, number = case["tx"], bytes.fromhex, lambda x: int(x, 16)
    tx = te.Tx(
        t["type"], t["create"], raw(t["sender"]), raw(t["to"]) if not t["create"] else None, t["nonce"],
        t["gas_limit"], t["chain_id"], number(t["value"]), number(t["max_fee"]), number(t["max_priority"]),
        raw(t["data_hex"]), tuple((raw(a), tuple(number(k) for k in keys)) for a, keys in t["access_list"]),
    )
    accounts = {raw(a): Account(number(balance), nonce, raw(code)) for a, balance, nonce, code in case["accounts"]}
    slots = {(raw(a), number(k)): number(v) for a, k, v in case["slots"]}
    return te.Sent(tx, ctx_cases.world_of(case["world"]), accounts, slots)


# ----------------------------------------------------------------------- hand-computed cases


def priced(name, used, status=0, refund=0, out=b"", post=(), slots_after=(), created=None, **fields):
    """A case that must use `used` gas. Adds the sender's and the coinbase's balances to `post`."""
    case = make(name=name, **fields)
    t, base_fee = sent(case).tx, case["world"]["base_fee"]
    price = price_of(t.kind, base_fee, t.max_fee, t.max_priority)
    paid = t.value if status == 0 else 0
    rows = {
        ORIGIN: Account(RICH - paid - used * price, 2, b""),
        COINBASE: Account(used * (price - base_fee), 0, b""),
        **dict(post),
    }
    case["expect"] = {
        "status": status, "used": used, "refund": refund, "output_hex": out.hex(),
        "created": created.hex() if created else None,
        "accounts": [[a.hex(), hex(x.balance), x.nonce, x.code.hex()] for a, x in rows.items()],
        "slots": [[a.hex(), hex(k), hex(v)] for (a, k), v in dict(slots_after).items()],
    }
    return case


def calls():
    for kind in (0, 1, 2):
        yield priced(f"transfer type {kind}", 21_000, kind=kind, to=FUNDED, value=5,
                     post={FUNDED: Account(14, 0, b"")})
    yield priced("legacy without a chain id", 21_000, kind=0, chain=None, to=FUNDED, value=5)
    # A first transfer to a new account costs nothing extra at the top level.
    yield priced("transfer to an absent account", 21_000, to=ABSENT, value=5, post={ABSENT: Account(5, 0, b"")})
    yield priced("nothing sent to an absent account", 21_000, to=ABSENT, post={ABSENT: Account(0, 0, b"")})
    add = bytes.fromhex("600554600101600555")  # SSTORE(5, SLOAD(5) + 1): 5,012 gas
    here = lambda code, value=0: {TARGET: Account(1_000 + value, 1, code)}
    pre = {(TARGET, 5): 3}
    for kind in (0, 1, 2):
        yield priced(f"write type {kind}", 26_012, kind=kind, value=5, accounts=with_code({TARGET: add}), slots=pre,
                     post=here(add, 5), slots_after={(TARGET, 5): 4})
    yield priced("write to an unlisted slot", 21_000 + 3 + 3 + 22_100, accounts=with_code({TARGET: cc.sstore(9, 7)}),
                 slots_after={(TARGET, 9): 7})
    # GASPRICE, then return it: 15 gas. Types 0 and 1 pay the cap, type 2 at most base + tip.
    for kind, tip, want in ((0, 0, 12), (1, 0, 12), (2, 0, 10), (2, 1, 11), (2, 2, 12), (2, 12, 12)):
        code = b"\x3a" + cc.RETURN_TOP
        yield priced(f"gas price type {kind} tip {tip}", 21_015, kind=kind, tip=tip, out=word(want),
                     accounts=with_code({TARGET: code}))
    # Refunds: whole, then capped at a fifth, then beside a floor that decides the gas.
    yield priced("whole refund", 21_584, refund=4_800, accounts=with_code({TARGET: CLEAR_LOG}), slots=pre,
                 slots_after={(TARGET, 5): 0})
    two = cc.sstore(1, 0) + cc.sstore(2, 0)  # 10,010 gas: 31,010 spent, 6,202 is a fifth, 9,600 cleared
    yield priced("capped refund", 24_808, refund=6_202, accounts=with_code({TARGET: two}),
                 slots={(TARGET, 1): 7, (TARGET, 2): 7})
    yield priced("floor above execution", 25_000, data=b"\xff" * 100, accounts=with_code({TARGET: b"\x00"}))
    yield priced("floor counts zero bytes", 22_000, data=bytes(100), accounts=with_code({TARGET: b"\x00"}))
    # 37,000 + 5,005 spent, 4,800 refunded, floor 61,000.
    yield priced("floor above a refund", 61_000, refund=4_800, data=b"\xff" * 1_000, slots=pre,
                 accounts=with_code({TARGET: cc.sstore(5, 0)}))
    # Failure keeps the fee and the nonce, and drops the value, writes, logs and refund.
    undo = CLEAR_LOG + cc.REVERT_WORD
    yield priced("revert", 26_400, status=1, out=word(0xBAD), value=5, slots=pre, accounts=with_code({TARGET: undo}),
                 post=here(undo), slots_after=pre)
    overflow = bytes.fromhex("5b5f5f56")  # leaves one zero on the stack in each round
    for title, status, end in (
        ("out of gas", 2, bytes.fromhex("5b600756")), ("underflow", 3, b"\x50"), ("bad jump", 5, b"\x5f\x56"),
        ("invalid", 6, b"\xfe"),
    ):
        yield priced(f"halt: {title}", GAS, status=status, value=5, slots=pre, slots_after=pre,
                     accounts=with_code({TARGET: CLEAR_LOG + end}), post=here(CLEAR_LOG + end))
    yield priced("halt: overflow", GAS, status=4, value=5, accounts=with_code({TARGET: overflow}), post=here(overflow))


def listed():
    """EIP-2930: every entry and key is charged, and each starts warm."""
    load, query = bytes.fromhex("600554"), b"\x73" + A + b"\x31"
    rows = (
        ("repeated entries", load, [(TARGET, [5, 5]), (TARGET, [])], 2 * 2_400 + 2 * 1_900 + 103),
        ("warm slot", load, [(TARGET, [5])], 2_400 + 1_900 + 103),
        ("another slot", load, [(TARGET, [6])], 2_400 + 1_900 + 2_103),
        ("the slot of another account", load, [(A, [5])], 2_400 + 1_900 + 2_103),
        ("warm account", query, [(A, [])], 2_400 + 103),
        ("another account", query, [(B, [])], 2_400 + 2_603),
        ("empty list", query, [], 2_603),
    )
    for kind in (1, 2):
        for name, code, access, spent in rows:
            yield priced(f"access list type {kind}: {name}", 21_000 + spent, kind=kind, access=access,
                         accounts=with_code({TARGET: code}))


def creations():
    ret = bytes.fromhex("60015ff3")  # RETURN(0, 1): 53,066 intrinsic, 8 to run, 200 to deposit
    for kind in (0, 1, 2):
        yield priced(f"create type {kind}", 53_274, kind=kind, create=True, value=5, data=ret, created=MADE,
                     post={MADE: Account(5, 1, b"\x00")})
    yield priced("create with exact gas", 53_274, create=True, gas=53_274, data=ret, created=MADE)
    yield priced("create one gas short", 53_273, status=2, create=True, gas=53_273, value=5, data=ret,
                 post={MADE: Account(0, 0, b"")})
    yield priced("create from nothing", 53_000, create=True, value=5, created=MADE, post={MADE: Account(5, 1, b"")})
    yield priced("create writes storage", 75_188, create=True, data=cc.sstore(1, 2), created=MADE,
                 slots_after={(MADE, 1): 2})
    yield priced("create reverts", 53_146, status=1, create=True, value=5, out=b"\x2a",
                 data=bytes.fromhex("602a5f5360015ffd"), post={MADE: Account(0, 0, b"")})
    # SELFDESTRUCT(CALLER): the value returns to the sender and the account is gone (EIP-6780).
    yield priced("create destroys itself", 58_036, create=True, value=5, data=b"\x33\xff", created=MADE,
                 post={MADE: Account(0, 0, b""), ORIGIN: Account(RICH - 58_036 * 11, 2, b"")})
    yield priced("create refuses 0xef", GAS, status=2, create=True, value=5, data=bytes.fromhex("60ef5f5360015ff3"),
                 post={MADE: Account(0, 0, b"")})
    size = lambda n: push(n) + b"\x5f\xf3"  # 24,576 bytes: 53,070 + 5 + 3,456 memory + 4,915,200
    code = Account(0, 1, bytes(24_576))
    yield priced("create at the code limit", 4_971_731, create=True, gas=6_000_000, data=size(24_576), created=MADE,
                 post={MADE: code})
    yield priced("create above the code limit", 6_000_000, status=2, create=True, gas=6_000_000, data=size(24_577))
    init = lambda n: bytes(n)  # the first byte is STOP, so the floor decides
    yield priced("init code at the limit", 512_520, create=True, gas=600_000, data=init(INIT_CAP), created=MADE)
    # EIP-7610. A balance alone is no collision.
    for name, there, slots in (
        ("a nonce", Account(3, 1, b""), {}), ("code", Account(3, 0, b"\x00"), {}),
        ("storage", Account(3, 0, b""), {(MADE, 9): 1}),
    ):
        yield priced(f"create onto {name}", GAS, status=2, create=True, value=5, data=ret,
                     accounts={**ACCOUNTS, MADE: there}, slots=slots, post={MADE: there}, slots_after=slots)
    yield priced("create onto a balance", 53_274, create=True, value=5, data=ret, created=MADE,
                 accounts={**ACCOUNTS, MADE: Account(3, 0, b"")}, post={MADE: Account(8, 1, b"\x00")})


def recipients():
    """The coinbase as sender, recipient and new contract, and a sender that pays itself."""
    tipped = 21_000 * TIP
    fee = 21_000 * (BASE_FEE + TIP)
    yield priced("coinbase sends", 21_000, to=FUNDED, value=5, world={"coinbase": ORIGIN.hex()},
                 post={ORIGIN: Account(RICH - 5 - fee + tipped, 2, b""), COINBASE: Account(0, 0, b"")})
    yield priced("coinbase receives", 21_000, to=FUNDED, value=5, world={"coinbase": FUNDED.hex()},
                 post={FUNDED: Account(14 + tipped, 0, b""), COINBASE: Account(0, 0, b"")})
    yield priced("sender pays itself", 21_000, to=ORIGIN, value=5, post={ORIGIN: Account(RICH - fee, 2, b"")})
    data = bytes.fromhex("60015ff3")
    yield priced("coinbase is created", 53_274, create=True, value=5, data=data, created=MADE,
                 world={"coinbase": MADE.hex()},
                 post={MADE: Account(5 + 53_274 * TIP, 1, b"\x00"), COINBASE: Account(0, 0, b"")})
    # SELFDESTRUCT(CALLER): 53,034 intrinsic, 2 + 5,000 to run. The value returns to the sender. The
    # tip is paid before the account is deleted (EIP-6780), so 58,036 wei burn beside the base fee.
    yield priced("coinbase destroys itself", 58_036, create=True, value=5, data=b"\x33\xff", created=MADE,
                 world={"coinbase": MADE.hex()},
                 post={ORIGIN: Account(RICH - 58_036 * (BASE_FEE + TIP), 2, b""), MADE: Account(0, 0, b""),
                       COINBASE: Account(0, 0, b"")})
    # The balance is read during the run, so it shows whether the fee was charged before.
    code = b"\x32\x31" + cc.RETURN_TOP  # BALANCE(ORIGIN): 2 + 100, then 13
    yield priced("fee is charged before the run", 21_115, out=word(RICH - GAS * (BASE_FEE + TIP)),
                 accounts=with_code({TARGET: code}))
    code = b"\x41\x31" + cc.RETURN_TOP  # BALANCE(COINBASE) is zero until the end
    yield priced("tip is paid after the run", 21_115, out=word(0), accounts=with_code({TARGET: code}))


# ----------------------------------------------------------------------------- admission


def rich(balance=RICH, nonce=1, code=b""):
    return {**ACCOUNTS, ORIGIN: Account(balance, nonce, code)}


def admissions():
    """Each limit exactly met, then broken by one. Every broken case breaks one rule."""
    top = (1 << 64) - 1
    no = lambda name, error, **fields: make(
        name=f"invalid: {name}", zig_error=error, expect={"status": te.INVALID}, **fields)
    yield no("nonce too low", "NonceMismatch", nonce=0)
    yield no("nonce too high", "NonceMismatch", nonce=2)
    yield no("last nonce", "NonceOverflow", nonce=top, accounts=rich(nonce=top))
    yield make(name="the nonce before the last", nonce=top - 1, accounts=rich(nonce=top - 1), expect={"status": 0})
    yield priced("block gas limit met", 21_000, world={"gas_limit": GAS})
    yield no("block gas limit", "GasLimitExceedsBlock", world={"gas_limit": GAS - 1})
    yield priced("transaction gas cap met", 21_000, gas=GAS_CAP)
    yield no("transaction gas cap", "GasLimitExceedsCap", gas=GAS_CAP + 1)
    data = b"\xff" * 100  # intrinsic 22,600, floor 25,000
    access = [(A, [1, 2])]  # intrinsic 27,200, floor 21,000
    for name, need, fields in (
        ("base gas", 21_000, {}), ("calldata floor", 25_000, {"data": data}),
        ("access list gas", 27_200, {"access": access}), ("creation gas", 53_000, {"create": True}),
    ):
        yield priced(f"{name} met", need, gas=need, created=MADE if "create" in fields else None, **fields)
        yield no(name, "GasBelowIntrinsic", gas=need - 1, **fields)
    for kind in (0, 1, 2):
        yield priced(f"fee cap at the base fee, type {kind}", 21_000, kind=kind, fee=BASE_FEE, tip=0)
        yield no(f"fee cap below the base fee, type {kind}", "MaxFeeBelowBaseFee", kind=kind, fee=BASE_FEE - 1, tip=0)
        cost = GAS * FEE + 5  # the cap, although type 2 is charged less
        yield make(name=f"exact balance, type {kind}", kind=kind, value=5, accounts=rich(cost), expect={"status": 0})
        yield no(f"balance, type {kind}", "InsufficientBalance", kind=kind, value=5, accounts=rich(cost - 1))
    yield no("tip above the fee cap", "PriorityFeeExceedsMaxFee", tip=FEE + 1)
    yield no("fee of 2^256 wei", "InsufficientBalance", fee=1 << 250, tip=0, accounts=rich(1 << 255))
    yield no("fee and value of 2^256 wei", "InsufficientBalance", value=(1 << 256) - 1, accounts=rich(1 << 255))
    yield no("sender with code", "SenderHasCode", accounts=rich(code=b"\x00"))
    yield no("init code size", "InitcodeTooLarge", create=True, gas=600_000, data=bytes(INIT_CAP + 1))


def refusals():
    """What Zig cannot judge or runs although Blood does not. Only Blood's status is checked."""
    only = lambda name, why, status, **fields: make(name=name, blood_only=why, expect={"status": status}, **fields)
    chain = "the Zig C ABI has no transaction chain id"
    for kind in (0, 1, 2):
        yield only(f"wrong chain id, type {kind}", chain, te.INVALID, kind=kind, chain=2)
    missing = "Blood does not support it"
    for n in (*range(1, 0x12), 0x100):
        to = n.to_bytes(20, "big")
        yield only(f"recipient {n:#x}", missing, 9, to=to)
        yield only(f"nested call to {n:#x}", missing, 9,
                   accounts=with_code({TARGET: cc.sstore(1, 1) + cc.invoke(cc.CALL, to)}))
    yield only("an invalid call to a precompile", missing, te.INVALID, to=(1).to_bytes(20, "big"), nonce=0)
    yield only("delegated recipient", missing, 9, accounts=with_code({TARGET: DESIGNATOR}))
    yield only("delegated sender", missing, 9, accounts=rich(code=DESIGNATOR))
    yield only("delegated call target", missing, 9,
               accounts=with_code({TARGET: cc.invoke(cc.CALL, A), A: DESIGNATOR}))
    for kind in (3, 4):
        yield only(f"type {kind}", missing, 9, kind=kind)
    # The sum of all balances passes 2^256, which no chain can reach.
    full = {**ACCOUNTS, FUNDED: Account((1 << 256) - 1, 0, b"")}
    yield only("recipient balance overflow", "Zig reports a host failure", 8, to=FUNDED, value=1, accounts=full)
    yield only("coinbase balance overflow", "Zig reports a host failure", 8, world={"coinbase": FUNDED.hex()},
               accounts=full)


# ------------------------------------------------------------------- frames as transactions


def from_call(case, create=False, kind=2, access=(), **fields):
    """The frame of a nested call case as a transaction, or its code as init code.

    The gas limit adds the intrinsic gas, so the root frame gets the frame's gas.
    """
    code, data = bytes.fromhex(case["bytecode_hex"]), bytes.fromhex(case["calldata_hex"])
    accounts = {
        bytes.fromhex(a): Account(int(balance, 16), nonce, bytes.fromhex(stored))
        for a, balance, nonce, stored in case["accounts"] if bytes.fromhex(a) != cc.WRAPPER
    }
    accounts = fields.pop("accounts", None) or with_code({TARGET: code}, accounts)
    data = code if create else fields.pop("data", data)
    gas = max(case["gas_limit"] + intrinsic(create, data, access), floor(data))
    fields = {"gas": gas, "value": int(case["value"], 16), "slots": cc.slots_of(case), **fields}
    return make(kind=kind, create=create, data=data, access=access, accounts=accounts, **fields)


def nested():
    """Every fixed nested call case with a writable root: rollback, creation, destruction, return data."""
    for i, case in enumerate(cc.fixed()):
        if not case["read_only"]:
            yield from_call(case, kind=i % 3, name=f"call: {case['name']}")
            yield from_call(case, create=True, kind=i % 3, name=f"init code: {case['name']}")


def handmade():
    for group in (calls, listed, creations, recipients, admissions, refusals):
        yield from group()


def fixed():
    yield from handmade()
    yield from nested()


# ------------------------------------------------------------------------- seeded programs

FAULTS = ("nonce up", "nonce down", "gas", "balance", "fee", "tip", "code", "block")


def random_access(r):
    pool = (ORIGIN, TARGET, A, B, C, FUNDED, ABSENT, COINBASE, (1).to_bytes(20, "big"))
    return [
        (r.choice(pool), [r.choice((*cc.KEYS, 1 << 255)) for _ in range(r.randrange(4))])
        for _ in range(r.randrange(1, 5))
    ]


def generate(seed, index):
    """Case `index` of `seed`. Independent of every other case, so it can be replayed alone."""
    r = random.Random(f"tx:{seed}:{index}")
    base = cc.generate(seed, index)
    kind, create = r.randrange(3), r.randrange(4) == 0
    base_fee = r.choice((0, 7, 10, r.getrandbits(40), (1 << 64) - 1))
    fee = base_fee + r.choice((0, 1, 2, r.getrandbits(40), r.getrandbits(150)))
    tip = r.choice((0, min(1, fee), fee, r.randrange(fee + 1)))
    access = random_access(r) if kind and r.randrange(3) == 0 else []
    coinbase = r.choice((COINBASE, COINBASE, COINBASE, ORIGIN, TARGET, A, ABSENT))
    nonce = r.choice((0, 1, 1, 127, 128, 1 << 40))
    fields = {
        "kind": kind, "create": create, "fee": fee, "tip": tip, "access": access, "nonce": nonce,
        "chain": None if kind == 0 and r.randrange(3) == 0 else 1,
        "world": {"base_fee": base_fee, "coinbase": coinbase.hex()},
    }
    if not create and r.randrange(5) == 0:  # enough calldata for the floor to matter
        fields["data"] = r.choice((bytes(1_000), r.randbytes(1_000)))
    case = from_call(base, **fields)
    t = case["tx"]
    fault = r.choice(FAULTS) if r.randrange(8) == 0 else None
    code = b""
    if fault == "nonce up":
        t["nonce"] += 1
    elif fault == "nonce down" and nonce:
        t["nonce"] -= 1
    elif fault == "gas":
        data = bytes.fromhex(t["data_hex"])
        t["gas_limit"] = max(intrinsic(create, data, access), floor(data)) - 1
    elif fault == "fee" and base_fee:
        t["max_fee"] = hex(base_fee - 1)
        t["max_priority"] = "0x0" if kind == 2 else t["max_fee"]
    elif fault == "tip" and kind == 2:
        t["max_priority"] = hex(fee + 1)
    elif fault == "code":
        code = b"\x00"
    elif fault == "block":
        case["world"]["gas_limit"] = t["gas_limit"] - 1
    elif fault != "balance":
        fault = None
    need = t["gas_limit"] * int(t["max_fee"], 16) + int(t["value"], 16)
    balance = need + r.choice((0, 1, 1_000, RICH))
    if fault == "balance" and need == 0:  # a free transaction cannot be too expensive
        fault = None
    elif fault == "balance":
        balance = need - 1
    for row in case["accounts"]:
        if row[0] == ORIGIN.hex():
            row[1:] = [hex(balance), nonce, code.hex()]
    if fault:
        case.update(fault=fault, expect={"status": te.INVALID})
    return {"seed": seed, "index": index, **case}
