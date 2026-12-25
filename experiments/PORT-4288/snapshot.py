"""Read-only pilot for local, immutable ERC-1155 balanceOfBatch ABI snapshots."""
import argparse
import json
import os
import stat
from contextlib import contextmanager

WORD = 32
HEADER = 2 * WORD
PILOT_CAP = 64 << 20
ZIG_INPUT_CAP = 10 << 20
PAGE_CAP = 64
MAX_UINT = (1 << 256) - 1
MODES = ("model", "flat", "paged")


def word(n):
    return n.to_bytes(WORD, "big")


def values(raw):
    return (int.from_bytes(raw[i:i+WORD], "big") for i in range(0, len(raw), WORD))


class Snapshot:
    def __init__(self, fd, mode):
        if mode not in MODES:
            raise ValueError("unknown reader")
        self.fd = fd
        self.mode = mode
        self.bytes_read = 0
        meta = os.fstat(fd)
        cap = ZIG_INPUT_CAP if mode == "model" else PILOT_CAP
        if not stat.S_ISREG(meta.st_mode) or not HEADER <= meta.st_size <= cap:
            raise ValueError("snapshot file kind or size out of range")
        offset, self.count = values(self.read(0, HEADER))
        if offset != WORD or HEADER + self.count * WORD != meta.st_size:
            raise ValueError("not one canonical ABI uint256[]")
        if mode != "paged":
            raw = self.read(HEADER, self.count * WORD)
            if mode == "model":
                # Model a tagged intermediate, then an owned typed array.
                tagged = [(0, v) for v in values(raw)]
                self.eager = tuple(v for _, v in tagged)
            else:
                # Optimistic eager control: one owned wire-order buffer.
                self.eager = raw

    def read(self, at, size):
        raw = os.pread(self.fd, size, at) if size else b""
        self.bytes_read += len(raw)
        if len(raw) != size:
            raise ValueError("short snapshot read")
        return raw

    def page(self, first, count):
        if not 0 <= first <= self.count or not 0 <= count <= min(PAGE_CAP, self.count-first):
            raise ValueError("page outside snapshot or too wide")
        if self.mode == "model":
            return self.eager[first:first+count]
        at, size = first * WORD, count * WORD
        raw = self.read(HEADER+at, size) if self.mode == "paged" else self.eager[at:at+size]
        return tuple(values(raw))


@contextmanager
def snapshot(path, mode="paged"):
    # Keep the descriptor, so pathname replacement cannot mix two snapshots.
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    try:
        yield Snapshot(fd, mode)
    finally:
        os.close(fd)


def render(snap, windows):
    return json.dumps({
        "total": snap.count,
        "pages": [
            {"start": first, "balances": [str(v) for v in snap.page(first, count)]}
            for first, count in windows
        ],
    }, separators=(",", ":"))


def sample(i):
    if i < 3:
        return (0, MAX_UINT, 1 << 128)[i]
    return ((i+1) * (1 << 177) + i * 0x9e3779b97f4a7c15 + 7) & MAX_UINT


def fixture(path, count):
    if not 0 <= count <= (PILOT_CAP-HEADER)//WORD:
        raise ValueError("fixture size out of range")
    with open(path, "xb") as out:
        out.write(word(WORD) + word(count))
        for at in range(0, count, 4096):
            out.write(b"".join(word(sample(i)) for i in range(at, min(count, at+4096))))


def window(arg):
    try:
        first, count = arg.split(":")
        return int(first), int(count)
    except ValueError as exc:
        raise argparse.ArgumentTypeError("expected START:COUNT") from exc


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    make = sub.add_parser("fixture", help="generate a synthetic ABI result")
    make.add_argument("file")
    make.add_argument("balances", type=int)
    view = sub.add_parser("view", help="display zero-based windows in a raw ABI result")
    view.add_argument("file")
    view.add_argument("windows", type=window, nargs="+")
    view.add_argument("--mode", choices=MODES, default="paged")
    args = parser.parse_args()
    try:
        if args.command == "fixture":
            fixture(args.file, args.balances)
        else:
            with snapshot(args.file, args.mode) as snap:
                print(render(snap, args.windows))
    except (OSError, ValueError) as exc:
        parser.exit(2, f"{exc}\n")


if __name__ == "__main__":
    main()
