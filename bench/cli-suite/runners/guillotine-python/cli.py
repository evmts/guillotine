#!/usr/bin/env python3
import ctypes
import hashlib
import json
import os
import sys
import time


class BlockInfoFFI(ctypes.Structure):
    _fields_ = [
        ("number", ctypes.c_uint64),
        ("timestamp", ctypes.c_uint64),
        ("gas_limit", ctypes.c_uint64),
        ("coinbase", ctypes.c_uint8 * 20),
        ("base_fee", ctypes.c_uint64),
        ("chain_id", ctypes.c_uint64),
        ("difficulty", ctypes.c_uint64),
        ("prev_randao", ctypes.c_uint8 * 32),
    ]


class TxParamsFFI(ctypes.Structure):
    _fields_ = [
        ("tx_type", ctypes.c_uint8),
        ("from_addr", ctypes.c_uint8 * 20),
        ("to", ctypes.c_uint8 * 20),
        ("has_to", ctypes.c_bool),
        ("nonce", ctypes.c_uint64),
        ("has_nonce", ctypes.c_bool),
        ("gas_limit", ctypes.c_uint64),
        ("value", ctypes.c_uint8 * 32),
        ("gas_price", ctypes.c_uint8 * 32),
        ("max_fee_per_gas", ctypes.c_uint8 * 32),
        ("has_max_fee", ctypes.c_bool),
        ("max_priority_fee_per_gas", ctypes.c_uint8 * 32),
        ("input", ctypes.POINTER(ctypes.c_uint8)),
        ("input_len", ctypes.c_size_t),
        ("disable_balance_check", ctypes.c_bool),
    ]


class EvmResult(ctypes.Structure):
    _fields_ = [
        ("success", ctypes.c_bool),
        ("gas_left", ctypes.c_uint64),
        ("output", ctypes.POINTER(ctypes.c_uint8)),
        ("output_len", ctypes.c_size_t),
        ("error_message", ctypes.c_char_p),
        ("logs", ctypes.c_void_p),
        ("logs_len", ctypes.c_size_t),
        ("selfdestructs", ctypes.c_void_p),
        ("selfdestructs_len", ctypes.c_size_t),
        ("accessed_addresses", ctypes.c_void_p),
        ("accessed_addresses_len", ctypes.c_size_t),
        ("accessed_storage", ctypes.c_void_p),
        ("accessed_storage_len", ctypes.c_size_t),
        ("created_address", ctypes.c_uint8 * 20),
        ("has_created_address", ctypes.c_bool),
        ("trace_json", ctypes.c_void_p),
        ("trace_json_len", ctypes.c_size_t),
    ]


def to_fixed(n: int, hex_str: str):
    h = hex_str.strip()
    if h.startswith(("0x", "0X")):
        h = h[2:]
    if len(h) % 2 == 1:
        h = "0" + h
    raw = bytes.fromhex(h) if h else b""
    padded = (b"\x00" * (n - len(raw))) + raw
    return (ctypes.c_uint8 * n)(*padded)


def to_bytes(hex_str: str) -> bytes:
    h = hex_str.strip()
    if h.startswith(("0x", "0X")):
        h = h[2:]
    return bytes.fromhex(h) if h else b""


