"""ctypes bindings for `blood_evm_exec_tx` and for the same transaction run by Zig.

Both engines take a whole transaction and the state from before it, so nothing has to be
recovered from gas differences as in the frame campaigns. See ../TX.md for the layouts.
"""
import ctypes
from collections import namedtuple
from ctypes import POINTER, byref, c_bool, c_char_p, c_size_t, c_uint8, c_uint64, c_void_p

import call_engines as ke
import ctx_engines as ce
import engines
import storage_engines as se
from call_engines import nonzero, unpack_slots
from ctx_engines import Log, word

GUARD = se.GUARD
META_WORDS = 9
SLOTS_CAP = ACCOUNTS_CAP = 1 << 20
LOGS_CAP = 1 << 22  # LOG data costs 8 gas a byte, and the transaction gas cap is 2^24
INVALID = 11
REFUSALS = (8, 9, INVALID)  # nothing ran: no state, and `meta` is zero
RESULTS = (*range(8), 10)  # the transaction belongs in a block

# `chain_id` is None for a legacy transaction without one. `access_list` holds
# (address, (key, ...)) pairs. For types 0 and 1 `max_fee` is the gas price.
Tx = namedtuple("Tx", "kind create sender to nonce gas_limit chain_id value max_fee max_priority data access_list")
# Everything a transaction depends on. `accounts` and `slots` are from before it.
Sent = namedtuple("Sent", "tx world accounts slots")
# `slots` and `accounts` hold every record Blood reported, zero and empty ones included.
Outcome = namedtuple("Outcome", "status used left refund out logs slots accounts created")
# `error` names the rule that rejected the transaction. Otherwise `slots` holds nonzero
# values only, and `accounts` non-empty accounts only.
Settled = namedtuple("Settled", "error success left out logs created slots accounts")


def refused(status):
    return Outcome(status, 0, 0, 0, b"", (), {}, {}, None)


def rejected(error):
    return Settled(error, False, 0, b"", (), None, {}, {})


# --------------------------------------------------------------------------------- Blood


def pack_block(world, seed):
    out = seed
    for x in (world.number, world.timestamp, world.gas_limit, world.chain_id):
        out += x.to_bytes(8, "big")
    out += world.coinbase + word(world.base_fee) + word(world.prev_randao) + word(world.blob_base_fee)
    return out + len(world.block_hashes).to_bytes(2, "big") + b"".join(world.block_hashes)


def pack_access_list(entries):
    out = len(entries).to_bytes(4, "big")
    for address, keys in entries:
        out += address + len(keys).to_bytes(4, "big") + b"".join(word(k) for k in keys)
    return out


def pack_tx(tx):
    has_chain = tx.chain_id is not None
    out = bytes([tx.kind, int(tx.create) | has_chain << 1]) + tx.sender + (bytes(20) if tx.create else tx.to)
    for x in (tx.nonce, tx.gas_limit, tx.chain_id or 0):
        out += x.to_bytes(8, "big")
    out += word(tx.value) + word(tx.max_fee) + word(tx.max_priority)
    return out + len(tx.data).to_bytes(4, "big") + tx.data + pack_access_list(tx.access_list)


def complete(what, listed, reported, is_empty):
    """The reported records as a dict. Listed ones come first, others once each and not empty."""
    order = [at for at, _ in reported]
    if order[: len(listed)] != list(listed):
        raise RuntimeError(f"Blood did not report the listed {what} first and in order")
    if len(set(order)) != len(order):
        raise RuntimeError(f"Blood reported one of the {what} twice")
    if any(is_empty(x) for _, x in reported[len(listed) :]):
        raise RuntimeError(f"Blood reported unlisted {what} that are empty")
    return dict(reported)


