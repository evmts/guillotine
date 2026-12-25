"""Original producer/consumer archive envelope for an offline packaging pilot."""
import argparse
import base64
import binascii
import hashlib
import json
from pathlib import Path

FORMAT = "voltaire-abi-capsule-demo/1"
AR_MAGIC = b"!<arch>\n"
MAX_ARCHIVE = 16 * 1024 * 1024
MAX_CAPSULE = MAX_ARCHIVE * 4 // 3 + 4096


def read_bounded(path, limit):
    with Path(path).open("rb") as stream:
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise ValueError("file exceeds demo size limit")
    return data


def write_new(path, data):
    with Path(path).open("xb") as stream:
        stream.write(data)


def pack(archive, output, target, abi, revision):
    data = read_bounded(archive, MAX_ARCHIVE)
    if not data.startswith(AR_MAGIC):
        raise ValueError("expected a static archive")
    doc = dict(format=FORMAT, target=target, abi=abi, revision=revision,
               sha256=hashlib.sha256(data).hexdigest(),
               archive=base64.b64encode(data).decode("ascii"))
    write_new(output, (json.dumps(doc, sort_keys=True, separators=(",", ":")) + "\n").encode())


def install(capsule, output, target, abi, revision):
    raw = read_bounded(capsule, MAX_CAPSULE)
    try:
        doc = json.loads(raw)
    except (ValueError, RecursionError) as exc:
        raise ValueError("invalid capsule manifest") from exc
    if not isinstance(doc, dict) or set(doc) != {
        "format", "target", "abi", "revision", "sha256", "archive"
    }:
        raise ValueError("invalid capsule manifest")
    for field, want in (("format", FORMAT), ("target", target), ("abi", abi),
                        ("revision", revision)):
        if doc[field] != want:
            raise ValueError(f"{field} mismatch")
    if not isinstance(doc["archive"], str):
        raise ValueError("invalid archive encoding")
    try:
        data = base64.b64decode(doc["archive"], validate=True)
    except (ValueError, binascii.Error) as exc:
        raise ValueError("invalid archive encoding") from exc
    if len(data) > MAX_ARCHIVE or not data.startswith(AR_MAGIC):
        raise ValueError("expected a bounded static archive")
    if hashlib.sha256(data).hexdigest() != doc["sha256"]:
        raise ValueError("archive digest mismatch")
    write_new(output, data)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("pack", "install"))
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    for flag in ("target", "abi", "revision"):
        parser.add_argument("--" + flag, required=True)
    args = parser.parse_args()
    operation = pack if args.action == "pack" else install
    try:
        operation(args.source, args.output, args.target, args.abi, args.revision)
    except (OSError, ValueError) as exc:
        parser.exit(2, f"{exc}\n")


if __name__ == "__main__":
    main()
