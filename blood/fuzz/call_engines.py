"""ctypes bindings for `blood_evm_exec_tx_frame` and for the same frame run by Zig.

The frame and the two transactions that reach it are those of `ctx_engines`. Here storage
belongs to many accounts, so `Frame.slots` maps (address, key) pairs to values, and the
state after the run includes every balance, nonce and code.

Both engines report the whole state they changed, listed by the caller or not. A `State`
holds no zero slot and no empty account, so equal states compare equal.
"""
import ctypes
from collections import namedtuple
from ctypes import POINTER, byref, c_bool, c_char_p, c_size_t, c_uint8, c_uint64, c_void_p

import ctx_engines as ce
import engines
import storage_engines as se
from ctx_engines import ORIGIN, Account, word

SLOT_BYTES, META_WORDS = 84, 7
SLOTS_CAP = LOGS_CAP = ACCOUNTS_CAP = 1 << 20
FILLER = 0xA5
GUARD = bytes([FILLER]) * 64

# `slots` and `accounts` hold what Blood reported: nothing unless status is 0. The records
# that the frame did not list are named again in `new_accounts` and `new_slots`, in the
# order reported.
Outcome = namedtuple("Outcome", "status left refund out logs slots accounts new_accounts new_slots")
State = namedtuple("State", "slots accounts")


def nonempty(accounts):
    """EIP-161: an empty account and an absent one are the same."""
    return {a: x for a, x in accounts.items() if x != (0, 0, b"")}


def nonzero(slots):
    return {at: value for at, value in slots.items() if value}


def rolled_back(frame):
    """The accounts after `frame` fails: its value returns, the sender's nonce stays raised."""
    accounts = ce.before(frame, 0)
    accounts[ORIGIN] = accounts[ORIGIN]._replace(nonce=accounts[ORIGIN].nonce + 1)
    return accounts


def settled(frame, ran):
    """The State after a transaction whose frame ended as `ran`."""
    if ran.status != 0:
        return State(nonzero(frame.slots), nonempty(rolled_back(frame)))
    return State(nonzero(ran.slots), nonempty(ran.accounts))


# --------------------------------------------------------------------------------- Blood


def pack_slots(slots):
    return b"".join(address + word(key) + word(value) for (address, key), value in slots.items())


def unpack_slots(raw):
    """The ((address, key), value) records that fill `raw` exactly."""
    if len(raw) % SLOT_BYTES:
        raise RuntimeError(f"Blood reported {len(raw)} bytes of slots, not whole records")
    records = [raw[at : at + SLOT_BYTES] for at in range(0, len(raw), SLOT_BYTES)]
    return [((r[:20], int.from_bytes(r[20:52], "big")), int.from_bytes(r[52:], "big")) for r in records]


def unpack_accounts(raw):
    """The (address, Account) records that fill `raw` exactly."""
    found, at = [], 0
    while at < len(raw):
        size = int.from_bytes(raw[at + 60 : at + 64], "big")
        end = at + 64 + size
        if len(raw) < at + 64 or len(raw) < end:
            raise RuntimeError(f"Blood account {len(found)} runs past the {len(raw)} bytes reported")
        number = lambda a, b: int.from_bytes(raw[at + a : at + b], "big")
        found.append((raw[at : at + 20], Account(number(20, 52), number(52, 60), raw[at + 64 : end])))
        at = end
    return found


def unlisted(what, found, listed):
    """Names in `found` after the listed ones, which must come first, in order, once each."""
    names, listed = [name for name, _ in found], list(listed)
    if names[: len(listed)] != listed or len(set(names)) != len(names):
        raise RuntimeError(f"Blood reported the {what} {names} for the listed {listed}")
    return tuple(names[len(listed) :])


class Output:
    """A buffer Blood writes to. Between runs every byte of it is filler."""

    def __init__(self, cap):
        self.cap = cap
        self.raw = ctypes.create_string_buffer(cap + len(GUARD))
        ctypes.memset(self.raw, FILLER, cap + len(GUARD))

    def take(self, size):
        """(the first `size` bytes, whether the bytes after them and after the end are filler)."""
        start = ctypes.addressof(self.raw)
        data = ctypes.string_at(start, size)
        clean = all(ctypes.string_at(start + at, len(GUARD)) == GUARD for at in (size, self.cap))
        ctypes.memset(start, FILLER, size + len(GUARD))
        ctypes.memset(start + self.cap, FILLER, len(GUARD))
        return data, clean


