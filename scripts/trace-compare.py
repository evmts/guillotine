#!/usr/bin/env python3
"""Compare two saved Guillotine struct traces and optional post-state observations."""

import argparse
import json
import re
import sys
from pathlib import Path

DEFAULT_LIMIT = 8 * 1024 * 1024
MAX_LIMIT = 256 * 1024 * 1024
STEP = ("depth", "pc", "op", "gas", "gas_cost", "stack")
RESULT = ("success", "reverted", "gas_used", "gas_left", "output", "logs")
OPTIONAL = ("created_address", "halt_reason", "error")
TRACE = ("chain", "hardfork", "tracer", "truncated", "total_steps", "struct_logs") + RESULT


def require(condition, message):
    if not condition:
        raise ValueError(message)


def unique(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "duplicate key")
        result[key] = value
    return result


def shape(value, required, optional=()):
    require(isinstance(value, dict) and set(required) <= value.keys() <= set(required + optional),
            f"expected fields {', '.join(required)} with no unsupported fields")


def number(value, field, low=0, high=2**64 - 1):
    require(type(value) is int and low <= value <= high, f"invalid {field}")


def data(value, size=None):
    require(isinstance(value, str) and re.fullmatch(r"0x[0-9a-fA-F]*", value)
            and len(value) % 2 == 0 and (size is None or len(value) == 2 + 2 * size),
            "expected 0x-prefixed bytes" if size is None else f"expected {size} bytes")
    return value.lower()


def word(value, digits=64):
    require(isinstance(value, str) and 3 <= len(value) <= digits + 2
            and re.fullmatch(r"0x[0-9a-fA-F]+", value), "invalid hex quantity")
    return hex(int(value, 16))


def trace(obj):
    require(isinstance(obj, dict) and obj.get("tracer") == "struct",
            "capture a complete trace with guillotine trace --tracer struct --stack-items 1024 --json")
    shape(obj, TRACE, OPTIONAL + ("stack_truncated",))
    require(obj.get("stack_truncated", False) is False,
            "incomplete stack. Capture again with --stack-items 1024")
    for field in ("chain", "hardfork"):
        require(isinstance(obj[field], str) and re.fullmatch(r"[A-Za-z0-9_.-]{1,100}", obj[field]),
                f"invalid {field}")
    for field in ("gas_used", "gas_left", "total_steps"):
        number(obj[field], field)
    require(type(obj["success"]) is bool and type(obj["reverted"]) is bool
            and not (obj["success"] and obj["reverted"]), "invalid execution status")
    halted = not obj["success"] and not obj["reverted"]
    # exec.resultValue always includes halt_reason on a non-revert failure.
    require(("halt_reason" in obj) == halted, "inconsistent halt status")
    require(halted or "error" not in obj, "unexpected error on a success or revert")
    for key in ("halt_reason", "error"):
        if key in obj:
            require(isinstance(obj[key], str) and obj[key], f"invalid {key}")
    if "created_address" in obj:
        obj["created_address"] = data(obj["created_address"], 20)
    obj["output"] = data(obj["output"])
    require(isinstance(obj["logs"], list), "invalid logs")
    for log in obj["logs"]:
        shape(log, ("address", "data", "topics"))
        log["address"] = data(log["address"], 20)
        log["data"] = data(log["data"])
        require(isinstance(log["topics"], list) and len(log["topics"]) <= 4, "invalid topics")
        log["topics"] = [data(topic, 32) for topic in log["topics"]]

    steps = obj["struct_logs"]
    require(isinstance(steps, list), "expected a struct_logs array")
    total = obj["total_steps"]
    require(len(steps) <= total, "struct_logs contains more rows than total_steps")
    if obj["truncated"] is True:
        if len(steps) < total:
            raise ValueError(f"only {len(steps)} of {total} recorded steps shown. "
                             f"Capture again with --max-steps {total} and check truncated is false")
        raise ValueError("trace reached the capture limit. Use a shorter run or increase the tracer's "
                         "capture limit. --max-steps only changes the display limit")
    require(obj["truncated"] is False, "expected a boolean truncated flag")
    require(len(steps) == total, f"total_steps is {total} but struct_logs has {len(steps)} rows")
    for index, step in enumerate(steps):
        try:
            shape(step, STEP)
            # The top frame is active in addition to up to 1024 nested calls.
            number(step["depth"], "depth", 1, 1025)
            for field in ("pc", "gas", "gas_cost"):
                number(step[field], field)
            require(isinstance(step["op"], str) and re.fullmatch(r"[A-Z][A-Z0-9_]{0,63}", step["op"]),
                    "invalid opcode name")
            require(isinstance(step["stack"], list) and len(step["stack"]) <= 1024, "invalid stack")
            step["stack"] = [word(value) for value in step["stack"]]
        except ValueError as exc:
            raise ValueError(f"struct_logs[{index}]: {exc}") from exc
    return obj


