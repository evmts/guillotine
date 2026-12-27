#!/usr/bin/env python3
"""Bounded independent reduction checks; no dependencies. Seed 901257, no GPU claims.

The integer oracle sorts positive exact net values. The limb model follows the
shader arithmetic separately. Algebra and source correspondence are documented
in tools/gpu-evm/MEV.md. Run with python3 -B from the repository root.
"""
from itertools import product
from random import Random

BITS = 256
MAX = (1 << BITS) - 1
MASK = (1 << 32) - 1
NONE = MASK
EMPTY = (0, NONE, 0, 0)  # net, original index, profitable count, error mask


def join(left, right):
    best = max((left, right), key=lambda item: (item[0], -item[1]))
    return best[0], best[1], left[2] + right[2], left[3] | right[3]


def limb_mul(value, factor):
    result, carry = 0, 0
    for shift in range(0, BITS, 32):
        wide = ((value >> shift) & MASK) * factor + carry
        assert wide < 1 << 64
        result |= (wide & MASK) << shift
        carry = wide >> 32
    return result, carry != 0


def limb_add(left, right):
    result, carry = 0, 0
    for shift in range(0, BITS, 32):
        wide = ((left >> shift) & MASK) + ((right >> shift) & MASK) + carry
        result |= (wide & MASK) << shift
        carry = wide >> 32
    return result, carry != 0


def limb_sub(left, right):
    result, borrow = 0, 0
    for shift in range(0, BITS, 32):
        word = (left >> shift) & MASK
        sub = ((right >> shift) & MASK) + borrow
        result |= ((word - sub) & MASK) << shift
        borrow = int(word < sub)
    assert borrow == 0
    return result


def grouped(leaves):
    parts = []
    for offset in range(0, len(leaves), 256):
        nodes = leaves[offset:offset + 256]
        nodes += [EMPTY] * (256 - len(nodes))
        stride = 128
        while stride:
            for index in range(stride):
                nodes[index] = join(nodes[index], nodes[index + stride])
            stride //= 2
        parts.append(nodes[0])
    result = EMPTY
    for part in parts:
        result = join(result, part)
    return result


def main():
    # Finite exhaustive algebra checks include neutral padding and errors on losers.
    states = [EMPTY] + [(net, index, 1, 0) for net in (1, 2, MAX) for index in (0, 255, 256)]
    states += [(net, index, count, 1) for net, index, count, _ in states]
    for left in states:
        assert join(left, EMPTY) == left
        assert join(EMPTY, left) == left
        for right in states:
            assert join(left, right) == join(right, left)
            for third in states:
                assert join(join(left, right), third) == join(left, join(right, third))

    rng = Random(901257)
    edges = [0, 1, (1 << 32) - 1, 1 << 32, (1 << 64) - 1,
             1 << 128, (1 << 255) - 1, 1 << 255, MAX]
    pairs = list(product(edges, repeat=2))
    pairs += [(rng.getrandbits(256), rng.getrandbits(256)) for _ in range(4096)]
    for left, right in pairs:
        factor = right & MASK
        total = left * factor
        assert limb_mul(left, factor) == (total & MAX, total > MAX)
        total = left + right
        assert limb_add(left, right) == (total & MAX, total > MAX)
        assert limb_sub(max(left, right), min(left, right)) == abs(left - right)
        words = [int.from_bytes(left.to_bytes(32, 'big')[i:i + 4], 'little') for i in range(0, 32, 4)]
        loaded = sum(int.from_bytes(words[7 - i].to_bytes(4, 'little'), 'big') << (32 * i) for i in range(8))
        assert loaded == left

    for count in (0, 1, 255, 256, 257, 511, 512, 513, 1025, 65536):
        for ties in (False, True):
            leaves, positives = [], []
            for index in range(count):
                paid = rng.getrandbits(250)
                gas = rng.getrandbits(240)
                output = paid + gas + 1 if ties else rng.getrandbits(256)
                net = output - paid - gas
                if net > 0:
                    positives.append((net, index))
                    leaves.append((net, index, 1, 0))
                else:
                    leaves.append(EMPTY)
            want = EMPTY
            if positives:
                net, index = sorted(positives, key=lambda item: (-item[0], item[1]))[0]
                want = net, index, len(positives), 0
            assert grouped(leaves) == want, (count, ties)
            if leaves:
                leaves[-1] = (0, NONE, 0, 1)
                assert grouped(leaves)[3] == 1

    # Unsigned offset subtraction is guarded before use in qr_leaf.
    for offset, length in product((0, 1, 7, 8, 15, MASK - 7, MASK), repeat=2):
        checked = offset <= length and length - offset >= 8
        assert checked == (offset + 8 <= length)
    print('PASS: 8000 algebra triples, 4177 arithmetic pairs, 20 grouped cases; seed 901257')


if __name__ == '__main__':
    main()
