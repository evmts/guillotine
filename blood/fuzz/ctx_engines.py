"""ctypes bindings for `blood_evm_exec_ctx` and for the same frame run by Zig.

A `Frame` is everything one frame can observe when it starts. Blood takes it as is. The
Zig C ABI takes a transaction, so `Zig` installs the state from before the transaction
moved value, charged the fee and raised the sender's nonce. Two transactions reach the
same code:

- `direct`: ORIGIN sends the transaction to TARGET, so CALLER equals ORIGIN.
- `nested`: ORIGIN calls WRAPPER, which calls TARGET and reads GAS on both sides. CALLER
  differs from ORIGIN, and the frame's gas is visible whatever the refund is.
"""
import ctypes
from collections import namedtuple
from ctypes import POINTER, byref, c_bool, c_char_p, c_size_t, c_uint8, c_uint64, c_void_p

import engines
import storage_engines as se

# No two of these agree in any 64-bit limb, and TARGET has its top bit set.
ORIGIN = engines.CALLER
TARGET = bytes.fromhex("f1e2d3c4b5a69788796a5b4c3d2e1f0112233445")
WRAPPER = b"\x90" + b"\x33" * 18 + b"\x37"

META_WORDS = 5
LOGS_CAP = 1 << 20  # LOG data costs 8 gas a byte, so frames under 1,000,000 gas stay far below
GUARD = se.GUARD
NESTED_MARGIN = 8_000_000  # pays for the wrapper to copy whatever the frame returns
VALUE_GAS, STIPEND = 9_000, 2_300

World = namedtuple(
    "World",
    "number timestamp gas_limit chain_id coinbase base_fee prev_randao blob_base_fee "
    "block_hashes blob_hashes gas_price",
)
Account = namedtuple("Account", "balance nonce code")
# `accounts` maps 20-byte addresses to the state the frame sees: value already received.
Frame = namedtuple("Frame", "code data gas read_only value caller accounts slots world")
Log = namedtuple("Log", "address topics data")
Outcome = namedtuple("Outcome", "status left refund out logs slots")
Direct = namedtuple("Direct", "success left out logs slots extra")
Nested = namedtuple("Nested", "success used out logs slots extra")


class LogEntry(ctypes.Structure):
    _fields_ = [
        ("address", c_uint8 * 20),
        ("topics", c_void_p),
        ("topics_len", c_size_t),
        ("data", c_void_p),
        ("data_len", c_size_t),
    ]


# ------------------------------------------------------------------------ Blood encoding


def word(x):
    return x.to_bytes(32, "big")


def pack_config(frame, seed):
    w = frame.world
    out = seed + bytes([frame.read_only])
    for address in (TARGET, frame.caller, ORIGIN):
        out += bytes(12) + address
    out += word(frame.value) + word(w.gas_price)
    for x in (w.number, w.timestamp, w.gas_limit, w.chain_id):
        out += x.to_bytes(8, "big")
    out += bytes(12) + w.coinbase + word(w.base_fee) + word(w.prev_randao) + word(w.blob_base_fee)
    for hashes in (w.block_hashes, w.blob_hashes):
        out += len(hashes).to_bytes(2, "big") + b"".join(hashes)
    return out


def pack_account(address, account):
    balance, nonce, code = account
    return address + word(balance) + nonce.to_bytes(8, "big") + len(code).to_bytes(4, "big") + code


def pack_accounts(accounts):
    return b"".join(pack_account(*item) for item in accounts.items())


def pack_slots(slots):
    return b"".join(word(k) + word(v) for k, v in slots.items())


def unpack_logs(raw, count):
    """The `count` logs that fill `raw` exactly."""
    logs, at = [], 0

    def take(size):
        nonlocal at
        if size > len(raw) - at:
            raise RuntimeError(f"Blood log {len(logs)} runs past the {len(raw)} bytes reported")
        at += size
        return raw[at - size : at]

    for _ in range(count):
        address, topics = take(20), take(1)[0]
        if topics > 4:
            raise RuntimeError(f"Blood log {len(logs)} has {topics} topics")
        words = tuple(take(32) for _ in range(topics))
        logs.append(Log(address, words, take(int.from_bytes(take(4), "big"))))
    if at != len(raw):
        raise RuntimeError(f"{count} Blood logs fill {at} of the {len(raw)} bytes reported")
    return tuple(logs)