def state(accounts):
    """Flatten selected observations. Absent keys are never interpreted as zero."""
    require(isinstance(accounts, dict) and accounts, "expected post-state accounts")
    observations = {}
    addresses = set()
    for key, account in accounts.items():
        address = data(key, 20)
        require(address not in addresses, "duplicate address")
        addresses.add(address)
        shape(account, (), ("balance", "nonce", "code", "storage"))
        require(account, "empty account observation")
        for field, value in account.items():
            path = f"{address}.{field}"
            if field == "storage":
                require(isinstance(value, dict) and value, "expected observed storage slots")
                for slot, stored in value.items():
                    name = f"{path}[{word(slot)}]"
                    require(name not in observations, "duplicate storage slot")
                    observations[name] = word(stored)
            else:
                observations[path] = data(value) if field == "code" else word(value, 16 if field == "nonce" else 64)
    return observations


def read(path, validate, limit):
    try:
        with path.open("rb") as stream:
            raw = stream.read(limit + 1)
        if len(raw) > limit:
            hint = f"raise --max-bytes up to {MAX_LIMIT}" if limit < MAX_LIMIT else "use a smaller capture"
            raise ValueError(f"file exceeds {limit} bytes. Please {hint}")
        return validate(json.loads(raw.decode("utf-8"), object_pairs_hook=unique))
    except json.JSONDecodeError as exc:
        hint = "Save the trace with --tracer struct --json" if validate is trace else "Supply a JSON account map"
        raise ValueError(f"{path}: {exc}. {hint}") from exc
    except (ValueError, OSError, RecursionError) as exc:
        raise ValueError(f"{path}: {exc}") from exc


def first_instruction(left, right):
    """At index i all earlier rows exist on both sides and compare equal."""
    def context(step):
        if step is None:
            return None
        return {key: step[key] for key in STEP[:-1]}

    for index in range(max(len(left), len(right))):
        a = left[index] if index < len(left) else None
        b = right[index] if index < len(right) else None
        if a == b:
            continue
        result = dict(index=index, left=context(a), right=context(b))
        if a is None or b is None:
            return dict(result, field="end")
        field = next(key for key in STEP if a[key] != b[key])
        if field == "stack":
            for i in range(max(len(a[field]), len(b[field]))):
                x, y = (step[field][i] if i < len(step[field]) else None for step in (a, b))
                if x != y:
                    return dict(result, field=f"stack[{i}]", values=[x, y])
        return dict(result, field=field)
    return None


def changes(left, right, keys):
    return {key: [left.get(key), right.get(key)] for key in keys if left.get(key) != right.get(key)}


def compare(args, left, right):
    state_diff = None
    if args.state:
        a, b = (read(path, state, args.max_bytes) for path in args.state)
        if a.keys() != b.keys():
            missing = min(a.keys() ^ b.keys())
            path = args.state[0] if missing not in a else args.state[1]
            raise ValueError(f"{path}: missing {missing}. Supply the same fields and slots on both sides")
        for path in sorted(a):
            if a[path] != b[path]:
                state_diff = dict(path=path, left=a[path], right=b[path])
                break
    step = first_instruction(left["struct_logs"], right["struct_logs"])
    context = changes(left, right, ("chain", "hardfork"))
    outcome = changes(left, right, RESULT + OPTIONAL)
    status = "different" if step or state_diff or context or outcome else "match"
    return dict(status=status, context=context, instruction=step, outcome=outcome,
                steps=[left["total_steps"], right["total_steps"]],
                state_compared=bool(args.state), state=state_diff)


def first_index(left, right):
    return next((i for i, (x, y) in enumerate(zip(left, right)) if x != y), min(len(left), len(right)))