def main():
    args = sys.argv[1:]
    workload_path = ""
    internal_runs = 1
    measure_startup = False
    i = 0
    while i < len(args):
        if args[i] == "--measure-startup":
            measure_startup = True
            i += 1
        elif args[i] == "--workload":
            workload_path = args[i + 1]
            i += 2
        elif args[i] == "--internal-runs":
            internal_runs = int(args[i + 1])
            i += 2
        else:
            i += 1

    if measure_startup:
        print(json.dumps({"engine": "guillotine-python", "startup_only": True}))
        return

    lib = ctypes.CDLL(os.environ["GUILLOTINE_FFI_LIB"])
    lib.guillotine_init.restype = None
    lib.guillotine_evm_create_with_fork.argtypes = [ctypes.POINTER(BlockInfoFFI), ctypes.c_uint8]
    lib.guillotine_evm_create_with_fork.restype = ctypes.c_void_p
    lib.guillotine_evm_destroy.argtypes = [ctypes.c_void_p]
    lib.guillotine_set_balance.argtypes = [ctypes.c_void_p, ctypes.c_uint8 * 20, ctypes.c_uint8 * 32]
    lib.guillotine_set_balance.restype = ctypes.c_bool
    lib.guillotine_set_nonce.argtypes = [ctypes.c_void_p, ctypes.c_uint8 * 20, ctypes.c_uint64]
    lib.guillotine_set_nonce.restype = ctypes.c_bool
    lib.guillotine_set_code.argtypes = [ctypes.c_void_p, ctypes.c_uint8 * 20, ctypes.POINTER(ctypes.c_uint8), ctypes.c_size_t]
    lib.guillotine_set_code.restype = ctypes.c_bool
    lib.guillotine_set_storage.argtypes = [ctypes.c_void_p, ctypes.c_uint8 * 20, ctypes.c_uint8 * 32, ctypes.c_uint8 * 32]
    lib.guillotine_set_storage.restype = ctypes.c_bool
    lib.guillotine_execute_tx.argtypes = [ctypes.c_void_p, ctypes.POINTER(TxParamsFFI)]
    lib.guillotine_execute_tx.restype = ctypes.POINTER(EvmResult)
    lib.guillotine_free_result.argtypes = [ctypes.POINTER(EvmResult)]
    lib.guillotine_init()

    with open(workload_path) as f:
        w = json.load(f)

    fork_id = 16 if w["hardfork"] == "CANCUN" else 18
    block = BlockInfoFFI(
        number=int(w["block"]["number"], 16),
        timestamp=int(w["block"]["timestamp"], 16),
        gas_limit=int(w["block"]["gas_limit"], 16),
        coinbase=to_fixed(20, w["block"]["coinbase"]),
        base_fee=int(w["block"]["basefee"], 16),
        chain_id=int(w["block"]["chain_id"], 16),
        difficulty=0,
        prev_randao=to_fixed(32, w["block"]["prevrandao"]),
    )

    accs = []
    for a in w["accounts"]:
        code_b = to_bytes(a["code"])
        code_arr = (ctypes.c_uint8 * len(code_b))(*code_b) if code_b else None
        slots = [(to_fixed(32, k), to_fixed(32, v)) for k, v in a["storage"]]
        accs.append((to_fixed(20, a["address"]), to_fixed(32, a["balance"]), int(a["nonce"]), code_arr, len(code_b), slots))

    inp_b = to_bytes(w["tx"]["input"])
    inp_arr = (ctypes.c_uint8 * len(inp_b))(*inp_b) if inp_b else None
    gas_limit = int(w["tx"]["gas_limit"], 16)
    gas_price = to_fixed(32, w["tx"]["gas_price"])
    tx = TxParamsFFI(
        tx_type=0,
        from_addr=to_fixed(20, w["tx"]["caller"]),
        to=to_fixed(20, w["tx"]["to"]),
        has_to=True,
        nonce=int(w["tx"]["nonce"]),
        has_nonce=True,
        gas_limit=gas_limit,
        value=to_fixed(32, w["tx"]["value"]),
        gas_price=gas_price,
        max_fee_per_gas=gas_price,
        has_max_fee=False,
        max_priority_fee_per_gas=(ctypes.c_uint8 * 32)(),
        input=ctypes.cast(inp_arr, ctypes.POINTER(ctypes.c_uint8)) if inp_arr else None,
        input_len=len(inp_b),
        disable_balance_check=False,
    )

    def run_once():
        h = lib.guillotine_evm_create_with_fork(ctypes.byref(block), fork_id)
        if not h:
            raise RuntimeError("create_with_fork failed")
        try:
            for addr, bal, nonce, code_arr, code_len, slots in accs:
                if not lib.guillotine_set_balance(h, addr, bal):
                    raise RuntimeError("set_balance failed")
                if not lib.guillotine_set_nonce(h, addr, nonce):
                    raise RuntimeError("set_nonce failed")
                if code_len > 0 and not lib.guillotine_set_code(h, addr, code_arr, code_len):
                    raise RuntimeError("set_code failed")
                for k, v in slots:
                    if not lib.guillotine_set_storage(h, addr, k, v):
                        raise RuntimeError("set_storage failed")
            t0 = time.perf_counter_ns()
            res_p = lib.guillotine_execute_tx(h, ctypes.byref(tx))
            dt = time.perf_counter_ns() - t0
            if not res_p:
                raise RuntimeError("execute_tx failed")
            try:
                r = res_p.contents
                out_b = bytes(ctypes.string_at(r.output, r.output_len)) if r.output_len > 0 and r.output else b""
                sha = hashlib.sha256(out_b).hexdigest()
                ok = bool(r.success)
                gas_used = gas_limit - int(r.gas_left)
            finally:
                lib.guillotine_free_result(res_p)
        finally:
            lib.guillotine_evm_destroy(h)
        return dt, ok, gas_used, sha

    if internal_runs > 1:
        run_once()

    total_ns = 0
    ref_ok, ref_gas, ref_sha = False, 0, ""
    for idx in range(internal_runs):
        dt, ok, gas_used, sha = run_once()
        total_ns += dt
        if idx == 0:
            ref_ok, ref_gas, ref_sha = ok, gas_used, sha
        elif (ok, gas_used, sha) != (ref_ok, ref_gas, ref_sha):
            raise RuntimeError("inconsistent transaction results across internal runs")

    print(json.dumps({
        "engine": "guillotine-python",
        "workload": w["name"],
        "internal_runs": internal_runs,
        "success": ref_ok,
        "gas_used": ref_gas,
        "output_sha256": ref_sha,
        "exec_total_ns": total_ns,
        "exec_per_run_ns": round(total_ns / internal_runs, 2),
    }))


if __name__ == "__main__":
    main()
