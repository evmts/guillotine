"""Write SYNTHETIC single-block replay bundles for `guillotine-bench-blocks`.

The blocks are generated from a fixed seed. They are not mainnet blocks and are not a
stand-in for the pinned 100-block mainnet bundle, which needs an archive RPC.
Expected gas starts as a placeholder; `calibrate` fills it from a reference binary.
"""
import json
import random
import re
import subprocess
import sys
from pathlib import Path

GAS = 16_777_216
ADD, MUL, SUB, DIV, MOD, ADDMOD, MULMOD, EXP = 1, 2, 3, 4, 6, 8, 9, 0x0A
AND, OR, XOR, SHL, SHR, CLZ, SHA3 = 0x16, 0x17, 0x18, 0x1B, 0x1C, 0x1E, 0x20
CDLOAD, GASOP, POP, MLOAD, MSTORE, SLOAD, SSTORE = 0x35, 0x5A, 0x50, 0x51, 0x52, 0x54, 0x55
JUMPI, JUMPDEST, TLOAD, TSTORE, MCOPY, PUSH0 = 0x57, 0x5B, 0x5C, 0x5D, 0x5E, 0x5F
DUP1, DUP2, SWAP1, LOG2, RETURN, STATICCALL = 0x80, 0x81, 0x90, 0xA2, 0xF3, 0xFA


