#!/usr/bin/env python3
"""Arithmetic obligations for engine_receipts.validate (64-bit host).

Run from the repository root with the existing Z3 Python environment. These are
lemmas for the source-level argument in CHECKED-VIEW.md, not extracted Zig proofs.
"""
from z3 import And, Ints, Not, Or, Solver, unsat


def prove(name, assumptions, violation):
    solver = Solver()
    solver.set(timeout=5000)
    solver.add(*assumptions, violation)
    result = solver.check()
    if result != unsat:
        raise SystemExit(f"failed: {name}: {result}")
    print(f"proved {name}")


u32 = 2**32 - 1
u64 = 2**64 - 1
offset, length, words, topics = Ints("offset length words topics")
fields = [0 <= offset, offset <= u32, 0 <= length, length <= u32]
prove("output end widens before multiply and add", fields,
      Or(4 * offset + length < 0, 4 * offset + length > u64))
prove("log end widens before add", fields,
      Or(offset + length < 0, offset + length > u64))
size = 7 + 8 * topics + (length + 3) / 4
header = [0 <= length, length <= u32, 0 <= topics, topics <= 4,
          size <= words, words <= u32]
prove("accepted log contains all topic words and payload bytes", header,
      Or(7 + 8 * topics > words,
         length > 4 * (size - 7 - 8 * topics), size < 7, size > u64))
prove("accepted log advances within the remaining words", header,
      Or(words - size < 0, words - size >= words))

# Each parsed log consumes its header, topics and ceil(length/4) data words.
# Inductively its payload contributes at most four times the consumed words.
prior, data, consumed, span = Ints("prior data consumed span")
prove("payload bound composes over parsed logs",
      [0 <= prior, prior <= 4 * consumed, 0 <= consumed,
       0 <= data, data <= 4 * span, 0 <= span],
      prior + data > 4 * (consumed + span))
# At most 256 receipts per Need: out_len <= u32, log_words <= u32;
# log_count <= u32, and each log contributes at most four topics.
receipts, logs, total_topics, total_bytes = Ints("receipts logs total_topics total_bytes")
prove("one chunk's Need fits usize on the supported 64-bit host",
      [0 <= receipts, receipts <= 256,
       0 <= logs, logs <= receipts * u32,
       0 <= total_topics, total_topics <= 4 * receipts * u32,
       0 <= total_bytes, total_bytes <= 5 * receipts * u32],
      Or(logs > u64, total_topics > u64, total_bytes > u64))

# Apply componentwise to logs, topics and bytes. measureReceipt accumulates
# the same nonnegative contributions that fillChunkKnown/copyLogs consume.
start, prefix, suffix, budget = Ints("start prefix suffix budget")
nonnegative = [0 <= start, 0 <= prefix, 0 <= suffix, 0 <= budget]
prove("exact chunk totals imply every prefix fits its destination",
      nonnegative + [prefix + suffix == budget],
      start + prefix > start + budget)
prove("decoder final cursor equality is validator total equality", nonnegative,
      (start + prefix + suffix == start + budget) != (prefix + suffix == budget))
prove("zero global log and byte totals require zero per-chunk totals", nonnegative,
      And(prefix + suffix == 0, Or(prefix != 0, suffix != 0)))
prove("plain receipt contributions vanish when their sum is zero", nonnegative,
      And(prefix + suffix == 0, Not(And(prefix == 0, suffix == 0))))
