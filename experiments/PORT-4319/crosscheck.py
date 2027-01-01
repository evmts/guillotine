#!/usr/bin/env python3
"""Ask the unmodified bench/blocks revm runner the same questions as `whatif` and compare answers.

The shipped runner can only answer by replaying an edited bundle and reporting which receipts no
longer match. Its mismatch list must equal the receipt changes `whatif` reports, transaction by
transaction, with the same old and new gas and status.

  python3 crosscheck.py WHATIF RUNNER BUNDLE WORKDIR [QUESTION...]

Without questions it asks one of each exportable kind about contracts in the bundle.
"""
import json
import pathlib
import re
import subprocess
import sys
import time

LINE = re.compile(r"mismatch block=(\d+) tx=(\d+) type=\d+ status=(\w+)/(\w+) gas=(\d+)/(\d+)")


def runner(binary, bundle):
    start = time.monotonic()
    done = subprocess.run(
        [binary, "--bundle", bundle, "--iterations", "1", "--warmup", "0", "--verbose-mismatches", "100000000"],
        capture_output=True, text=True, check=True,
    )
    wall = (time.monotonic() - start) * 1e3
    replay = float(re.search(r"Warm median:\s+([\d.]+) ms", done.stdout)[1])
    rows = set()
    for m in LINE.finditer(done.stderr):
        rows.add((int(m[1]), int(m[2]), m[4] == "true", m[3] == "true", int(m[6]), int(m[5])))
    return rows, replay, wall


def default_questions(path):
    bundle = json.loads(pathlib.Path(path).read_text())
    accounts = {a["address"]: a for a in bundle["accounts"]}
    calls = [
        (b, t, tx, accounts[tx["to"]])
        for b, block in enumerate(bundle["blocks"])
        for t, tx in enumerate(block["transactions"])
        if tx["to"] in accounts and accounts[tx["to"]]["code_id"] and len(tx["input"]) > 2
    ]
    # Generated bundles number their code: 1 is a token, 2 a pool, 3 the compute contract.
    pick = lambda code, n: [c for c in calls if c[3]["code_id"] == code][n]
    _, _, _, pool = pick(2, 0)
    _, _, _, token = pick(1, 0)
    _, _, _, other = pick(1, 40)
    b, t, tx, _ = pick(2, 5)
    return [
        f"slot {pool['address']} 0x2 0x3d9",
        f"slot {token['address']} {token['storage'][0][0]} 0x0",
        f"code {other['address']} 0xfe",
        f"input {b} {t} 0x{'0' * 58}abcdef{tx['input'][66:]}",
    ]


def main():
    whatif, binary, bundle, workdir, *questions = sys.argv[1:]
    questions = questions or default_questions(bundle)
    rows, replay, wall = runner(binary, bundle)
    print(f"unedited: {len(rows)} mismatches, shipped replay {replay:.0f} ms, process {wall:.0f} ms")
    if rows:
        sys.exit("the bundle does not match its own receipts")
    answers = subprocess.run(
        [whatif, "query", "--bundle", bundle, "--json-lines"],
        input="\n".join(questions) + "\n", capture_output=True, text=True, check=True,
    ).stdout.splitlines()
    assert len(answers) == len(questions), answers
    failed = False
    for n, (question, raw) in enumerate(zip(questions, answers)):
        answer = json.loads(raw)
        ours = {
            (r["block"], r["tx"], r["old_success"], r["new_success"], r["old_gas"], r["new_gas"])
            for r in answer["receipts"]
            if (r["old_success"], r["old_gas"]) != (r["new_success"], r["new_gas"])
        }
        edited = str(pathlib.Path(workdir) / f"edited-{n}.json")
        subprocess.run([whatif, "export", "--bundle", bundle, "--edit", question, "--out", edited], check=True)
        theirs, replay, wall = runner(binary, edited)
        same = ours == theirs
        failed |= not same
        print(
            f"{'same' if same else 'DIFFERENT'}: {len(theirs)} receipts change by status or gas"
            f" ({len(answer['receipts'])} including logs and output); whatif {answer['ms']:.2f} ms,"
            f" shipped replay {replay:.0f} ms, process {wall:.0f} ms | {question[:70]}"
        )
    sys.exit(failed)


if __name__ == "__main__":
    main()
