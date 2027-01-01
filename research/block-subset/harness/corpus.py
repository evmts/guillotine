#!/usr/bin/env python3
"""Turn public mainnet block snapshots into one replay bundle per hardfork.

Sources (see design.json): the 84 non-empty blocks of risechain/pevm `data/ethereum`, two older
blocks from that repository's history, and 14 generated blocks that loop over the contracts written by Guillotine's own `scripts/bench-gen.py`.
"""
import argparse, gzip, json, pathlib, struct

FORKS = [(0, "FRONTIER"), (1150000, "HOMESTEAD"), (2463000, "TANGERINE_WHISTLE"), (2675000, "SPURIOUS_DRAGON"),
         (4370000, "BYZANTIUM"), (7280000, "PETERSBURG"), (9069000, "ISTANBUL"), (12244000, "BERLIN"),
         (12965000, "LONDON"), (15537394, "MERGE"), (17034870, "SHANGHAI"), (19426587, "CANCUN")]
GENERATED_BASE = 900000000
EMPTY = bytes(32)
EMPTY_HASH = bytes.fromhex("c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470")


def fork_of(number):
    return [name for start, name in FORKS if number >= start][-1]


def varint(data, at):
    first = data[at]
    if first < 251:
        return first, at + 1
    size = {251: 2, 252: 4, 253: 8}[first]
    return int.from_bytes(data[at + 1:at + 1 + size], "little"), at + 1 + size


def read_codes(data):
    """bincode (standard config) BTreeMap<B256, EvmCode>; the jump table is skipped."""
    count, at = varint(data, 0)
    codes = {}
    for _ in range(count):
        size, at = varint(data, at)
        key, at = data[at:at + size], at + size
        tag, at = varint(data, at)
        if tag != 0:
            raise ValueError(f"unsupported code variant {tag}")
        size, at = varint(data, at)
        padded, at = data[at:at + size], at + size
        length, at = varint(data, at)
        codes[key] = padded[:length]
        size, at = varint(data, at)
        if data[at:at + size] != b"bitvec::order::Lsb0":
            raise ValueError("unexpected jump table encoding")
        at += size + 2
        _, at = varint(data, at)
        size, at = varint(data, at)
        at += size
    if at != len(data):
        raise ValueError("trailing bytes after the code map")
    return codes


def read_hashes(data):
    count, at = varint(data, 0)
    hashes = {}
    for _ in range(count):
        number, at = varint(data, at)
        size, at = varint(data, at)
        hashes[number], at = data[at:at + size], at + size
    return hashes


def num(value):
    return int(value, 16) if isinstance(value, str) else int(value or 0)


def raw(value):
    return bytes.fromhex(value[2:]) if value else b""


def u256(value):
    return num(value).to_bytes(32, "little")


def blob(value):
    return struct.pack("<I", len(value)) + value


def fake_exponential(numerator, denominator):
    total, term, i = 0, denominator, 1
    while term > 0:
        total += term
        term = term * numerator // (denominator * i)
        i += 1
    return total // denominator


def encode_tx(tx):
    to = raw(tx.get("to"))
    out = struct.pack("<B", num(tx.get("type"))) + raw(tx["from"])
    out += struct.pack("<B", 1 if to else 0) + (to or bytes(20))
    out += struct.pack("<QQ", num(tx["nonce"]), num(tx["gas"]))
    for name in ("gasPrice", "maxFeePerGas", "maxPriorityFeePerGas", "maxFeePerBlobGas", "value"):
        out += u256(tx.get(name))
    out += blob(raw(tx.get("input")))
    access = tx.get("accessList") or []
    out += struct.pack("<I", len(access))
    for item in access:
        out += raw(item["address"]) + struct.pack("<I", len(item["storageKeys"]))
        out += b"".join(u256(key) for key in item["storageKeys"])
    blobs = tx.get("blobVersionedHashes") or []
    return out + struct.pack("<I", len(blobs)) + b"".join(map(raw, blobs))


def encode_block(block, state, codes, hashes):
    number = num(block["number"])
    out = struct.pack("<QQQQ", number, num(block["gasUsed"]), num(block["timestamp"]), num(block["gasLimit"]))
    out += raw(block["miner"]) + u256(block.get("baseFeePerGas")) + u256(block.get("difficulty"))
    out += (raw(block.get("mixHash")) or EMPTY) + raw(block["parentHash"])
    out += struct.pack("<Q", fake_exponential(num(block.get("excessBlobGas")), 3338477))
    known = {**hashes, number - 1: raw(block["parentHash"])}
    out += b"".join(known.get(number - 1 - i, EMPTY) for i in range(256))
    used, accounts, slots = {}, b"", []
    for address, item in state.items():
        code_hash = raw(item.get("code_hash"))
        if code_hash in (b"", EMPTY, EMPTY_HASH):
            code_hash = EMPTY
        elif code_hash not in codes:
            raise ValueError(f"block {number}: no code for {address}")
        else:
            used[code_hash] = codes[code_hash]
        accounts += raw(address) + u256(item["balance"]) + struct.pack("<Q", num(item["nonce"])) + code_hash
        slots += [raw(address) + u256(key) + u256(value) for key, value in item["storage"].items()]
    out += struct.pack("<I", len(used)) + b"".join(key + blob(code) for key, code in used.items())
    out += struct.pack("<I", len(state)) + accounts + struct.pack("<I", len(slots)) + b"".join(slots)
    txs = block["transactions"]
    return out + struct.pack("<I", len(txs)) + b"".join(map(encode_tx, txs))


