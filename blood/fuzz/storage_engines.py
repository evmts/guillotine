"""ctypes bindings for `blood_evm_exec_storage` and for the same frame run by Zig.

Blood reports one frame: status, gas left and the uncapped refund. The Zig C ABI reports
one transaction: gas left after the refund cap (EIP-3529) and the calldata floor
(EIP-7623). `Zig` recovers the frame from two transactions:

- `nested` calls the account from a wrapper contract that reads GAS on both sides, which
  gives the frame's gas whatever the refund is.
- `direct` calls the account itself. An access list of unrelated addresses raises the
  transaction's gas until neither the cap nor the floor binds, which exposes the refund.
"""
import ctypes
from collections import namedtuple
from ctypes import POINTER, byref, c_bool, c_char_p, c_size_t, c_uint8, c_uint64, c_void_p

import engines

ACCOUNT = (0x1234).to_bytes(20, "big")
WRAPPER = b"\x33" * 20
CALL, STATICCALL = 0, 3  # CallParams.call_type
ADDRESS_GAS = 2_400  # EIP-2930, per access list address
COLD_CALL = 2_600
SEED_BYTES, RECORD_BYTES = 16, 64
GUARD = b"\xa5" * 32

Outcome = namedtuple("Outcome", "status left refund out slots")
# `extra`: keys outside the prestate that hold a nonzero value afterwards.
Nested = namedtuple("Nested", "success used slots extra")
Direct = namedtuple("Direct", "success left out slots extra")


class AccessListEntry(ctypes.Structure):
    _fields_ = [("address", c_uint8 * 20), ("storage_keys", c_void_p), ("storage_keys_len", c_size_t)]


class AccountState(ctypes.Structure):
    _fields_ = [
        ("address", c_uint8 * 20),
        ("balance", c_uint8 * 32),
        ("nonce", c_uint64),
        ("code", c_void_p),
        ("code_len", c_size_t),
        ("storage_keys", c_void_p),
        ("storage_values", c_void_p),
        ("storage_count", c_size_t),
    ]


class StateDump(ctypes.Structure):
    _fields_ = [("accounts", POINTER(AccountState)), ("accounts_count", c_size_t)]


# ---------------------------------------------------------------------- transaction gas


def base_gas(data, pads):
    """Gas a call transaction pays before its frame starts."""
    return engines.TX_BASE_GAS + sum(16 if b else 4 for b in data) + ADDRESS_GAS * pads


def floor_gas(fork, data):
    """EIP-7623, from Prague."""
    if fork < 17:
        return 0
    return engines.TX_BASE_GAS + sum(40 if b else 10 for b in data)


