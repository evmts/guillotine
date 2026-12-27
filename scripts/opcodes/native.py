"""Focused calls to the C SDK. The CLI exercises execute_tx independently."""

import ctypes as c
import importlib.util
import os
from contextlib import contextmanager
from functools import lru_cache

from transactions import RUNNER

spec = importlib.util.spec_from_file_location("guillotine_cli", RUNNER)
cli = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cli)

Address = c.c_uint8 * 20
Word = c.c_uint8 * 32
Buffer = c.POINTER(c.c_uint8)
CALLER = Address(1)
TARGET = Address(2)
GAS = 10_000_000


class Call(c.Structure):
    _fields_ = [
        ("caller", Address), ("to", Address), ("value", Word),
        ("input", Buffer), ("input_len", c.c_size_t), ("gas", c.c_uint64),
        ("call_type", c.c_uint8), ("salt", Word),
    ]


@lru_cache(maxsize=1)
def library():
    lib = c.CDLL(os.environ["GUILLOTINE_FFI_LIB"])
    handle = c.c_void_p
    result = c.POINTER(cli.EvmResult)
    for name, returns, args in [
        ("init", None, []),
        ("evm_create_with_fork", handle, [c.POINTER(cli.BlockInfoFFI), c.c_uint8]),
        ("evm_create_tracing", handle, [c.POINTER(cli.BlockInfoFFI)]),
        ("execute_tx", result, [handle, c.POINTER(cli.TxParamsFFI)]),
        ("evm_destroy", None, [handle]),
        ("set_code", c.c_bool, [handle, Address, Buffer, c.c_size_t]),
        ("get_code", c.c_bool, [handle, Address, c.POINTER(Buffer), c.POINTER(c.c_size_t)]),
        ("free_code", None, [Buffer, c.c_size_t]),
        ("get_balance", c.c_bool, [handle, Address, Word]),
        ("set_balance", c.c_bool, [handle, Address, Word]),
        ("get_nonce", c.c_bool, [handle, Address, c.POINTER(c.c_uint64)]),
        ("set_nonce", c.c_bool, [handle, Address, c.c_uint64]),
        ("get_storage", c.c_bool, [handle, Address, Word, Word]),
        ("set_storage", c.c_bool, [handle, Address, Word, Word]),
        ("call", result, [handle, c.POINTER(Call)]),
        ("simulate", result, [handle, c.POINTER(Call)]),
        ("free_result", None, [result]),
        ("get_last_error", c.c_char_p, []),
    ]:
        fn = getattr(lib, "guillotine_" + name)
        fn.restype = returns
        fn.argtypes = args
    lib.guillotine_init()
    return lib


def buffer(data):
    return (c.c_uint8 * len(data)).from_buffer_copy(data)


@contextmanager
def machine(code, fork=16, block=None, *, tracing=False):
    lib = library()
    if block is None:
        block = cli.BlockInfoFFI(number=1, timestamp=1, chain_id=1, gas_limit=GAS)
    if tracing:
        handle = lib.guillotine_evm_create_tracing(c.byref(block))
    else:
        handle = lib.guillotine_evm_create_with_fork(c.byref(block), fork)
    if not handle:
        raise RuntimeError(lib.guillotine_get_last_error())
    try:
        if not lib.guillotine_set_code(handle, TARGET, buffer(code), len(code)):
            raise RuntimeError(lib.guillotine_get_last_error())
        yield handle
    finally:
        lib.guillotine_evm_destroy(handle)


def call(handle, data=b"", gas=GAS, simulate=False, value=0, target=TARGET):
    lib = library()
    params = Call(caller=CALLER, to=target, gas=gas, input=buffer(data), input_len=len(data),
                  value=buffer(value.to_bytes(32, "big")))
    invoke = lib.guillotine_simulate if simulate else lib.guillotine_call
    result = invoke(handle, c.byref(params))
    if not result:
        raise RuntimeError(lib.guillotine_get_last_error())
    try:
        row = result.contents
        if row.output_len and not row.output:
            raise ValueError("null output")
        return row.success, gas - row.gas_left, bytes(row.output[:row.output_len])
    finally:
        lib.guillotine_free_result(result)


def execute(code, *args, fork=16, **kwargs):
    with machine(code, fork) as handle:
        return call(handle, *args, **kwargs)