def push(value):
    if value == 0:
        return bytes([PUSH0])
    raw = value.to_bytes((value.bit_length() + 7) // 8, "big")
    return bytes([0x5F + len(raw)]) + raw


def code(*parts):
    return b"".join(bytes([part]) if isinstance(part, int) else part for part in parts)


def loop(count, seed, *body):
    """Run `body` (one word in, one word out) `count` times and return the word."""
    head = code(push(count), push(seed))
    text = code(*body)
    top = len(head)
    # [n, word] -> [n-1, word], then jump back while n-1 != 0.
    tail = code(SWAP1, push(1), SWAP1, SUB, SWAP1, DUP2, b"\x61" + top.to_bytes(2, "big"), JUMPI)
    return code(head, JUMPDEST, text, tail, PUSH0, MSTORE, push(32), PUSH0, RETURN)


def word(rng):
    return rng.getrandbits(256) | 1 << 255


def contracts(kind, rng, child):
    """Return the contract bodies of one archetype. `child` is a helper address."""
    k, wide, modulus = rng.randrange(3, 65535), word(rng), word(rng)
    call = lambda to, size, out: code(push(out), push(256), push(size), PUSH0, push(to), GASOP, STATICCALL, POP)
    if kind == "small_math":
        return loop(3000, k, push(k), MUL, push(k | 1), ADD, push(7), SWAP1, DIV, push(k), XOR, push(3), SHL, push(1), OR)
    if kind == "wide_math":
        return loop(1500, wide, push(modulus), SWAP1, DUP1, MULMOD, push(wide), ADD, push(modulus), SWAP1, MOD,
                    push(modulus), SWAP1, push(wide), ADDMOD, push(k << 90 | 1), SWAP1, DIV, push(wide), XOR)
    if kind == "exp_clz":
        return loop(400, wide, push(0xFFFF), SWAP1, EXP, DUP1, CLZ, ADD, push(9), SHR, push(k), OR)
    if kind == "warm_storage":
        return loop(1200, k, DUP1, push(7), AND, SLOAD, ADD, DUP1, DUP1, push(7), AND, SSTORE)
    if kind == "cold_storage":
        return loop(500, k << 20, DUP1, SLOAD, POP, push(1), ADD)
    if kind == "transient":
        return loop(1500, k, DUP1, DUP2, push(7), AND, TSTORE, DUP1, push(7), AND, TLOAD, ADD)
    if kind == "keccak_memory":
        return loop(1200, wide, DUP1, PUSH0, MSTORE, push(96), PUSH0, push(96), MCOPY, push(96), push(64), SHA3, XOR)
    if kind == "logs":
        return loop(600, k, DUP1, PUSH0, MSTORE, DUP1, push(k), push(32), PUSH0, LOG2, push(k), ADD)
    if kind == "calls":
        return loop(600, k, DUP1, PUSH0, MSTORE, call(child, 32, 32), push(256), MLOAD, XOR)
    if kind == "ecrecover":
        # Calldata carries a valid (hash, v, r, s).
        return loop(24, 1, *[code(push(32 * i), CDLOAD, push(32 * i), MSTORE) for i in range(4)],
                    call(1, 128, 32), push(256), MLOAD, ADD)
    if kind == "hash_modexp":
        header = code(*[code(push(v), push(32 * i), MSTORE) for i, v in enumerate((32, 32, 32, wide, 65537, modulus))])
        return loop(100, k, header, DUP1, push(96), MSTORE, call(5, 192, 32), push(256), MLOAD, PUSH0, MSTORE,
                    call(2, 192, 32), push(256), MLOAD, ADD)
    if kind == "bn254":
        # G1 generator (1, 2): one MUL and one ADD per turn.
        return loop(16, k, push(1), PUSH0, MSTORE, push(2), push(32), MSTORE, DUP1, push(64), MSTORE, call(7, 96, 64),
                    push(64), push(256), PUSH0, MCOPY, push(1), push(64), MSTORE, push(2), push(96), MSTORE,
                    call(6, 128, 64), push(256), MLOAD, XOR)
    raise ValueError(kind)


def recover_input():
    """A valid secp256k1 signature over a fixed hash (private key 1, nonce 2)."""
    p = 2**256 - 2**32 - 977
    n = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
    x = 0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798
    y = 0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8
    slope = 3 * x * x * pow(2 * y, -1, p) % p
    rx = (slope * slope - 2 * x) % p
    ry = (slope * (x - rx) - y) % p
    digest = int.from_bytes(bytes(range(1, 33)), "big")
    s = pow(2, -1, n) * (digest + rx) % n
    return b"".join(v.to_bytes(32, "big") for v in (digest, 27 + (ry & 1), rx, s))


# Transaction counts put one warm replay of each block at roughly 3 to 6 ms, because the
# runner prints times with a 0.01 ms step.
BLOCKS = {
    "transfers": ["transfer"] * 9000,
    "small_math": ["small_math"] * 55,
    "wide_math": ["wide_math"] * 24,
    "exp_clz": ["exp_clz"] * 300,
    "warm_storage": ["warm_storage"] * 180,
    "cold_storage": ["cold_storage"] * 120,
    "transient": ["transient"] * 180,
    "keccak_memory": ["keccak_memory"] * 12,
    "logs": ["logs"] * 300,
    "calls": ["calls"] * 110,
    "ecrecover": ["ecrecover"] * 8,
    "hash_modexp": ["hash_modexp"] * 30,
    "bn254": ["bn254"] * 8,
    "mixed": ["small_math", "wide_math", "warm_storage", "cold_storage", "transient", "keccak_memory", "logs", "calls",
              "exp_clz"] * 6 + ["transfer"] * 600,
}


def build(name, seed=51):
    rng = random.Random(f"{seed}:{name}")
    codes, accounts, txs = ["0x"], [], []
    child_code = code(PUSH0, CDLOAD, push(rng.randrange(3, 65535)), ADD, PUSH0, MSTORE, push(32), PUSH0, RETURN)
    child = 0x2222 << 144 | 7
    addr = lambda n: "0x" + n.to_bytes(20, "big").hex()

    def account(address, body=None, storage=()):
        if body is not None:
            codes.append("0x" + body.hex())
        accounts.append({"address": addr(address), "balance": hex(10**24), "nonce": 0 if body is None else 1,
                         "code_id": 0 if body is None else len(codes) - 1, "first_block": 0, "first_tx": 0,
                         "exact_pre_start": True, "storage": list(storage)})

    account(child, child_code)
    for index, kind in enumerate(BLOCKS[name]):
        sender, target = (0x1111 << 144) + index, (0xCCCC << 144) + index
        account(sender)
        if kind == "transfer":
            account(target)
        else:
            slots = [[hex(s), hex(rng.randrange(1, 10**6))] for s in range(8)]
            account(target, contracts(kind, rng, child), slots)
        txs.append({"type": 0, "from": addr(sender), "to": addr(target), "nonce": 0, "gas": GAS, "gas_price": "0x2",
                    "value": "0x1" if kind == "transfer" else "0x0",
                    "input": "0x" + (recover_input().hex() if kind == "ecrecover" else ""),
                    "expected_gas_used": 0, "expected_status": True})
    zero = "0x" + "00" * 32
    return {"chain_id": 1, "start_block": 26498000, "end_block": 26498000, "total_transactions": len(txs),
            "total_gas_used": 0, "ancestor_hashes": {str(26497999 - i): zero for i in range(256)}, "codes": codes, "accounts": accounts,
            "blocks": [{"number": 26498000, "hash": zero, "parent_hash": zero, "timestamp": 1795679591,
                        "coinbase": addr(0xBEEF << 144), "gas_limit": 2**40, "gas_used": 0, "base_fee": "0x1",
                        "prev_randao": "0x" + "42" * 32, "transactions": txs}]}


MISMATCH = re.compile(r"mismatch block=\d+ tx=(\d+) type=\d+ status=(\w+)/\w+ gas=(\d+)/")


def calibrate(bundle, runner, path):
    """Fill expected gas from `runner`. Every transaction must succeed."""
    path.write_text(json.dumps(bundle))
    txs = bundle["blocks"][0]["transactions"]
    run = subprocess.run([runner, "--bundle", path, "--iterations", "1", "--warmup", "1", "--verbose-mismatches",
                          str(len(txs))], capture_output=True, text=True)
    rows = MISMATCH.findall(run.stderr)
    if len(rows) != len(txs) or any(status != "true" for _, status, _ in rows):
        raise SystemExit(f"{path.name}: calibration saw {len(rows)}/{len(txs)} successful rows\n{run.stderr[-800:]}")
    for index, _, gas in rows:
        txs[int(index)]["expected_gas_used"] = int(gas)
    total = sum(tx["expected_gas_used"] for tx in txs)
    bundle["total_gas_used"] = bundle["blocks"][0]["gas_used"] = total
    path.write_text(json.dumps(bundle))
    return total


if __name__ == "__main__":
    runner, out = sys.argv[1], Path(sys.argv[2])
    out.mkdir(parents=True, exist_ok=True)
    for block in BLOCKS:
        print(block, calibrate(build(block), runner, out / f"{block}.json"))
