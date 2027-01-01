"""Deterministic ABI calldata: one fixed value per type, no randomness."""

RATE = 136
MASK = (1 << 64) - 1
ADDRESS = 0x2222222222222222222222222222222222222222


def keccak256(data: bytes) -> bytes:
    def rol(x, n):
        return ((x << n) | (x >> (64 - n))) & MASK if n else x

    state = [[0] * 5 for _ in range(5)]
    padded = bytearray(data) + b"\x01"
    padded += b"\x00" * (-len(padded) % RATE)
    padded[-1] |= 0x80
    for start in range(0, len(padded), RATE):
        for i in range(RATE // 8):
            offset = start + 8 * i
            state[i % 5][i // 5] ^= int.from_bytes(padded[offset : offset + 8], "little")
        lfsr = 1
        for _ in range(24):
            c = [state[x][0] ^ state[x][1] ^ state[x][2] ^ state[x][3] ^ state[x][4] for x in range(5)]
            d = [c[(x - 1) % 5] ^ rol(c[(x + 1) % 5], 1) for x in range(5)]
            state = [[state[x][y] ^ d[x] for y in range(5)] for x in range(5)]
            x, y, current = 1, 0, state[1][0]
            for t in range(24):
                x, y = y, (2 * x + 3 * y) % 5
                current, state[x][y] = state[x][y], rol(current, (t + 1) * (t + 2) // 2 % 64)
            state = [
                [state[x][y] ^ (~state[(x + 1) % 5][y] & state[(x + 2) % 5][y] & MASK) for y in range(5)]
                for x in range(5)
            ]
            for j in range(7):
                if lfsr & 1:
                    state[0][0] ^= 1 << ((1 << j) - 1)
                lfsr = (lfsr << 1) ^ (0x171 if lfsr & 0x80 else 0)
    return b"".join(state[i % 5][i // 5].to_bytes(8, "little") for i in range(4))


def word(value: int) -> bytes:
    return (value % (1 << 256)).to_bytes(32, "big")


def canonical(param) -> str:
    kind = param["type"]
    if kind.startswith("tuple"):
        return "(" + ",".join(canonical(c) for c in param["components"]) + ")" + kind[5:]
    return kind


def element(param):
    """(element parameter, fixed length or None) of an array type, else None."""
    if not param["type"].endswith("]"):
        return None
    base, _, size = param["type"][:-1].rpartition("[")
    return {**param, "type": base}, int(size) if size else None


def dynamic(param) -> bool:
    array = element(param)
    if array:
        return array[1] is None or dynamic(array[0])
    if param["type"] == "tuple":
        return any(dynamic(c) for c in param["components"])
    return param["type"] in ("bytes", "string")


def encode_all(params) -> bytes:
    encoded = [encode(p) for p in params]
    head_size = sum(32 if dynamic(p) else len(e) for p, e in zip(params, encoded))
    head, tail = b"", b""
    for p, e in zip(params, encoded):
        if dynamic(p):
            head += word(head_size + len(tail))
            tail += e
        else:
            head += e
    return head + tail


def encode(param) -> bytes:
    array = element(param)
    if array:
        inner, size = array
        body = encode_all([inner] * (2 if size is None else size))
        return word(2) + body if size is None else body
    kind = param["type"]
    if kind == "tuple":
        return encode_all(param["components"])
    if kind in ("bytes", "string"):
        data = b"reuse-breakeven!" * 4
        return word(len(data)) + data
    if kind.startswith("bytes"):
        return (b"\x11" * int(kind[5:])).ljust(32, b"\x00")
    if kind == "address":
        return word(ADDRESS)
    if kind == "function":
        return (b"\x22" * 24).ljust(32, b"\x00")
    if kind == "bool" or kind.startswith(("uint", "int")):
        return word(1)
    raise ValueError(f"unsupported ABI type {kind}")


def calldata(function) -> bytes:
    signature = function["name"] + "(" + ",".join(canonical(p) for p in function["inputs"]) + ")"
    return keccak256(signature.encode())[:4] + encode_all(function["inputs"])