class Blood(engines.Blood):
    def __init__(self, path):
        super().__init__(path)
        self.exec_tx = ctypes.CDLL(str(path)).blood_evm_exec_tx
        self.exec_tx.argtypes = [c_char_p, c_size_t] * 4 + [c_void_p, c_size_t] * 6
        self.exec_tx.restype = c_uint8
        self.buffers = [
            (ctypes.create_string_buffer(cap + len(GUARD)), cap)
            for cap in (SLOTS_CAP, ACCOUNTS_CAP, LOGS_CAP, engines.OUT_CAP, 20)
        ]
        self.words = (c_uint64 * META_WORDS)()

    def execute(self, sent, seed):
        """Run one transaction. Raises on a result no transaction can have."""
        inputs = []
        for raw in (
            pack_block(sent.world, seed), pack_tx(sent.tx), ce.pack_accounts(sent.accounts), ke.pack_slots(sent.slots)
        ):
            inputs += [raw, len(raw)]
        # Marks before and after each buffer's end show writes that should not happen.
        for buffer, cap in self.buffers:
            ctypes.memmove(ctypes.addressof(buffer), GUARD, min(len(GUARD), cap))
            ctypes.memmove(ctypes.addressof(buffer) + cap, GUARD, len(GUARD))
        for i in range(META_WORDS):
            self.words[i] = engines.UNWRITTEN
        outputs = [x for pair in self.buffers for x in pair]
        status = self.exec_tx(*inputs, *outputs, self.words, META_WORDS)
        self.check_trap("blood_evm_exec_tx")
        return self.decode(sent, status, tuple(self.words))

    def decode(self, sent, status, meta):
        size, used, left, refund, log_bytes, log_count, account_bytes, slot_bytes, created = meta
        bad = lambda why: RuntimeError(f"Blood returned status {status} with meta {meta}: {why}")
        if any(ctypes.string_at(ctypes.addressof(b) + cap, len(GUARD)) != GUARD for b, cap in self.buffers):
            raise bad("it wrote past the end of a buffer")
        written = (slot_bytes, account_bytes, log_bytes, size, 20 * created)
        if any(n > cap for n, (_, cap) in zip(written, self.buffers)):
            raise bad("a count exceeds its buffer")
        for name, n, (buffer, cap) in zip(("slots", "accounts", "logs", "out", "created"), written, self.buffers):
            if n == 0 and ctypes.string_at(buffer, min(cap, len(GUARD))) != GUARD[:cap]:
                raise bad(f"it wrote {name} but counts nothing")
        if status in REFUSALS:
            if any(meta):
                raise bad("a refusal must leave zeros")
            return refused(status)
        if used + left != sent.tx.gas_limit:
            raise bad(f"the gas limit is {sent.tx.gas_limit}")
        slots_raw, accounts_raw, logs_raw, out, made = (
            ctypes.string_at(buffer, n) for n, (buffer, _) in zip(written, self.buffers))
        slots = complete("slots", sent.slots, unpack_slots(slots_raw), lambda value: value == 0)
        accounts = complete(
            "accounts", sent.accounts, ke.unpack_accounts(accounts_raw), lambda account: account == (0, 0, b""))
        logs = ce.unpack_logs(logs_raw, log_count)
        return Outcome(status, used, left, refund, out, logs, slots, accounts, made if created else None)


# ----------------------------------------------------------------------------------- Zig


class TxParams(ctypes.Structure):
    _fields_ = [
        ("tx_type", c_uint8),
        ("sender", c_uint8 * 20),
        ("to", c_uint8 * 20),
        ("has_to", c_bool),
        ("nonce", c_uint64),
        ("has_nonce", c_bool),
        ("gas_limit", c_uint64),
        ("value", c_uint8 * 32),
        ("gas_price", c_uint8 * 32),
        ("max_fee_per_gas", c_uint8 * 32),
        ("has_max_fee", c_bool),
        ("max_priority_fee_per_gas", c_uint8 * 32),
        ("input", c_char_p),
        ("input_len", c_size_t),
        ("disable_balance_check", c_bool),
    ]


# `TxError` names in src/tx_runner.zig that are a verdict on a type 0, 1 or 2 transaction.
# Any other error is a fault of the engine or of this harness.
VERDICTS = frozenset((
    "GasLimitExceedsCap", "GasLimitExceedsBlock", "GasBelowIntrinsic", "MaxFeeBelowBaseFee",
    "PriorityFeeExceedsMaxFee", "InsufficientBalance", "NonceMismatch", "NonceOverflow", "SenderHasCode",
    "InitcodeTooLarge",
))
FAILED = "Transaction failed: "


def tx_params(tx):
    if tx.kind > 2:
        raise ValueError(f"type {tx.kind} is not compared with Zig")
    params = TxParams(
        tx_type=tx.kind, has_to=not tx.create, nonce=tx.nonce, has_nonce=True, gas_limit=tx.gas_limit,
        has_max_fee=tx.kind == 2, input=tx.data, input_len=len(tx.data),
    )
    params.sender[:], params.value[:] = tx.sender, word(tx.value)
    if not tx.create:
        params.to[:] = tx.to
    if tx.kind == 2:
        params.max_fee_per_gas[:], params.max_priority_fee_per_gas[:] = word(tx.max_fee), word(tx.max_priority)
    else:
        params.gas_price[:] = word(tx.max_fee)
    return params


