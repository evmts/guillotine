"""Prove the random campaign planner conserves every requested case (dd29fe74).

Symbolically execute check.random_jobs itself. Its range has a concrete bound.
For nonnegative counts and a positive divisor, Python's divmod agrees with SMT
integer div/mod. The only other conversion is int(bool), modeled by an if.
This proves the plan, not pool delivery, worker behavior or the EVM model.
"""

from unittest.mock import patch

import z3

import check


def integer_divmod(n, divisor):
    if type(divisor) is not int or divisor <= 0:
        raise ValueError("expected a positive, concrete stream count")
    return n / divisor, n % divisor


def main():
    seed, count = z3.Ints("seed count")
    with patch.object(check, "divmod", integer_divmod, create=True), \
         patch.object(check, "int", lambda value: z3.If(value, 1, 0), create=True):
        jobs = check.random_jobs(seed, count)
    if len(jobs) != 12:
        raise ValueError("expected twelve seed streams")

    properties = [sum(size for _, size in jobs) == count]
    for index, (stream, size) in enumerate(jobs):
        # Round-robin case indices for this stream are index, index+12, ...
        # The first excluded index must reach count, the preceding one must not.
        properties.extend([
            stream == seed + index,
            size >= 0,
            index + 12 * size >= count,
            index + 12 * (size - 1) < count,
        ])

    solver = z3.Solver()
    solver.set(timeout=10_000)
    solver.add(count >= 0, z3.Not(z3.And(*properties)))
    verdict = solver.check()
    if verdict != z3.unsat:
        evidence = solver.model() if verdict == z3.sat else solver.reason_unknown()
        raise RuntimeError(f"{verdict}: {evidence}")
    print("UNSAT: stable seeds and exact round-robin counts for every nonnegative campaign size")


if __name__ == "__main__":
    main()
