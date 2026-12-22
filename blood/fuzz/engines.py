"""ctypes bindings for the two engines under comparison.

Blood: `blood_u256_op` and `blood_evm_exec_raw`, slices passed as (pointer, size_t).
Zig:   the C ABI in `src/evm_c_api.zig`; its comptime pins fix the struct layouts below.
"""
import ctypes
import hashlib
from ctypes import POINTER, byref, c_bool, c_char_p, c_int32, c_size_t, c_uint8, c_uint32, c_uint64, c_void_p

from cases import comparable

CALLER, TARGET = b"\x11" * 20, b"\x22" * 20
CANCUN, OSAKA = 16, 18
TX_BASE_GAS = 21_000
TX_GAS_CAP = 1 << 24  # EIP-7825, active in Osaka
OUT_CAP = 1 << 24
UNWRITTEN = (1 << 64) - 1


class BlockInfo(ctypes.Structure):
    _fields_ = [
        ("number", c_uint64),
        ("timestamp", c_uint64),
        ("gas_limit", c_uint64),
        ("coinbase", c_uint8 * 20),
        ("base_fee", c_uint64),
        ("chain_id", c_uint64),
        ("difficulty", c_uint64),
        ("prev_randao", c_uint8 * 32),
    ]


class CallParams(ctypes.Structure):
    _fields_ = [
        ("caller", c_uint8 * 20),
        ("to", c_uint8 * 20),
        ("value", c_uint8 * 32),
        ("input", c_char_p),
        ("input_len", c_size_t),
        ("gas", c_uint64),
        ("call_type", c_uint8),
        ("salt", c_uint8 * 32),
    ]


class EvmResult(ctypes.Structure):
    _fields_ = [
        ("success", c_bool),
        ("gas_left", c_uint64),
        ("output", c_void_p),
        ("output_len", c_size_t),
        ("error_message", c_char_p),
        ("logs", c_void_p),
        ("logs_len", c_size_t),
        ("selfdestructs", c_void_p),
        ("selfdestructs_len", c_size_t),
        ("accessed_addresses", c_void_p),
        ("accessed_addresses_len", c_size_t),
        ("accessed_storage", c_void_p),
        ("accessed_storage_len", c_size_t),
        ("created_address", c_uint8 * 20),
        ("has_created_address", c_bool),
        ("trace_json", c_void_p),
        ("trace_json_len", c_size_t),
    ]


class ExecutionOptions(ctypes.Structure):
    _fields_ = [
        ("struct_size", c_uint32),
        ("enable_cold_tier0", c_bool),
        ("enable_jit", c_bool),
        ("enable_fusion", c_bool),
        ("jit_hot_threshold", c_uint32),
        ("cold_tier0_osr_gas", c_uint64),
    ]


def floor_extra(data):
    """Frame gas that Osaka's calldata floor (EIP-7623) can hide: 40 - 16 or 10 - 4 a byte."""
    return sum(24 if b else 6 for b in data)


def artifact(path):
    with open(path, "rb") as f:
        data = f.read()
    return {"path": str(path), "bytes": len(data), "sha256": hashlib.sha256(data).hexdigest()}


class Blood:
    def __init__(self, path):
        lib = ctypes.CDLL(str(path))
        self.u256_op, self.exec_raw = lib.blood_u256_op, lib.blood_evm_exec_raw
        self.u256_op.argtypes = [c_uint8] + [c_char_p, c_size_t] * 3 + [c_void_p, c_size_t]
        self.u256_op.restype = c_uint8
        self.exec_raw.argtypes = [
            c_char_p, c_size_t, c_char_p, c_size_t, c_uint64, c_void_p, c_size_t, c_void_p, c_size_t,
        ]
        self.exec_raw.restype = c_uint8
        self.last_trap = lib.blood_cdylib_last_trap
        self.last_trap.argtypes, self.last_trap.restype = [], c_int32
        self.out = ctypes.create_string_buffer(OUT_CAP)
        self.word = ctypes.create_string_buffer(32)
        self.meta = (c_uint64 * 2)()

    def check_trap(self, what):
        """Raise if the last call trapped. A trapped export returns 0, which also means success."""
        trap = self.last_trap()
        if trap:
            raise RuntimeError(f"{what}: Blood trapped, blood_cdylib_last_trap() = {trap}")

    def op(self, op, a, b, c):
        self.word.raw = b"\xa5" * 32
        args = []
        for x in (a, b, c):
            args += [x.to_bytes(32, "big"), 32]
        status = self.u256_op(op, *args, self.word, 32)
        self.check_trap(f"blood_u256_op {op:#04x}")
        return status, self.word.raw

    def run(self, code, data, gas):
        # Sentinels: a call that returns without writing `meta` cannot look like a result.
        self.meta[0] = self.meta[1] = UNWRITTEN
        status = self.exec_raw(code, len(code), data, len(data), gas, self.out, OUT_CAP, self.meta, 2)
        self.check_trap("blood_evm_exec_raw")
        size, left = self.meta
        # Statuses above 7 are refusals, which must zero both words.
        if size > OUT_CAP or left > gas or (status > 7 and (size or left)):
            raise RuntimeError(f"Blood returned status {status} with out_len={size} gas_left={left} of {gas}")
        return status, left, ctypes.string_at(self.out, size)