class Zig(ke.Zig):
    """Runs transactions with `guillotine_execute_tx` on Osaka, each from exactly its prestate."""

    def __init__(self, path):
        super().__init__(path)
        self.lib.guillotine_execute_tx.argtypes = [c_void_p, POINTER(TxParams)]
        self.lib.guillotine_execute_tx.restype = POINTER(engines.EvmResult)

    def install_access_list(self, handle, access_list):
        entries, keep = (se.AccessListEntry * len(access_list))(), []
        for entry, (address, keys) in zip(entries, access_list):
            raw = ctypes.create_string_buffer(b"".join(word(k) for k in keys), 32 * len(keys) or 1)
            keep.append(raw)  # until the library has copied it
            entry.address[:] = address
            entry.storage_keys = ctypes.addressof(raw) if keys else None
            entry.storage_keys_len = len(keys)
        self.must("guillotine_set_access_list", handle, entries if access_list else None, len(access_list))

    def verdict(self):
        """The error that made `guillotine_execute_tx` return NULL, if it judges the transaction."""
        message = self.lib.guillotine_get_last_error().decode()
        name = message[len(FAILED) :] if message.startswith(FAILED) else ""
        if name not in VERDICTS:
            raise self.error("guillotine_execute_tx")
        return name

    def receipt(self, result):
        """Copy the receipt, accessed or created addresses and accessed slots before freeing the result."""
        try:
            r, logs, pairs = result.contents, (), b""
            addresses = set()
            if r.accessed_addresses_len:
                raw = ctypes.string_at(r.accessed_addresses, 20 * r.accessed_addresses_len)
                addresses.update(raw[at : at + 20] for at in range(0, len(raw), 20))
            if r.accessed_storage_len:
                pairs = ctypes.string_at(r.accessed_storage, 52 * r.accessed_storage_len)
            records = [pairs[at : at + 52] for at in range(0, len(pairs), 52)]
            accessed = {(x[:20], int.from_bytes(x[20:], "big")) for x in records}
            if r.logs_len:
                logs = tuple(
                    Log(
                        bytes(e.address),
                        tuple(ctypes.string_at(e.topics + 32 * i, 32) for i in range(e.topics_len)),
                        ctypes.string_at(e.data, e.data_len),
                    )
                    for e in ctypes.cast(r.logs, POINTER(ce.LogEntry))[: r.logs_len]
                )
            created = bytes(r.created_address) if r.has_created_address else None
            if created is not None:
                addresses.add(created)
            ended = (r.success, r.gas_left, ctypes.string_at(r.output, r.output_len), logs, created)
            return ended, addresses, accessed
        finally:
            self.lib.guillotine_free_result(result)

    def after(self, handle, sent, reported, observed, accessed):
        """(nonzero slots, non-empty accounts) among what was listed, touched, or reported by Blood.

        `observed` includes nested creations even when the dump and Blood both omit the account.
        `accessed` finds storage left on an account that became empty, which the dump omits.
        """
        touched, written = self.dumped(handle)
        keys = {*sent.slots, *written, *reported.slots, *accessed}
        addresses = {*sent.accounts, *touched, *reported.accounts, *observed, *(address for address, _ in keys)}
        self.known |= addresses
        self.filled |= keys
        slots, value = {}, ctypes.create_string_buffer(32)
        for address, key in keys:
            self.must("guillotine_get_storage", handle, address, word(key), value)
            slots[address, key] = int.from_bytes(value.raw, "big")
        return nonzero(slots), ke.nonempty({a: self.account(handle, a) for a in addresses})

    def execute(self, sent, reported):
        """Run `sent`. `reported` is Blood's Outcome: Zig is asked about all state it names."""
        if sent.world.base_fee >> 64:
            raise ValueError("the Zig C ABI takes a 64-bit base fee")
        if sent.tx.kind == 0 and sent.tx.access_list:
            raise ValueError("Zig ignores the access list of a type 0 transaction")
        self.runs += 1
        if self.runs % self.recycle == 0:
            self.close()
        handle = self.handle(engines.OSAKA)
        self.install_world(handle, sent.world)
        self.install_state(handle, sent.accounts, sent.slots)
        self.install_access_list(handle, sent.tx.access_list)
        self.must("guillotine_reset_touched", handle)
        result = self.lib.guillotine_execute_tx(handle, byref(tx_params(sent.tx)))
        if not result:
            return rejected(self.verdict())
        ended, observed, accessed = self.receipt(result)
        return Settled(None, *ended, *self.after(handle, sent, reported, observed, accessed))
