"""Independent check of LogScope's rows, sharing no code with it.

usage: python3 -I oracle.py <site dir with rlp, eth-abi, eth-hash> <logscope binary> <archive>

Decodes the archive with pyrlp and eth-abi, evaluates each query in plain Python and compares
the text rows. Then flips one byte of a decoded amount as a negative control: the comparison
must fail, otherwise it proves nothing.
"""
import subprocess
import sys

sys.path.insert(0, sys.argv[1])
import rlp  # noqa: E402
from eth_abi import decode  # noqa: E402
from eth_hash.auto import keccak  # noqa: E402

binary, path = sys.argv[2:4]

TRANSFER = [("address", 1), ("address", 1), ("uint256", 0)]
MINT = [("address", 0), ("address", 1), ("int24", 1), ("int24", 1), ("uint128", 0), ("uint256", 0), ("uint256", 0)]
NAMES = [("string", 0), ("bytes32", 1), ("address", 1), ("uint256", 0), ("uint256", 0)]


def topic0(name, fields):
    return keccak(f"{name}({','.join(t for t, _ in fields)})".encode())


def blocks(raw):
    at = 0
    while at < len(raw):
        _, _, size, start = rlp.codec.consume_length_prefix(raw, at)
        yield rlp.decode(raw[at : start + size])
        at = start + size


def logs(raw):
    for number, receipts in enumerate(blocks(raw)):
        for receipt in receipts:
            if isinstance(receipt, bytes):
                receipt = rlp.decode(receipt[1:])
            for address, topics, data in receipt[3]:
                yield number, address, topics, data


def text(kind, value):
    if kind == "address":
        return value[2:]
    if isinstance(value, bytes):
        return value.hex()
    if isinstance(value, str):
        return value.encode().hex()
    return str(value)


def row(number, address, topics, data, fields):
    if len(topics) != 1 + sum(i for _, i in fields):
        return f"{number} rejected"
    body = iter(decode([t for t, i in fields if not i], data))
    head = iter(topics[1:])
    values = [decode([t], next(head))[0] if i else next(body) for t, i in fields]
    return " ".join([str(number), address.hex()] + [text(t, v) for (t, _), v in zip(fields, values)])


def main():
    with open(path, "rb") as f:
        everything = list(logs(f.read()))
    # The hot token and wallet are whatever the archive uses most: derive them here, too.
    transfers = topic0("Transfer", TRANSFER)
    counts = {}
    for _, address, topics, _ in everything:
        if topics[:1] == [transfers]:
            counts[address] = counts.get(address, 0) + 1
    token = max(counts, key=counts.get)
    queries = {
        "alltransfers": ("Transfer", TRANSFER, lambda a: True),
        "token": ("Transfer", TRANSFER, lambda a: a == token),
        "mint": ("Mint", MINT, lambda a: True),
        "names": ("NameRegistered", NAMES, lambda a: True),
    }
    print(f"{len(everything)} logs")
    for name, (event, fields, wanted) in queries.items():
        first = topic0(event, fields)
        want = [row(*l, fields) for l in everything if l[2][:1] == [first] and wanted(l[1])]
        got = subprocess.run([binary, "rows", path, name], capture_output=True, text=True, check=True).stdout.splitlines()
        assert want, f"{name}: the query is vacuous"
        assert got == want, f"{name}: rows differ"
        print(f"{name}: {len(want)} rows identical, {sum(r.endswith('rejected') for r in want)} rejected")

    amount = next(l for l in everything if l[2][:1] == [transfers] and len(l[2]) == 3)[3]
    with open(path, "rb") as f:
        raw = f.read()
    at = raw.index(amount) + 31
    broken = path + ".broken"
    with open(broken, "wb") as f:
        f.write(raw[:at] + bytes([raw[at] ^ 1]) + raw[at + 1 :])
    got = subprocess.run([binary, "rows", broken, "alltransfers"], capture_output=True, text=True, check=True).stdout.splitlines()
    want = [row(*l, TRANSFER) for l in everything if l[2][:1] == [transfers]]
    assert len(got) == len(want) and sum(a != b for a, b in zip(got, want)) == 1, "negative control failed"
    print("negative control: one flipped bit changes exactly one row")


main()