def generated_block(index, workload, gas_used, target_gas, code_hash):
    """One transaction whose contract CALLs the workload until about 1M gas is left."""
    target, driver, sender = "0x" + "71" * 20, "0x" + "72" * 20, "0x" + "73" * 20
    loop = bytes.fromhex("5b60205f5f5f5f73" + target[2:] + "5af150620f42405a115f5700")
    number = GENERATED_BASE + index
    block = {"number": number, "gasUsed": gas_used, "timestamp": 0x664f7ed3, "gasLimit": 30_000_000,
             "miner": "0x" + "74" * 20, "baseFeePerGas": 7, "difficulty": 0, "parentHash": "0x" + "00" * 32,
             "transactions": [{"type": 0, "from": sender, "to": driver, "nonce": 0,
                               "gas": target_gas + 1_000_000, "gasPrice": 7, "value": 0, "input": "0x"}]}
    codes = {code_hash(loop): loop, code_hash(raw(workload["bytecode"])): raw(workload["bytecode"])}
    keys = list(codes)
    plain = {"balance": 0, "nonce": 1, "storage": {}}
    state = {driver: {**plain, "code_hash": "0x" + keys[0].hex()}, target: {**plain, "code_hash": "0x" + keys[1].hex()},
             sender: {"balance": 10**18, "nonce": 0, "storage": {}}}
    return block, state, codes


def main():
    from Crypto.Hash import keccak
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pevm", type=pathlib.Path, required=True, help="risechain/pevm data/ethereum directory")
    parser.add_argument("--old", type=pathlib.Path, required=True, help="directory with the two history blocks")
    parser.add_argument("--generated", type=pathlib.Path, required=True, help="bench-gen.py output")
    parser.add_argument("--pins", type=pathlib.Path, required=True, help="pinned gas of the generated blocks")
    parser.add_argument("--design", type=pathlib.Path, required=True)
    parser.add_argument("--out", type=pathlib.Path, required=True)
    args = parser.parse_args()
    design = json.loads(args.design.read_text())["corpus"]
    codes = read_codes(gzip.decompress((args.pevm / "bytecodes.bincode.gz").read_bytes()))
    hashes = read_hashes((args.pevm / "block_hashes.bincode").read_bytes())
    bundles = {name: [] for _, name in FORKS}
    real = 0
    for path in sorted(args.pevm.glob("blocks/*"), key=lambda p: int(p.name)) + sorted(args.old.iterdir()):
        block = json.loads((path / "block.json").read_text())
        if not block["transactions"]:
            continue
        if (path / "pre_state.json").exists():
            state = json.loads((path / "pre_state.json").read_text())
        else:
            state = {}
            for address, item in json.loads((path / "state_for_execution.json").read_text()).items():
                if item["info"]["code"] != {"LegacyRaw": "0x"}:
                    raise ValueError(f"{path}: contract accounts are not supported in the old format")
                state[address] = {**item["info"], "storage": item["storage"]}
        number = num(block["number"])
        bundles[fork_of(number)].append((number, encode_block(block, state, codes, hashes)))
        real += 1
    if real != design["real_blocks"]:
        raise ValueError(f"expected {design['real_blocks']} real blocks, found {real}")
    pins = json.loads(args.pins.read_text())
    digest = lambda data: keccak.new(digest_bits=256, data=data).digest()
    workloads = json.loads(args.generated.read_text())["workloads"]
    if len(workloads) != design["generated"]["count"]:
        raise ValueError("wrong number of generated workloads")
    for index, workload in enumerate(workloads):
        block, state, own = generated_block(index, workload, pins.get(workload["id"], 0), design["generated"]["target_gas"], digest)
        bundles["CANCUN"].append((block["number"], encode_block(block, state, own, {})))
    args.out.mkdir(parents=True)
    for name, blocks in bundles.items():
        blocks.sort()
        (args.out / f"{name}.bin").write_bytes(b"SUBSET01" + struct.pack("<I", len(blocks)) + b"".join(b for _, b in blocks))
        print(name, len(blocks))


if __name__ == "__main__":
    main()