class Blood(engines.Blood):
    def __init__(self, path):
        super().__init__(path)
        self.exec_ctx = ctypes.CDLL(str(path)).blood_evm_exec_ctx
        self.exec_ctx.argtypes = [
            c_char_p, c_size_t, c_char_p, c_size_t, c_uint64, c_char_p, c_size_t, c_char_p, c_size_t,
            c_void_p, c_size_t, c_void_p, c_size_t, c_void_p, c_size_t, c_void_p, c_size_t,
        ]
        self.exec_ctx.restype = c_uint8
        self.logs = ctypes.create_string_buffer(LOGS_CAP + len(GUARD))
        self.words = (c_uint64 * META_WORDS)()

    def execute(self, frame, seed):
        """Run one frame. Raises on a result no frame can have."""
        config, accounts = pack_config(frame, seed), pack_accounts(frame.accounts)
        records = pack_slots(frame.slots)
        slots = ctypes.create_string_buffer(records + GUARD, len(records) + len(GUARD))
        ctypes.memmove(ctypes.addressof(self.logs) + LOGS_CAP, GUARD, len(GUARD))
        for i in range(META_WORDS):
            self.words[i] = engines.UNWRITTEN
        status = self.exec_ctx(
            frame.code, len(frame.code), frame.data, len(frame.data), frame.gas, config, len(config),
            accounts, len(accounts), slots, len(records), self.logs, LOGS_CAP,
            self.out, engines.OUT_CAP, self.words, META_WORDS,
        )
        self.check_trap("blood_evm_exec_ctx")
        meta = size, left, refund, log_bytes, log_count = tuple(self.words)
        if size > engines.OUT_CAP or left > frame.gas or refund == engines.UNWRITTEN or log_bytes > LOGS_CAP:
            raise RuntimeError(f"Blood returned status {status} with meta {meta} of {frame.gas} gas")
        if status in (8, 9) and any(meta):
            raise RuntimeError(f"Blood refused with status {status} but left meta {meta}")
        after = slots.raw
        guard = ctypes.string_at(ctypes.addressof(self.logs) + LOGS_CAP, len(GUARD))
        if after[len(records) :] != GUARD or guard != GUARD:
            raise RuntimeError("Blood wrote past the end of `slots` or `logs_out`")
        post = {}
        for i, key in enumerate(frame.slots):
            record = after[64 * i : 64 * i + 64]
            if record[:32] != word(key):
                raise RuntimeError(f"Blood changed the key of record {i}")
            post[key] = int.from_bytes(record[32:], "big")
        # Read no more than was reported: copying all of `logs_out` would dominate a run.
        logs = unpack_logs(ctypes.string_at(self.logs, log_bytes), log_count)
        return Outcome(status, left, refund, ctypes.string_at(self.out, size), logs, post)


# ---------------------------------------------------------------------------- the wrapper


def wrapper(gas, value, read_only):
    """Forwards calldata to TARGET so that its frame gets exactly `gas`.

    Returns the success flag, the gas between two GASes, then what the frame returned.
    """
    if value and (read_only or gas < STIPEND):
        raise ValueError("this frame cannot receive value")
    sent = gas - STIPEND if value else gas
    amount = b"" if read_only else b"\x7f" + word(value)
    return (
        bytes.fromhex("365f5f37")  # CALLDATACOPY(0, 0, CALLDATASIZE)
        + bytes.fromhex("5a5f5f365f") + amount + b"\x73" + TARGET + b"\x63" + sent.to_bytes(4, "big")
        + (b"\xfa" if read_only else b"\xf1") + b"\x5a"
        + bytes.fromhex("905f5290036020523d5f60403e3d6040015ff3")
        # MSTORE(0, success) MSTORE(32, before - after)
        # RETURNDATACOPY(64, 0, RETURNDATASIZE) RETURN(0, 64 + RETURNDATASIZE)
    )


