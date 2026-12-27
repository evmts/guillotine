#!/usr/bin/env python3
"""Bounded model of input evidence; does not execute Zig or Metal."""
from itertools import product


def groups(senders):
    result = {}
    for index, sender in enumerate(senders):
        result.setdefault(sender, []).append(index)
    return list(result.values())


def summary(calls):
    if not calls or calls[0][0] is None or not calls[0][1]:
        return False, False
    to, data = calls[0]
    selector = data[:4].ljust(4, b"\0")
    uniform = all(dst == to and payload and payload[:4].ljust(4, b"\0") == selector
                  for dst, payload in calls)
    return bool(uniform), bool(uniform and all(len(payload) >= 4 for _, payload in calls))


def chunks(calls, width, fits=True):
    if not calls or calls[0][0] is None or not calls[0][1] or not fits:
        return False, False
    to, data = calls[0]
    selector = data[:4].ljust(4, b"\0")
    non_uniform, short_call = False, False
    for start in range(0, len(calls), width):
        uniform, short = True, False
        for dst, payload in calls[start:start + width]:
            if uniform:
                short = short or len(payload) < 4
                uniform = (dst is not None and bool(payload) and dst == to
                           and payload[:4].ljust(4, b"\0") == selector)
        non_uniform |= not uniform
        short_call |= short
    return not non_uniform, not non_uniform and not short_call


sender_cases = 0
for size in range(7):
    for senders in product(range(3), repeat=size):
        initial = groups(senders)
        learned = len(initial) == size
        assert learned == (len(set(senders)) == size)
        replay = [[i] for i in range(size)] if learned else groups(senders)
        assert replay == initial
        for end in range(size):
            publish = end == size and len(groups(senders[:end])) == end
            assert not publish  # A unique prefix says nothing about its suffix.
        replacement = (0,) * size
        refreshed = len(groups(replacement)) == size
        assert refreshed == (size <= 1)  # Same count cannot retain old evidence.
        sender_cases += 1

shapes = [(1, b"\0\0\0\0"), (1, b"\0\0"), (1, b"\0\0\0\1"),
          (2, b"\0\0\0\0"), (None, b"\0\0\0\0"), (1, b"")]
summary_cases = 0
for size in range(6):
    for calls in product(shapes, repeat=size):
        for width in (1, 2, 4):
            assert chunks(calls, width) == summary(calls)
            assert chunks(calls, width, fits=False) == (False, False)
            summary_cases += 1

assert len(groups((0, 1))) == 2 and len(groups((0, 1, 0))) != 3
assert summary([shapes[0]])[0] and summary([shapes[2]])[0]
assert not chunks([shapes[0], shapes[2]], 1)[0]  # Locally uniform chunks disagree.
assert summary([shapes[0], shapes[1]]) == (True, False)
print(f"passed {sender_cases} sender sequences and {summary_cases} chunk-summary cases")