class Blood(engines.Blood):
    def __init__(self, path):
        super().__init__(path)
        self.exec_frame = ctypes.CDLL(str(path)).blood_evm_exec_tx_frame
        self.exec_frame.argtypes = [
            c_char_p, c_size_t, c_char_p, c_size_t, c_uint64, c_char_p, c_size_t, c_void_p, c_size_t,
            c_void_p, c_size_t, c_void_p, c_size_t, c_void_p, c_size_t, c_void_p, c_size_t, c_void_p, c_size_t,
            c_void_p, c_size_t,
        ]
        self.exec_frame.restype = c_uint8
        # In the order of the arguments: slots_out, accounts_out, logs_out, out.
        self.outputs = [Output(cap) for cap in (SLOTS_CAP, ACCOUNTS_CAP, LOGS_CAP, engines.OUT_CAP)]
        self.words = (c_uint64 * (META_WORDS + 1))()

    def execute(self, frame, seed):
        """Run one frame. Raises on a result no frame can have."""
        config = ce.pack_config(frame, seed)
        inputs = [ce.pack_accounts(frame.accounts), pack_slots(frame.slots)]
        given = [ctypes.create_string_buffer(raw + GUARD, len(raw) + len(GUARD)) for raw in inputs]
        for i in range(len(self.words)):
            self.words[i] = engines.UNWRITTEN
        status = self.exec_frame(
            frame.code, len(frame.code), frame.data, len(frame.data), frame.gas, config, len(config),
            *(x for buffer, raw in zip(given, inputs) for x in (buffer, len(raw))),
            *(x for output in self.outputs for x in (output.raw, output.cap)),
            self.words, META_WORDS,
        )
        *meta, beyond = self.words
        size, left, refund, log_bytes, log_count, account_bytes, slot_bytes = meta
        sizes = (slot_bytes, account_bytes, log_bytes, size)
        fits = [n <= output.cap for n, output in zip(sizes, self.outputs)]
        # Take every buffer before any check can raise, so that the next run starts clean.
        taken = [output.take(n if fit else 0) for n, fit, output in zip(sizes, fits, self.outputs)]
        self.check_trap("blood_evm_exec_tx_frame")
        if not all(fits) or left > frame.gas or refund == engines.UNWRITTEN:
            raise RuntimeError(f"Blood returned status {status} with meta {meta} of {frame.gas} gas")
        if (status == 1 and any(meta[2:])) or (status > 1 and any(meta)):
            raise RuntimeError(f"Blood failed with status {status} but left meta {meta}")
        if beyond != engines.UNWRITTEN or any(buffer.raw != raw + GUARD for buffer, raw in zip(given, inputs)):
            raise RuntimeError("Blood wrote to an input or past the end of `meta`")
        if not all(clean for _, clean in taken):
            raise RuntimeError(f"Blood wrote bytes that meta {meta} does not report")
        raw_slots, raw_accounts, raw_logs, out = (data for data, _ in taken)
        slots, accounts = unpack_slots(raw_slots), unpack_accounts(raw_accounts)
        new_slots = new_accounts = ()
        if status == 0:
            new_slots = unlisted("slots", slots, frame.slots)
            new_accounts = unlisted("accounts", accounts, frame.accounts)
        logs = ce.unpack_logs(raw_logs, log_count)
        return Outcome(status, left, refund, out, logs, dict(slots), dict(accounts), new_accounts, new_slots)


# ----------------------------------------------------------------------------------- Zig