def wrapper_overhead(value, read_only, target_is_warm):
    """Gas between the two GASes that the frame itself did not use."""
    # Three PUSH0, CALLDATASIZE, PUSH20 and PUSH4, PUSH32 for the value, the second GAS.
    pushes = 3 * 2 + 2 + 2 * 3 + (0 if read_only else 3) + 2
    return pushes + (100 if target_is_warm else 2_600) + (VALUE_GAS - STIPEND if value else 0)


# -------------------------------------------------------------------------------- Zig


def before(frame, fee):
    """The accounts before a transaction that charges ORIGIN `fee` and starts `frame`."""
    accounts = dict(frame.accounts)

    def change(address, amount, nonce=0):
        old = accounts[address]
        new = old._replace(balance=old.balance + amount, nonce=old.nonce + nonce)
        if new.balance < 0 or new.nonce < 0 or new.balance >> 256:
            raise ValueError(f"no account {address.hex()} can start this frame: {new}")
        accounts[address] = new

    change(TARGET, -frame.value)
    change(frame.caller, frame.value)
    change(ORIGIN, fee, -1)
    return accounts


class Zig(se.Zig):
    """Runs frames on Osaka. Every transaction starts from exactly the state of its frame."""

    def __init__(self, path):
        self.known = set()  # accounts that may be non-empty on the handle
        super().__init__(path)
        lib = self.lib
        for name, arguments in (
            ("guillotine_set_balance", [c_void_p, c_char_p, c_char_p]),
            ("guillotine_set_block_info", [c_void_p, POINTER(engines.BlockInfo)]),
            ("guillotine_set_gas_price", [c_void_p, c_char_p]),
            ("guillotine_set_blob_base_fee", [c_void_p, c_char_p]),
            ("guillotine_set_block_hashes", [c_void_p, c_char_p, c_size_t]),
            ("guillotine_set_blob_hashes", [c_void_p, c_char_p, c_size_t]),
        ):
            function = getattr(lib, name)
            function.argtypes, function.restype = arguments, c_bool

    def close(self):
        super().close()
        self.known = set()

    def install_world(self, handle, w):
        block = engines.BlockInfo(
            number=w.number, timestamp=w.timestamp, gas_limit=w.gas_limit, base_fee=w.base_fee, chain_id=w.chain_id
        )
        block.coinbase[:], block.prev_randao[:] = w.coinbase, word(w.prev_randao)
        # This clears the block hashes and the blob base fee, so it comes first.
        self.must("guillotine_set_block_info", handle, byref(block))
        self.must("guillotine_set_blob_base_fee", handle, word(w.blob_base_fee))
        self.must("guillotine_set_gas_price", handle, word(w.gas_price))
        self.must("guillotine_set_block_hashes", handle, b"".join(w.block_hashes), len(w.block_hashes))
        self.must("guillotine_set_blob_hashes", handle, b"".join(w.blob_hashes), len(w.blob_hashes))

    def install_state(self, handle, accounts, slots):
        for address in self.known | set(accounts):
            balance, nonce, code = accounts.get(address, Account(0, 0, b""))
            self.must("guillotine_set_balance", handle, address, word(balance))
            self.must("guillotine_set_nonce", handle, address, nonce)
            self.must("guillotine_set_code", handle, address, code, len(code))
        self.known = set(accounts)
        live = self.live.get(engines.OSAKA, set())
        for key in live | set(slots):
            self.must("guillotine_set_storage", handle, TARGET, word(key), word(slots.get(key, 0)))
        self.live[engines.OSAKA] = set(slots)

    def install_decoys(self, handle, pads):
        entries = (se.AccessListEntry * pads)()
        for i, entry in enumerate(entries):
            entry.address[:] = b"\xdd" * 16 + i.to_bytes(4, "big")
        self.must("guillotine_set_access_list", handle, entries if pads else None, pads)

    def take_logs(self, result):
        """Read and free one result: (success, gas_left, output, logs)."""
        logs = ()
        if result and result.contents.logs_len:
            r = result.contents
            entries = ctypes.cast(r.logs, POINTER(LogEntry))[: r.logs_len]
            logs = tuple(
                Log(
                    bytes(e.address),
                    tuple(ctypes.string_at(e.topics + 32 * i, 32) for i in range(e.topics_len)),
                    ctypes.string_at(e.data, e.data_len),
                )
                for e in entries
            )
        return (*self.take(result), logs)

    def touched(self, handle):
        """Nonzero slots of TARGET in the state dump."""
        dump = self.lib.guillotine_dump_state(handle)
        if not dump:
            raise self.error("guillotine_dump_state")
        try:
            for account in dump.contents.accounts[: dump.contents.accounts_count]:
                if bytes(account.address) == TARGET:
                    size = 32 * account.storage_count
                    keys = ctypes.string_at(account.storage_keys, size)
                    values = ctypes.string_at(account.storage_values, size)
                    number = lambda raw, at: int.from_bytes(raw[at : at + 32], "big")
                    found = {number(keys, at): number(values, at) for at in range(0, size, 32)}
                    return {k: v for k, v in found.items() if v}
            raise RuntimeError("the Zig state dump does not list the target")
        finally:
            self.lib.guillotine_free_state_dump(dump)

    def poststate(self, handle, slots):
        """(values of the keys in `slots`, other keys that are nonzero)."""
        value, post = ctypes.create_string_buffer(32), {}
        for key in slots:
            self.must("guillotine_get_storage", handle, TARGET, word(key), value)
            post[key] = int.from_bytes(value.raw, "big")
        extra = self.touched(handle).keys() - post.keys()
        self.live[engines.OSAKA] |= extra
        return post, extra

    def transact(self, frame, to, total, call_type, value, pads):
        if total > engines.TX_GAS_CAP:
            raise ValueError(f"transaction gas {total} exceeds the cap")
        self.runs += 1
        if self.runs % self.recycle == 0:
            self.close()
        handle = self.handle(engines.OSAKA)
        self.install_world(handle, frame.world)
        self.install_state(handle, before(frame, total * frame.world.gas_price), frame.slots)
        self.install_decoys(handle, pads)
        self.must("guillotine_reset_touched", handle)
        params = engines.CallParams(input=frame.data, input_len=len(frame.data), gas=total, call_type=call_type)
        params.caller[:], params.to[:], params.value[:] = ORIGIN, to, word(value)
        result = self.take_logs(self.lib.guillotine_call(handle, byref(params)))
        return (*result, *self.poststate(handle, frame.slots))

    def direct(self, frame, pads):
        if frame.caller != ORIGIN:
            raise ValueError("a direct frame is called by the origin")
        total = se.base_gas(frame.data, pads) + frame.gas
        call_type = se.STATICCALL if frame.read_only else se.CALL
        return Direct(*self.transact(frame, TARGET, total, call_type, frame.value, pads))

    def nested(self, frame):
        code = wrapper(frame.gas, frame.value, frame.read_only)
        if frame.caller != WRAPPER or frame.accounts[WRAPPER].code != code:
            raise ValueError("a nested frame is called by the wrapper contract")
        total = se.base_gas(frame.data, 0) + se.forwarding(frame.gas) + NESTED_MARGIN
        success, _, out, logs, slots, extra = self.transact(frame, WRAPPER, total, se.CALL, 0, 0)
        if not success or len(out) < 64:
            raise RuntimeError(f"the wrapper contract failed: success={success} output={out[:64].hex()}")
        spent = int.from_bytes(out[32:64], "big")
        used = spent - wrapper_overhead(frame.value, frame.read_only, frame.world.coinbase == TARGET)
        return Nested(out[31] == 1, used, out[64:], logs, slots, extra)
