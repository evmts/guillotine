"""Join commit input digests with builds: ledger.py WORKDIR FROM TO > ledger.jsonl

The code digest is taken after `strip`: debug information holds build paths and line numbers, so two commits can
have different files and the same program. Commits whose build inputs (src, lib, bench, zig-pkg, root build files) have the same digest reuse one build.
"""
import functools
import hashlib
import json
import subprocess
import sys
import tempfile
from pathlib import Path

work, start, stop = Path(sys.argv[1]).resolve(), int(sys.argv[2]), int(sys.argv[3])


@functools.cache
def code_digest(binary):
    with tempfile.TemporaryDirectory() as scratch:
        copy = Path(scratch) / "stripped"
        subprocess.run(["strip", "-o", copy, binary], check=True)
        return hashlib.sha256(copy.read_bytes()).hexdigest()


builds = {}
for path in work.glob("out/*/build.json"):
    build = json.loads(path.read_text())
    builds[build["input_digest"]] = build
for line in (work / "dl/inputs.jsonl").read_text().splitlines()[start:stop]:
    row = json.loads(line)
    build = builds.get(row["input_digest"], {})
    digest = build.get("binary_sha256")
    binary = str(work / "out" / build["sha"] / "bin/guillotine-bench-blocks") if digest else None
    print(json.dumps({"sha": row["sha"], "binary_sha256": digest, "code_sha256": code_digest(binary) if digest else None,
                      "binary": binary}))