class Zig(ce.Zig):
    """As `ctx_engines.Zig`, with storage and results for every account.

    `direct` and `nested` return a `State` where that class returns the target's slots.
    `fork` is Osaka except for call depth: Osaka's transaction gas cap keeps every call
    chain far from the depth limit, and Cancun has no cap.
    """

    def __init__(self, path, fork=engines.OSAKA):
        self.fork = fork
        self.filled = set()  # (address, key) pairs that may be nonzero on the handle
        self.accessed = (), ()  # addresses and (address, key) pairs that the last result names
        super().__init__(path)
        for name, arguments in (
            ("guillotine_get_balance", [c_void_p, c_char_p, c_void_p]),
            ("guillotine_get_nonce", [c_void_p, c_char_p, POINTER(c_uint64)]),
            ("guillotine_get_code", [c_void_p, c_char_p, POINTER(c_void_p), POINTER(c_size_t)]),
        ):
            function = getattr(self.lib, name)
            function.argtypes, function.restype = arguments, c_bool
        self.lib.guillotine_free_code.argtypes = [c_void_p, c_size_t]
        self.lib.guillotine_free_code.restype = None

    def close(self):
        super().close()
        self.filled = set()

    def install_state(self, handle, accounts, slots):
        for address in self.known | set(accounts):
            balance, nonce, code = accounts.get(address, Account(0, 0, b""))
            self.must("guillotine_set_balance", handle, address, word(balance))
            self.must("guillotine_set_nonce", handle, address, nonce)
            self.must("guillotine_set_code", handle, address, code, len(code))
        for address, key in self.filled | set(slots):
            value = slots.get((address, key), 0)
            self.must("guillotine_set_storage", handle, address, word(key), word(value))
        self.known, self.filled = set(accounts), set(slots)

    def account(self, handle, address):
        balance, nonce = ctypes.create_string_buffer(32), c_uint64()
        code, size = c_void_p(), c_size_t()
        self.must("guillotine_get_balance", handle, address, balance)
        self.must("guillotine_get_nonce", handle, address, byref(nonce))
        self.must("guillotine_get_code", handle, address, byref(code), byref(size))
        try:
            stored = ctypes.string_at(code, size.value) if size.value else b""
        finally:
            self.lib.guillotine_free_code(code, size)
        return Account(int.from_bytes(balance.raw, "big"), nonce.value, stored)

    def slot(self, handle, at):
        value = ctypes.create_string_buffer(32)
        self.must("guillotine_get_storage", handle, at[0], word(at[1]), value)
        return int.from_bytes(value.raw, "big")

    def dumped(self, handle):
        """(accounts, nonzero slots) in the state dump, which omits empty accounts."""
        dump = self.lib.guillotine_dump_state(handle)
        if not dump:
            raise self.error("guillotine_dump_state")
        try:
            accounts, slots = {}, {}
            for x in dump.contents.accounts[: dump.contents.accounts_count]:
                address, size = bytes(x.address), 32 * x.storage_count
                code = ctypes.string_at(x.code, x.code_len) if x.code_len else b""
                accounts[address] = Account(int.from_bytes(bytes(x.balance), "big"), x.nonce, code)
                keys, values = (ctypes.string_at(p, size) if size else b"" for p in (x.storage_keys, x.storage_values))
                for at in range(0, size, 32):
                    slots[address, int.from_bytes(keys[at : at + 32], "big")] = int.from_bytes(
                        values[at : at + 32], "big")
            return accounts, nonzero(slots)
        finally:
            self.lib.guillotine_free_state_dump(dump)

    def take_logs(self, result):
        """As the base class, keeping the access lists of the result in `accessed`."""
        self.accessed = (), ()
        if result:
            r = result.contents
            count, records = r.accessed_addresses_len, r.accessed_storage_len
            raw = ctypes.string_at(r.accessed_addresses, 20 * count) if count else b""
            pairs = ctypes.string_at(r.accessed_storage, 52 * records) if records else b""
            self.accessed = (
                [raw[at : at + 20] for at in range(0, len(raw), 20)],
                [
                    (pairs[at : at + 20], int.from_bytes(pairs[at + 20 : at + 52], "big"))
                    for at in range(0, len(pairs), 52)
                ],
            )
        return super().take_logs(result)

    def poststate(self, handle, frame):
        """The State of everything listed, dumped or accessed, read back through the getters.

        The dump alone would hide storage left behind on an account that became empty.
        """
        there, written = self.dumped(handle)
        addresses, pairs = self.accessed
        slots = nonzero({at: self.slot(handle, at) for at in {*frame.slots, *written, *pairs}})
        accounts = nonempty({
            a: self.account(handle, a) for a in {*frame.accounts, *there, *addresses, *(a for a, _ in pairs)}
        })
        if any(accounts.get(a) != x for a, x in there.items()) or any(slots.get(k) != v for k, v in written.items()):
            raise RuntimeError("Zig's state dump disagrees with its getters")
        self.known |= set(accounts)
        self.filled |= set(slots)
        return State(slots, accounts)

    def transact(self, frame, to, total, call_type, value, pads):
        if self.fork == engines.OSAKA and total > engines.TX_GAS_CAP:
            raise ValueError(f"transaction gas {total} exceeds the cap")
        self.runs += 1
        if self.runs % self.recycle == 0:
            self.close()
        handle = self.handle(self.fork)
        self.install_world(handle, frame.world)
        self.install_state(handle, ce.before(frame, total * frame.world.gas_price), frame.slots)
        self.install_decoys(handle, pads)
        self.must("guillotine_reset_touched", handle)
        params = engines.CallParams(input=frame.data, input_len=len(frame.data), gas=total, call_type=call_type)
        params.caller[:], params.to[:], params.value[:] = ORIGIN, to, word(value)
        result = self.take_logs(self.lib.guillotine_call(handle, byref(params)))
        return (*result, self.poststate(handle, frame), ())
