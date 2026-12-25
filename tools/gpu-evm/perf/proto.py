"""Programs for perf/proto.metal: assembler, predecoder, a small reference EVM and the run plans.

usage: python3 tools/gpu-evm/perf/proto.py OUTPUT_DIRECTORY
"""
import random
import struct
import sys

OPS = {
    "STOP": (0x00, 0, 0, 0), "ADD": (0x01, 3, 2, 1), "MUL": (0x02, 5, 2, 1), "SUB": (0x03, 3, 2, 1),
    "LT": (0x10, 3, 2, 1), "GT": (0x11, 3, 2, 1), "EQ": (0x14, 3, 2, 1), "ISZERO": (0x15, 3, 1, 1),
    "AND": (0x16, 3, 2, 1), "OR": (0x17, 3, 2, 1), "XOR": (0x18, 3, 2, 1), "NOT": (0x19, 3, 1, 1),
    "SHL": (0x1B, 3, 2, 1), "SHR": (0x1C, 3, 2, 1), "CALLDATALOAD": (0x35, 3, 1, 1), "CALLDATASIZE": (0x36, 2, 0, 1),
    "POP": (0x50, 2, 1, 0), "MLOAD": (0x51, 3, 1, 1), "MSTORE": (0x52, 3, 2, 0), "JUMP": (0x56, 8, 1, 0),
    "JUMPI": (0x57, 10, 2, 0), "JUMPDEST": (0x5B, 1, 0, 0),
}
BY_CODE = {v[0]: (k,) + v[1:] for k, v in OPS.items()}
MASK = (1 << 256) - 1

LOOP = """
PUSH1 0x80 PUSH1 0x40 MSTORE PUSH1 0 PUSH1 0
:loop JUMPDEST PUSH1 100 DUP2 LT ISZERO PUSH2 @end JUMPI
DUP1 PUSH1 5 SHL PUSH1 0xe0 AND CALLDATALOAD
PUSH1 0x40 MLOAD DUP2 DUP2 MSTORE MLOAD ADD
{body}
PUSH20 0xffffffffffffffffffffffffffffffffffffffff AND
DUP3 ADD SWAP2 POP PUSH1 1 ADD PUSH2 @loop JUMP
:end JUMPDEST POP STOP
"""
BRANCH = """
DUP1 PUSH1 2 AND PUSH2 @odd JUMPI PUSH1 3 ADD PUSH2 @join JUMP
:odd JUMPDEST PUSH1 7 MUL DUP1 PUSH1 4 SHR XOR DUP1 PUSH1 9 SHL ADD PUSH1 0x11 OR DUP1 NOT PUSH1 8 SHR ADD
:join JUMPDEST
"""


def assemble(text):
    code, labels, fixes = bytearray(), {}, []
    words = iter(text.split())
    for w in words:
        if w.startswith(":"):
            labels[w[1:]] = len(code)
        elif w.startswith("PUSH"):
            n, arg = int(w[4:]), next(words)
            code.append(0x5F + n)
            if arg.startswith("@"):
                fixes.append((len(code), n, arg[1:]))
                arg = "0"
            code += int(arg, 0).to_bytes(n, "big")
        elif w.startswith("DUP"):
            code.append(0x7F + int(w[3:]))
        elif w.startswith("SWAP"):
            code.append(0x8F + int(w[4:]))
        else:
            code.append(OPS[w][0])
    for at, n, label in fixes:
        code[at:at + n] = labels[label].to_bytes(n, "big")
    return bytes(code)


def instructions(code):
    pc = 0
    while pc < len(code):
        op = code[pc]
        n = op - 0x5F if 0x5F <= op <= 0x7F else 0
        yield pc, op, n, int.from_bytes(code[pc + 1:pc + 1 + n], "big")
        pc += 1 + n


def effect(op):
    """Gas, entries needed, change of the stack size."""
    if 0x5F <= op <= 0x7F:
        return (2 if op == 0x5F else 3), 0, 1
    if 0x80 <= op <= 0x8F:
        return 3, op - 0x7F, 1
    if 0x90 <= op <= 0x9F:
        return 3, op - 0x8E, 0
    _, gas, need, out = BY_CODE[op]
    return gas, need, out - need


def predecode(code):
    """Blocks with one gas and stack check, immediates in the word, static jumps resolved."""
    items, stream, pool, starts, fixes = list(instructions(code)), [], [], {}, []
    head = None
    i = 0
    while i < len(items):
        pc, op, _, value = items[i]
        if head is None or op == 0x5B:
            head = len(stream)
            stream.append([0xF0, 0])
            gas = need = size = high = 0
            starts[pc] = head
        parts = [op]
        nxt = items[i + 1][1] if i + 1 < len(items) else None
        if 0x5F <= op <= 0x7F and nxt in (0x56, 0x57):
            parts.append(nxt)
            fixes.append((len(stream), value))
            stream.append([0xF3 if nxt == 0x56 else 0xF4, 0])
        elif 0x5F <= op <= 0x7F and value < 1 << 32:
            stream.append([0xF1, value])
        elif 0x5F <= op <= 0x7F:
            stream.append([0xF2, len(pool)])
            pool.append(value)
        elif 0x80 <= op <= 0x9F:
            stream.append([(op & 0xF0) | ((op & 15) + 1) << 8, 0])
        elif op != 0x5B:
            stream.append([op, 0])
        for part in parts:
            g, n, delta = effect(part)
            gas, need, size = gas + g, max(need, n - size), size + delta
            high = max(high, size)
        stream[head] = [0xF0 | gas << 8, need | max(high, 0) << 16]
        if parts[-1] in (0x00, 0x56, 0x57):
            head = None
        i += len(parts)
    for at, target in fixes:
        stream[at][1] = starts[target]
    return stream, pool, starts


