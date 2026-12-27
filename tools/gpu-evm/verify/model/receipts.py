#!/usr/bin/env python3
"""Bounded arithmetic/control checks for CHECKED-VIEW.md; no Zig execution."""
from itertools import product


def main():
    checks = 0
    # The two forms of payload rounding used in sizing and filling.
    for length, topics, words in product(range(34), range(6), range(65)):
        sized = 7 + 8 * topics + (length + 3) // 4
        filled = 7 + 8 * topics + (length // 4 + (length % 4 != 0))
        assert sized == filled
        if topics <= 4 and words >= sized:
            assert length <= (sized - 7 - 8 * topics) * 4
            assert 0 <= words - sized < words
        checks += 1
    # Per-component prefix/cursor checks in fillChunkKnown are equivalent to
    # exact final totals for nonnegative contributions, independent of start.
    for start, first, second, total in product(range(3), range(5), range(5), range(10)):
        cursor = start
        copied = True
        for size in (first, second):
            cursor += size
            copied &= cursor <= start + total
        copied &= cursor == start + total
        assert copied == (first + second == total)
        checks += 1
    # Two chunks, each with independently chosen log/topic/byte contributions.
    # Include the plain decoder exception and a late flagged-part fallback.
    shapes = tuple(product(range(2), repeat=3))
    for actual, claimed, flags in product(product(shapes, repeat=2),
                                          product(shapes, repeat=2),
                                          product(range(2), repeat=2)):
        plain = sum(part[0] + part[2] for part in claimed) == 0
        fallback = any(flags)
        valid = fallback or all(
            got[0] == want[0] and got[2] == want[2] and (plain or got[1] == want[1])
            for got, want in zip(actual, claimed))
        if fallback:
            decoded = True
        elif plain:
            decoded = all(got[0] == 0 and got[2] == 0 for got in actual)
        else:
            cursor = [0, 0, 0]
            end = [0, 0, 0]
            decoded = True
            for got, want in zip(actual, claimed):
                cursor = [value + size for value, size in zip(cursor, got)]
                end = [value + size for value, size in zip(end, want)]
                decoded &= all(value <= cap for value, cap in zip(cursor, end))
                decoded &= cursor == end
        assert valid == decoded, (actual, claimed, flags)
        checks += 1
    print(f"receipt arithmetic/control model: {checks} bounded cases passed (not Zig execution)")


if __name__ == '__main__':
    main()