class Zig:
    """Runs a program as a transaction and hides the transaction cost from the caller.

    `warm` turns Tier 0 off, so every frame runs its whole Tier 1 schedule. Osaka only.
    """

    recycle = 4096  # a handle keeps every code it was given; bound that growth

    def __init__(self, path, warm=False):
        self.warm = warm
        lib = self.lib = ctypes.CDLL(str(path))
        lib.guillotine_execution_options_default.argtypes = [POINTER(ExecutionOptions)]
        lib.guillotine_execution_options_default.restype = None
        lib.guillotine_evm_create_with_options.argtypes = [POINTER(BlockInfo), POINTER(ExecutionOptions)]
        lib.guillotine_evm_create_with_options.restype = c_void_p
        lib.guillotine_init.argtypes, lib.guillotine_init.restype = [], None
        lib.guillotine_evm_create_with_fork.argtypes = [POINTER(BlockInfo), c_uint8]
        lib.guillotine_evm_create_with_fork.restype = c_void_p
        lib.guillotine_evm_destroy.argtypes, lib.guillotine_evm_destroy.restype = [c_void_p], None
        lib.guillotine_set_code.argtypes = [c_void_p, c_char_p, c_char_p, c_size_t]
        lib.guillotine_set_code.restype = c_bool
        lib.guillotine_call.argtypes = [c_void_p, POINTER(CallParams)]
        lib.guillotine_call.restype = POINTER(EvmResult)
        lib.guillotine_free_result.argtypes = [POINTER(EvmResult)]
        lib.guillotine_free_result.restype = None
        lib.guillotine_get_execution_options.argtypes = [c_void_p, POINTER(ExecutionOptions)]
        lib.guillotine_get_execution_options.restype = c_bool
        lib.guillotine_get_last_error.argtypes, lib.guillotine_get_last_error.restype = [], c_char_p
        lib.guillotine_init()
        self.handles, self.runs = {}, 0

    def error(self, what):
        return RuntimeError(f"{what}: {self.lib.guillotine_get_last_error()!r}")

    def create(self, fork):
        block = BlockInfo(number=1, timestamp=1, gas_limit=30_000_000, chain_id=1)
        if not self.warm:
            return self.lib.guillotine_evm_create_with_fork(byref(block), fork)
        if fork != OSAKA:
            raise ValueError("the C ABI selects tiers only for Osaka")
        options = ExecutionOptions()
        self.lib.guillotine_execution_options_default(byref(options))
        options.enable_cold_tier0 = False
        return self.lib.guillotine_evm_create_with_options(byref(block), byref(options))

    def handle(self, fork):
        if fork not in self.handles:
            handle = self.create(fork)
            if not handle:
                raise self.error("creating the EVM")
            self.handles[fork] = handle
            if self.warm and self.options(fork)["enable_cold_tier0"]:
                raise RuntimeError("Zig kept Tier 0 on after it was turned off")
        return self.handles[fork]

    def close(self):
        for handle in self.handles.values():
            self.lib.guillotine_evm_destroy(handle)
        self.handles = {}

    def options(self, fork=OSAKA):
        options = ExecutionOptions(struct_size=ctypes.sizeof(ExecutionOptions))
        if not self.lib.guillotine_get_execution_options(self.handle(fork), byref(options)):
            raise self.error("guillotine_get_execution_options")
        return {name: getattr(options, name) for name, _ in ExecutionOptions._fields_}

    def prepare(self, code, data, gas, osaka=False):
        """Install `code`; return (handle, params) giving the frame exactly `gas`.

        Osaka reports at most gas_limit - calldata floor (EIP-7623), which would hide the
        frame's own gas_left. Cancun has no floor and prices every opcode in scope the same
        except CLZ, which it lacks. So calldata runs on Cancun, everything else on Osaka.
        `osaka` forces Osaka, for programs known to use more gas than the floor adds.
        """
        if not osaka and not comparable(code, data):
            raise ValueError("calldata together with CLZ has no exact-gas fork")
        fork = CANCUN if data and not osaka else OSAKA
        total = gas + TX_BASE_GAS + sum(16 if b else 4 for b in data)
        if total > TX_GAS_CAP:
            raise ValueError(f"frame gas {gas} exceeds the transaction gas cap")
        handle = self.handle(fork)
        if not self.lib.guillotine_set_code(handle, TARGET, code, len(code)):
            raise self.error("guillotine_set_code")
        params = CallParams(input=data, input_len=len(data), gas=total)
        params.caller[:], params.to[:] = CALLER, TARGET
        return handle, params

    def take(self, result):
        """Read and free one result: (success, gas_left, output)."""
        if not result:
            raise self.error("guillotine_call")
        try:
            r = result.contents
            if r.error_message:
                raise RuntimeError(f"Zig rejected the transaction: {r.error_message!r}")
            return r.success, r.gas_left, ctypes.string_at(r.output, r.output_len)
        finally:
            self.lib.guillotine_free_result(result)

    def run(self, code, data, gas, osaka=False):
        self.runs += 1
        if self.runs % self.recycle == 0:
            self.close()
        handle, params = self.prepare(code, data, gas, osaka)
        success, left, out = self.take(self.lib.guillotine_call(handle, byref(params)))
        if osaka and data and left >= gas - floor_extra(data):
            raise RuntimeError(f"Osaka's calldata floor may hide the frame's gas: gas_left={left} of {gas}")
        return success, left, out