def run(code, calldata):
    """The reference: top of the stack, gas left and steps when STOP is reached."""
    stack, memory, gas, pc, steps, words = [], bytearray(1024), 1000000, 0, 0, 0
    jumpdests = {pc for pc, op, _, _ in instructions(code) if op == 0x5B}
    while True:
        op = code[pc]
        gas -= effect(op)[0]
        steps += 1
        pc += 1
        if 0x5F <= op <= 0x7F:
            n = op - 0x5F
            stack.append(int.from_bytes(code[pc:pc + n], "big"))
            pc += n
        elif 0x80 <= op <= 0x8F:
            stack.append(stack[-(op - 0x7F)])
        elif 0x90 <= op <= 0x9F:
            n = op - 0x8E
            stack[-1], stack[-n] = stack[-n], stack[-1]
        elif op in (0x56, 0x57):
            target = stack.pop()
            if op == 0x56 or stack.pop():
                assert target in jumpdests
                pc = target
        elif op == 0x00:
            return stack[-1], gas, steps
        elif op == 0x50:
            stack.pop()
        elif op in (0x51, 0x52):
            at = stack.pop()
            need = (at + 63) // 32
            if need > words:
                gas -= 3 * (need - words) + need * need // 512 - words * words // 512
                words = need
            if op == 0x51:
                stack.append(int.from_bytes(memory[at:at + 32], "big"))
            else:
                memory[at:at + 32] = stack.pop().to_bytes(32, "big")
        elif op == 0x35:
            at = stack.pop()
            stack.append(int.from_bytes((calldata + bytes(32))[at:at + 32], "big") if at < 256 else 0)
        elif op == 0x36:
            stack.append(256)
        elif op == 0x15:
            stack.append(int(stack.pop() == 0))
        elif op == 0x19:
            stack.append(stack.pop() ^ MASK)
        elif op != 0x5B:
            a, b = stack.pop(), stack.pop()
            stack.append({0x01: a + b, 0x02: a * b, 0x03: a - b, 0x10: a < b, 0x11: a > b, 0x14: a == b, 0x16: a & b,
                          0x17: a | b, 0x18: a ^ b, 0x1B: b << a if a < 256 else 0, 0x1C: b >> a if a < 256 else 0,
                          }[op] * 1 & MASK)


def words(value):
    return [value >> (32 * k) & 0xFFFFFFFF for k in range(8)]


def main(out):
    rng = random.Random(20261224)
    calldata = [rng.randbytes(256) for _ in range(4096)]
    open(f"{out}/proto-calldata.bin", "wb").write(b"".join(calldata))
    plans = {"check": [], "speed": []}
    common = "* kernel=proto tg=32 p0=1 b6=512M b5=512M b7=1M f7=file:%s/proto-calldata.bin" % out
    for name, body in (("loop", ""), ("branch", BRANCH)):
        code = assemble(LOOP.format(body=body))
        stream, pool, starts = predecode(code)
        base = f"{out}/proto-{name}"
        open(base + ".code", "wb").write(code + bytes(2048 - len(code)))
        bitmap = [0] * 64
        for pc, op, _, _ in instructions(code):
            if op == 0x5B:
                bitmap[pc >> 5] |= 1 << (pc & 31)
        open(base + ".dest", "wb").write(struct.pack("<64I", *bitmap))
        open(base + ".stream", "wb").write(b"".join(struct.pack("<2I", *w) for w in stream + [[0, 0]] * 8))
        table = [w for v in pool for w in words(v)]
        table += [0] * (8192 - len(table)) + [starts.get(pc, 0) for pc in range(1024)]
        open(base + ".pool", "wb").write(struct.pack("<%dI" % len(table), *table))
        check, steps, seen = 0, 0, []
        for lane in range(32):
            top, gas, n = run(code, calldata[lane])
            limbs = words(top)
            limbs[1] ^= gas
            limbs[2] ^= 1
            check += sum(limbs[:7])
            seen.append(n)
        steps = sum(seen) / 32
        print(f"{name}: {len(code)} bytes, {steps:.0f} steps per lane, {len(stream)} stream words, checksum {check:x}")
        files = (f"b1=2K f1=file:{base}.code b2=256 f2=file:{base}.dest b3=4K f3=file:{base}.stream "
                 f"b4=36K f4=file:{base}.pool")
        for design in (0, 1, 2):
            for sync in (0, 1, 2):
                label = f"{name}/design{design}/sync{sync}"
                macros = f"-DDESIGN={design} -DSYNC={sync}"
                plans["check"].append(f"label={label} {macros} {files} threads=32 b0=8M sum=256 reps=1")
                late = (1, 4, 32) if name == "loop" else (1,)
                for p2 in late:
                    plans["speed"].append(f"label={label}/late{p2} {macros} {files} b0=8M threads=10240 p0=8 p2={p2} "
                                          f"ops={steps * 8:.0f} reps=5")
    for kind, rows in plans.items():
        open(f"{out}/proto-{kind}.plan", "w").write(common + "\n" + "\n".join(rows) + "\n")


if __name__ == "__main__":
    main(sys.argv[1])
