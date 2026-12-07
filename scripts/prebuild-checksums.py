#!/usr/bin/env python3
"""Write stable SHA256SUMS.txt without hashing the manifest itself."""
import hashlib
import sys
from pathlib import Path

directory = Path(sys.argv[1])
files = sorted(p for p in directory.iterdir() if p.is_file() and p.name != "SHA256SUMS.txt")
if not files:
    raise SystemExit("No release assets to checksum")
lines = []
for path in files:
    with path.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    lines.append(f"{digest}  {path.name}\n")
(directory / "SHA256SUMS.txt").write_text("".join(lines))
