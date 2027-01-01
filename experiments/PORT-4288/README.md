# PORT-4288: browse ERC-1155 balances without decoding the whole result
The input is the **binary** ABI return from ERC-1155 `balanceOfBatch`, with
one `uint256[]`. Indices refer to the original ordered account/token pairs;
this tool does not infer those pairs, filter/sort values, or call a node.
Use a final, immutable scratch snapshot. If the source is RPC response hex,
hex-to-binary conversion and capture are prior O(file-size) work, not measured.

From the repository root (CPython 3.9+ on a POSIX system with `os.pread`):
```sh
cd experiments/PORT-4288
python3 -B -m unittest -v test_snapshot
python3 -B bench.py
d=$(mktemp -d)
python3 -B snapshot.py fixture "$d/result.abi" 131072
python3 -B snapshot.py view "$d/result.abi" 0:3 131071:1
```
Each window is zero-based `start:count`, at most 64 rows. Balances are JSON
decimal strings to preserve all 256 bits. If the contract read was reverted,
do not pass its revert data as a result. No upstream code runs.

- `model`: Python model of the current Zig tagged-values-to-owned-array
  path, retaining the 10 MiB total input limit. This is not a Zig benchmark;
  Zig's allocation-size caps and wider ABI acceptance are not modeled.
- `flat`: optimistic full-file eager control: one bulk payload read into
  an owned wire-order buffer, converting numbers only for displayed rows.
  A same-stack alternative is a direct typed decode with a reusable
  allocator; the flat control avoids even that whole-array conversion cost.
- `paged`: use the ABI payload as a read-only random-access store. Keep the
  descriptor and read only requested windows; no per-row index to build.

For canonical single-array encoding the offset word is 32, the count word
is at 32, and the exact size is 64 + 32n. For a valid window (s,k), the first
word starts at 64 + 32s and the end is 64 + 32(s+k), at most file size. Fixed
width and big-endian conversion ensure every returned balance matches its
corresponding ABI word; all 32-byte words are legal uint256s. The prototype
rejects trailing bytes and noncanonical layout, has a separate 64 MiB local
pilot limit and cannot detect in-place equal-size file changes. It does not
replace the generic ABI parser. The test suite covers known words, decoder
bounds, descriptor lifetime, and seeded generated windows.

The benchmark times open + checks + window reads + JSON rendering + close.
It excludes snapshot creation, wire fetch, conversion, terminal output,
cold-storage effects and filesystem page-cache traffic. Read counts are
bytes returned to userspace, not disk I/O or process memory. It checks exact
value/order equivalence for every run. Dense and tiny cases are controls
where demand paging should not buy a meaningful advantage. A 32 MiB local
fixture is a stress case, not a claim that public providers return it.
