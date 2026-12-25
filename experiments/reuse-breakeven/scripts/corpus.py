#!/usr/bin/env python3
"""Build the 100-contract corpus from pinned public sources.

    corpus.py candidates --guillotine DIR --cache DIR --out candidates.json
    corpus.py select     --candidates F --probe F --guillotine DIR --out corpus.json --manifest F
    corpus.py verify     --corpus corpus.json --manifest F

Selection never sees a jit time. Rules, in order (see README.md):
  1. Every OSAKA workload in Guillotine's bench/compare whose target has code
     and whose interpreted call takes at most MAX_NS (1,024 calls must fit).
  2. npm artifacts, one package at a time in PACKAGES order (round robin), in path
     order, deduplicated by runtime code without the CBOR metadata trailer.
     The call is the successful ABI function with the median gas.
"""
import argparse, base64, hashlib, io, json, pathlib, tarfile, urllib.request

import abi

SIZE = 100
MAX_NS = 1_000_000
GAS = 0x1000000
CALLER = "0x1111111111111111111111111111111111111111"
TARGET = "0xcccccccccccccccccccccccccccccccccccccccc"
BLOCK = {
    "number": "0x1", "timestamp": "0x1", "coinbase": "0x" + "00" * 20, "basefee": "0x0",
    "prevrandao": "0x" + "00" * 32, "gas_limit": "0x7fffffffffffffff", "chain_id": "0x1",
}
# name, version, sha256 of the registry tarball
PACKAGES = [
    ("@openzeppelin/contracts", "4.9.6", "32b6b5c684c48ad0260baeffe61105b74f390115dbdc0d8853c6ceca8a8610bb"),
    ("@openzeppelin/contracts", "5.1.0", "fcddd83ee65457e2dd40d207010c885b45cdf6ea2360ca8c9d4cf2cca5e2b3b2"),
    ("@uniswap/v2-core", "1.0.1", "f01288aaf73a89d2ff541b7276cec215ce2c480cafbed33b0da9c89853f976a2"),
    ("@uniswap/v2-periphery", "1.1.0-beta.0", "c3f1cda4ee1e00e877eb15ab508e574dfd6ae5e742be97fef41105d84a198784"),
    ("@uniswap/v3-core", "1.0.1", "141b001e2a376fff867cb24e0713b2834095cb1250c13aae263d9a646446d329"),
    ("@uniswap/v3-periphery", "1.4.4", "7177174c4b8c66bd1d61e7c4127ee15e95f851edfb1a65ee8225b6ab4f818bd7"),
    ("@uniswap/swap-router-contracts", "1.3.1", "efad19ccb35c90338981f06ef7acc6daa5cce7a8139611167270eb7b2a1e26df"),
    ("@uniswap/merkle-distributor", "1.0.1", "f79a69f4d8dc4b3f75c1107eb3bfe3d4c36c60b898437f61423db6fbeca20dea"),
    ("@uniswap/governance", "1.0.2", "b176f4d2d94751b65cb1a25827cb4f1dbfc856c7567b9b8518bcf4910c0440c2"),
    ("@safe-global/safe-contracts", "1.4.1", "8803f7cf26e2c58300b8136342faa7b8bce59436e300f52115fa25b095e0bf79"),
    ("@ensdomains/ens-contracts", "1.2.5", "ec1a4c27751ffc3846174c69f84c1e7fcb6cae4cef9251e0388434a930b0dd13"),
    ("@aave/core-v3", "1.19.3", "a7bd560885fa804a5233ceb8f9c4da4ef3336246590b6f35e4eaedef044a8679"),
]


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def fetch(name, version, digest, cache: pathlib.Path) -> bytes:
    base = name.split("/")[-1]
    path = cache / f"{name.replace('/', '_')}-{version}.tgz"
    if not path.exists():
        url = f"https://registry.npmjs.org/{name}/-/{base}-{version}.tgz"
        with urllib.request.urlopen(url) as response:
            path.write_bytes(response.read())
    data = path.read_bytes()
    if sha(data) != digest:
        raise SystemExit(f"{path}: sha256 {sha(data)} differs from the pin {digest}")
    return data


def artifacts(tarball: bytes):
    """(path, runtime hex, abi) of every linked artifact, in path order."""
    found = []
    with tarfile.open(fileobj=io.BytesIO(tarball), mode="r:gz") as tar:
        for member in tar.getmembers():
            if not member.isfile() or not member.name.endswith(".json"):
                continue
            try:
                doc = json.loads(tar.extractfile(member).read())
            except ValueError:
                continue
            if not isinstance(doc, dict) or not isinstance(doc.get("abi"), list):
                continue
            code = doc.get("deployedBytecode") or (doc.get("evm") or {}).get("deployedBytecode")
            if isinstance(code, dict):
                code = code.get("object")
            if not isinstance(code, str):
                continue
            code = code.removeprefix("0x").lower()
            if len(code) < 200 or any(c not in "0123456789abcdef" for c in code):
                continue  # interface, stub, or unlinked library reference
            found.append((member.name, code, doc["abi"]))
    return sorted(found, key=lambda item: item[0])


def body(code: str) -> str:
    """Runtime code without solc's CBOR metadata, so rebuilds count once."""
    size = int(code[-4:], 16) * 2 + 4
    return code[:-size] if size < len(code) and code[-size] == "a" else code