def byte_difference(path, left, right):
    # Inputs are normalized hex strings with a two-character 0x prefix.
    offset = (first_index(left, right) - 2) // 2
    start = 2 + 2 * offset

    def at(value):
        return "0x" + value[start:start + 2] if start < len(value) else "absent"

    return f"{path} differs at byte {offset} (left={at(left)} right={at(right)})"


def log_difference(left, right):
    index = first_index(left, right)
    path = f"logs[{index}]"
    if index == min(len(left), len(right)):
        return f"{path} missing on the {'left' if index == len(left) else 'right'}"
    a, b = left[index], right[index]
    if a["address"] != b["address"]:
        return f"{path}.address left={a['address']} right={b['address']}"
    if a["topics"] != b["topics"]:
        x, y = a["topics"], b["topics"]
        i = first_index(x, y)
        return (f"{path}.topics[{i}] left={x[i] if i < len(x) else 'absent'} "
                f"right={y[i] if i < len(y) else 'absent'}")
    return byte_difference(path + ".data", a["data"], b["data"])


def display(result, traces, left_trace):
    print(result["status"])
    for side, path in zip(("left", "right"), traces):
        print(f"  {side}: {json.dumps(str(path))}")
    print("recorded steps: left={} right={}".format(*result["steps"]))
    for key, (left, right) in result["context"].items():
        print(f"{key}: left={left} right={right}")
    if step := result["instruction"]:
        i = step["index"]
        field = "" if step["field"] == "end" else "." + step["field"]
        print(f"first trace difference at step {i} (struct_logs[{i}]{field})")
        if i:
            print("  previous: {op} pc={pc} depth={depth}".format(**left_trace["struct_logs"][i - 1]))
        for index, side in enumerate(("left", "right")):
            frame = step[side]
            line = "end of trace" if frame is None else (
                "{op} pc={pc} depth={depth} gas={gas} cost={gas_cost}".format(**frame))
            if "values" in step:
                line += f" {step['field']}={step['values'][index] or 'absent'}"
            print(f"  {side}: {line}")
    elif result["steps"][0]:
        print("recorded instructions match")
    else:
        print("no recorded instructions")
    if not result["outcome"]:
        status = "success" if left_trace["success"] else "revert"
        if "halt_reason" in left_trace:
            status = "error" if "error" in left_trace else "halt"
        print(f"outcome matches ({status}, {left_trace['gas_used']} gas used)")
    for key, (left, right) in result["outcome"].items():
        if key == "logs":
            print(log_difference(left, right))
        elif key == "output":
            print(byte_difference(key, left, right))
        else:
            print(f"{key}: left={json.dumps(left)} right={json.dumps(right)}")
    if diff := result["state"]:
        if diff["path"].endswith(".code"):
            print("first state difference:", byte_difference(**diff))
        else:
            print("first state difference: {path} left={left} right={right}".format(**diff))
    elif result["state_compared"]:
        print("observed state matches")
    else:
        print("state not compared")


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, allow_abbrev=False,
        epilog="Capture both runs with guillotine trace --tracer struct --stack-items 1024 --json. "
               "Exit codes are 0 for a match, 1 for a difference and 2 for invalid input.")
    parser.add_argument("traces", nargs=2, type=Path, metavar="TRACE", help="left and right trace files, in order")
    parser.add_argument("--state", nargs=2, type=Path, metavar=("LEFT", "RIGHT"),
                        help="compare the same account and storage observations on each side")
    parser.add_argument("--json", action="store_true", help="print a machine-readable report")
    parser.add_argument("--max-bytes", type=int, default=DEFAULT_LIMIT,
                        help="per-file byte limit (default 8 MiB, maximum 256 MiB)")
    args = parser.parse_args()
    if not 1 <= args.max_bytes <= MAX_LIMIT:
        parser.error(f"--max-bytes must be between 1 and {MAX_LIMIT}")
    try:
        left, right = (read(path, trace, args.max_bytes) for path in args.traces)
        result = compare(args, left, right)
    except ValueError as exc:
        print(f"invalid input: {exc}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(result, sort_keys=True))
    else:
        display(result, args.traces, left)
    return int(result["status"] == "different")


if __name__ == "__main__":
    sys.exit(main())