def settle(total, left, refund, floor):
    """The gas_left of a transaction whose frame ended with `left` and `refund`."""
    used = total - left
    used -= min(refund, used // 5)
    return total - max(used, floor)


def padding(base, used, refund, floor):
    """Fewest decoy addresses, at least 1, that make any refund other than `refund` visible.

    The cap must exceed `refund`, and the gas after the refund must exceed the floor.
    """
    need = max(5 * (refund + 1), refund + floor + 1) - (base + used)
    return max(1, -(-need // ADDRESS_GAS))


def forwarding(gas):
    """Least gas at a CALL that lets it forward `gas` under the 63/64 rule."""
    return gas + gas // 63 + 1


def wrapper(gas, read_only):
    """Forwards calldata to ACCOUNT with `gas`; returns its success flag and the gas between two GASes."""
    value = b"" if read_only else b"\x5f"
    return (
        bytes.fromhex("365f5f37")  # CALLDATACOPY(0, 0, CALLDATASIZE)
        + bytes.fromhex("5a5f5f365f") + value + b"\x61" + ACCOUNT[-2:] + b"\x63" + gas.to_bytes(4, "big")
        + (b"\xfa" if read_only else b"\xf1") + b"\x5a"
        + bytes.fromhex("905f52900360205260405ff3")  # MSTORE(0, success) MSTORE(32, before - after) RETURN(0, 64)
    )


def wrapper_overhead(read_only):
    """Gas between the two GASes apart from the frame: PUSH0s, CALLDATASIZE, two PUSHes, the cold CALL, GAS."""
    return 2 * (4 if read_only else 5) + 6 + COLD_CALL + 2


# ------------------------------------------------------------------------------ engines


class Blood(engines.Blood):
    def __init__(self, path):
        super().__init__(path)
        self.exec_storage = ctypes.CDLL(str(path)).blood_evm_exec_storage
        self.exec_storage.argtypes = [
            c_char_p, c_size_t, c_char_p, c_size_t, c_uint64, c_uint8, c_char_p, c_size_t,
            c_void_p, c_size_t, c_void_p, c_size_t, c_void_p, c_size_t,
        ]
        self.exec_storage.restype = c_uint8
        self.words = (c_uint64 * 3)()

    def execute(self, code, data, gas, read_only, seed, pre):
        """Run one frame on the storage `pre`, a dict. Raises on a result no frame can have."""
        records = b"".join(k.to_bytes(32, "big") + v.to_bytes(32, "big") for k, v in pre.items())
        slots = ctypes.create_string_buffer(records + GUARD, len(records) + len(GUARD))
        for i in range(3):
            self.words[i] = engines.UNWRITTEN
        status = self.exec_storage(
            code, len(code), data, len(data), gas, read_only, seed, len(seed),
            slots, len(records), self.out, engines.OUT_CAP, self.words, 3,
        )
        self.check_trap("blood_evm_exec_storage")
        size, left, refund = self.words
        if size > engines.OUT_CAP or left > gas or refund == engines.UNWRITTEN:
            raise RuntimeError(f"Blood returned status {status} with meta {(size, left, refund)} of {gas} gas")
        if status in (8, 9) and (size or left or refund):
            raise RuntimeError(f"Blood refused with status {status} but left meta {(size, left, refund)}")
        after = slots.raw
        if after[len(records):] != GUARD:
            raise RuntimeError("Blood wrote past the end of `slots`")
        post = {}
        for i, key in enumerate(pre):
            record = after[i * RECORD_BYTES : (i + 1) * RECORD_BYTES]
            if record[:32] != key.to_bytes(32, "big"):
                raise RuntimeError(f"Blood changed the key of record {i}")
            post[key] = int.from_bytes(record[32:], "big")
        return Outcome(status, left, refund, ctypes.string_at(self.out, size), post)


class Zig(engines.Zig):
    """Runs a frame at ACCOUNT, on storage that is exactly `pre`, inside a transaction."""

    def __init__(self, path):
        self.live = {}  # fork: keys that may be nonzero on its handle
        super().__init__(path)
        lib = self.lib
        for name, arguments in (
            ("guillotine_set_storage", [c_void_p, c_char_p, c_char_p, c_char_p]),
            ("guillotine_get_storage", [c_void_p, c_char_p, c_char_p, c_void_p]),
            ("guillotine_set_nonce", [c_void_p, c_char_p, c_uint64]),
            ("guillotine_set_access_list", [c_void_p, c_void_p, c_size_t]),
            ("guillotine_reset_touched", [c_void_p]),
        ):
            function = getattr(lib, name)
            function.argtypes, function.restype = arguments, c_bool
        lib.guillotine_dump_state.argtypes = [c_void_p]
        lib.guillotine_dump_state.restype = POINTER(StateDump)
        lib.guillotine_free_state_dump.argtypes = [POINTER(StateDump)]
        lib.guillotine_free_state_dump.restype = None

    def close(self):
        super().close()
        self.live = {}

    def must(self, name, *arguments):
        if not getattr(self.lib, name)(*arguments):
            raise self.error(name)

    def install(self, fork, codes, pre, pads):
        """Set the state a transaction starts from. Host writes are its original values."""
        self.runs += 1
        if self.runs % self.recycle == 0:
            self.close()
        handle = self.handle(fork)
        for address, code in codes.items():
            self.must("guillotine_set_code", handle, address, code, len(code))
        # An empty account would be deleted when the transaction ends (EIP-161).
        self.must("guillotine_set_nonce", handle, ACCOUNT, 1)
        for key in self.live.get(fork, set()) | set(pre):
            value = pre.get(key, 0)
            self.must("guillotine_set_storage", handle, ACCOUNT, key.to_bytes(32, "big"), value.to_bytes(32, "big"))
        self.live[fork] = set(pre)
        entries = (AccessListEntry * pads)()
        for i, entry in enumerate(entries):
            entry.address[:] = b"\xdd" * 16 + i.to_bytes(4, "big")
        self.must("guillotine_set_access_list", handle, entries if pads else None, pads)
        self.must("guillotine_reset_touched", handle)
        return handle

    def dumped(self, handle):
        """Nonzero slots of ACCOUNT that the last transaction touched."""
        dump = self.lib.guillotine_dump_state(handle)
        if not dump:
            raise self.error("guillotine_dump_state")
        try:
            for account in dump.contents.accounts[: dump.contents.accounts_count]:
                if bytes(account.address) == ACCOUNT:
                    size = 32 * account.storage_count
                    keys = ctypes.string_at(account.storage_keys, size)
                    values = ctypes.string_at(account.storage_values, size)
                    word = lambda raw, at: int.from_bytes(raw[at : at + 32], "big")
                    return {word(keys, at): word(values, at) for at in range(0, size, 32)}
            raise RuntimeError("the Zig state dump does not list the account")
        finally:
            self.lib.guillotine_free_state_dump(dump)

    def storage(self, fork, handle, pre):
        """(values of the keys in `pre`, other keys that are nonzero)."""
        post = {}
        value = ctypes.create_string_buffer(32)
        for key in pre:
            self.must("guillotine_get_storage", handle, ACCOUNT, key.to_bytes(32, "big"), value)
            post[key] = int.from_bytes(value.raw, "big")
        dumped = self.dumped(handle)
        for key in dumped.keys() & post.keys():
            if dumped[key] != post[key]:
                raise RuntimeError(f"Zig's state dump and get_storage disagree about slot {key:#x}")
        extra = dumped.keys() - post.keys()
        self.live[fork] |= extra
        return post, set(extra)

    def transact(self, fork, handle, to, data, total, call_type, pre):
        if total > engines.TX_GAS_CAP:
            raise ValueError(f"transaction gas {total} exceeds the cap")
        params = engines.CallParams(input=data, input_len=len(data), gas=total, call_type=call_type)
        params.caller[:], params.to[:] = engines.CALLER, to
        success, left, out = self.take(self.lib.guillotine_call(handle, byref(params)))
        return success, left, out, *self.storage(fork, handle, pre)

    def direct(self, fork, code, data, gas, read_only, pre, pads):
        handle = self.install(fork, {ACCOUNT: code}, pre, pads)
        call_type = STATICCALL if read_only else CALL
        return Direct(*self.transact(fork, handle, ACCOUNT, data, base_gas(data, pads) + gas, call_type, pre))

    def nested(self, fork, code, data, gas, read_only, pre):
        handle = self.install(fork, {ACCOUNT: code, WRAPPER: wrapper(gas, read_only)}, pre, 0)
        # The margin pays for the wrapper: its calldata copy, the cold call and the return.
        total = base_gas(data, 0) + forwarding(gas) + 100_000
        success, _, out, slots, extra = self.transact(fork, handle, WRAPPER, data, total, CALL, pre)
        if not success or len(out) != 64:
            raise RuntimeError(f"the wrapper contract failed: success={success} output={out.hex()}")
        spent = int.from_bytes(out[32:], "big") - wrapper_overhead(read_only)
        return Nested(out[31] == 1, spent, slots, extra)