def in_tree(root: pathlib.Path):
    folder = root / "bench/compare/workloads"
    for entry in json.loads((folder / "manifest.json").read_text())["workloads"]:
        raw = (folder / entry["file"]).read_bytes()
        doc = json.loads(raw)
        target = [a for a in doc["accounts"] if a["address"].lower() == doc["tx"]["to"].lower()]
        if doc["hardfork"] != "OSAKA" or not target or len(target[0]["code"]) <= 2:
            continue
        doc["code"] = target[0]["code"].removeprefix("0x").lower()
        doc["pin"] = {"source": f"guillotine:bench/compare/workloads/{entry['file']}", "sha256": sha(raw)}
        yield doc


def candidates(root: pathlib.Path, cache: pathlib.Path):
    out, seen = [], set()
    for doc in in_tree(root):
        doc["inputs"] = [doc["tx"]["input"]]
        seen.add(body(doc["code"]))
        out.append(doc)
    for name, version, digest in PACKAGES:
        for path, code, interface in artifacts(fetch(name, version, digest, cache)):
            if body(code) in seen:
                continue
            seen.add(body(code))
            functions = sorted(
                (f for f in interface if f.get("type", "function") == "function" and f.get("name")),
                key=lambda f: (f["name"], len(f["inputs"])),
            )
            slug = f"{name.split('/')[-1]}-{version}-{pathlib.Path(path).stem}"
            out.append({
                "name": slug if all(c["name"] != slug for c in out) else f"{slug}-{sha(code.encode())[:8]}",
                "hardfork": "OSAKA", "category": "npm", "block": BLOCK, "code": code,
                "accounts": [
                    {"address": CALLER, "balance": "0x" + "ff" * 12, "nonce": 0, "code": "0x", "storage": []},
                    {"address": TARGET, "balance": "0x0", "nonce": 1, "code": "0x" + code, "storage": []},
                ],
                "tx": {"caller": CALLER, "to": TARGET, "value": "0x0", "input": "0x", "gas_limit": hex(GAS),
                       "gas_price": "0x0", "nonce": 0, "access_list": []},
                "functions": [f["name"] for f in functions],
                "inputs": ["0x" + abi.calldata(f).hex() for f in functions],
                "pin": {"source": f"npm:{name}@{version}:{path}", "sha256": digest},
            })
    return out


def select(cands, probe, timing, size=SIZE, max_ns=MAX_NS):
    ok = {}
    for row in probe:
        if row["success"]:
            ok.setdefault(row["name"], []).append((row["gas"], row["input"]))
    chosen, queues = [], {}
    for c in cands:
        runs = sorted(ok.get(c["name"], []))
        if not runs or (c["category"] != "npm" and timing[c["name"]] > max_ns):
            continue
        c = dict(c)
        gas, index = runs[(len(runs) - 1) // 2]
        c["tx"] = {**c["tx"], "input": c["inputs"][index]}
        c["function"] = c.pop("functions", ["fixture calldata"] * len(c["inputs"]))[index]
        del c["inputs"]
        if c["category"] == "npm":
            queues.setdefault(c["pin"]["source"].rsplit(":", 1)[0], []).append(c)
        else:
            chosen.append(c)
    while len(chosen) < size and any(queues.values()):
        for queue in queues.values():
            if queue and len(chosen) < size:
                chosen.append(queue.pop(0))
    if len(chosen) != size:
        raise SystemExit(f"only {len(chosen)} contracts qualify, need {size}")
    return chosen


def manifest(corpus):
    return [
        {"name": c["name"], "source": c["pin"]["source"], "source_sha256": c["pin"]["sha256"],
         "code_bytes": len(c["code"]) // 2, "code_sha256": sha(bytes.fromhex(c["code"])),
         "function": c["function"], "calldata_sha256": sha(bytes.fromhex(c["tx"]["input"].removeprefix("0x"))),
         "workload_sha256": sha(json.dumps([c["block"], c["accounts"], c["tx"]], sort_keys=True).encode())}
        for c in corpus
    ]


def rows(path):
    return [json.loads(line) for line in pathlib.Path(path).read_text().splitlines()]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["candidates", "select", "verify"])
    for flag in ("guillotine", "cache", "out", "candidates", "probe", "timing", "manifest", "corpus"):
        parser.add_argument("--" + flag, type=pathlib.Path)
    args = parser.parse_args()
    if args.command == "candidates":
        args.cache.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(candidates(args.guillotine, args.cache)))
        return
    if args.command == "select":
        timing = {r["name"]: r["ns_per_call"] for r in rows(args.timing) if r["engine"] == "interp"}
        corpus = select(json.loads(args.candidates.read_text()), rows(args.probe), timing)
        args.out.write_text(json.dumps(corpus))
        if not args.manifest.exists():
            args.manifest.write_text("[\n" + ",\n".join(map(json.dumps, manifest(corpus))) + "\n]\n")
    else:
        corpus = json.loads(args.corpus.read_text())
    if manifest(corpus) != json.loads(args.manifest.read_text()):
        raise SystemExit("corpus differs from the committed manifest")
    print(f"{len(corpus)} contracts match {args.manifest.name}")


if __name__ == "__main__":
    main()
