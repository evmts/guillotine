"""Programs for perf/opbench.zig: `copies` repetitions of a short body with a balanced stack.

usage: python3 tools/gpu-evm/perf/opbench.py > programs.txt
"""
import re

OP = {n: c for c, n in enumerate("STOP ADD MUL SUB DIV SDIV MOD SMOD ADDMOD MULMOD EXP SIGNEXTEND".split())}
OP |= {n: 0x10 + c for c, n in enumerate("LT GT SLT SGT EQ ISZERO AND OR XOR NOT BYTE SHL SHR SAR CLZ".split())}
OP |= {"KECCAK256": 0x20, "ADDRESS": 0x30, "BALANCE": 0x31, "CALLER": 0x33, "CALLVALUE": 0x34, "CALLDATALOAD": 0x35,
       "CALLDATASIZE": 0x36, "CALLDATACOPY": 0x37, "CODECOPY": 0x39, "EXTCODESIZE": 0x3B, "RETURNDATASIZE": 0x3D,
       "TIMESTAMP": 0x42, "SELFBALANCE": 0x47, "POP": 0x50, "MLOAD": 0x51, "MSTORE": 0x52, "MSTORE8": 0x53, "SLOAD": 0x54,
       "SSTORE": 0x55, "JUMP": 0x56, "JUMPI": 0x57, "GAS": 0x5A, "JUMPDEST": 0x5B, "TLOAD": 0x5C, "TSTORE": 0x5D,
       "MCOPY": 0x5E, "PUSH0": 0x5F, "LOG0": 0xA0, "LOG1": 0xA1, "LOG3": 0xA3, "CALL": 0xF1, "RETURN": 0xF3,
       "DELEGATECALL": 0xF4, "STATICCALL": 0xFA, "REVERT": 0xFD}

# Every program starts with 8 stack entries and 512 bytes of memory.
START = "PUSH1 1 PUSH2 480 MSTORE " + "PUSH20 0x1122334455667788990011223344556677889900 " * 8

BODIES = [
    ("empty", 1, ""),
    ("JUMPDEST", 256, "JUMPDEST"),
    ("PUSH1 POP", 256, "PUSH1 7 POP"),
    ("PUSH20 POP", 256, "PUSH20 0x1122334455667788990011223344556677889900 POP"),
    ("PUSH32 POP", 256, "PUSH32 0x1122334455667788990011223344556677889900112233445566778899001122 POP"),
    ("DUP1 POP", 256, "DUP1 POP"),
    ("DUP6 POP", 256, "DUP6 POP"),
    ("SWAP1", 256, "SWAP1"),
    ("SWAP5", 256, "SWAP5"),
    ("DUP2 ADD", 256, "DUP2 ADD"),
    ("DUP2 AND", 256, "DUP2 AND"),
    ("DUP2 LT", 256, "DUP2 LT"),
    ("ISZERO", 256, "ISZERO"),
    ("PUSH1 SHR", 256, "PUSH1 3 SHR"),
    ("DUP2 MUL", 256, "DUP2 MUL"),
    ("DUP2 DIV", 128, "DUP2 DIV"),
    ("PUSH1 DUP3 DIV", 128, "PUSH1 100 DUP3 DIV POP"),
    ("MULMOD", 64, "DUP3 DUP3 DUP3 MULMOD POP"),
    ("EXP 10^18", 32, "PUSH1 18 PUSH1 10 EXP POP"),
    ("CALLER POP", 256, "CALLER POP"),
    ("TIMESTAMP POP", 256, "TIMESTAMP POP"),
    ("PUSH1 CALLDATALOAD POP", 256, "PUSH1 4 CALLDATALOAD POP"),
    ("JUMP", 256, "PUSH2 @a JUMP :a JUMPDEST"),
    ("JUMPI taken", 256, "PUSH1 1 PUSH2 @a JUMPI :a JUMPDEST"),
    ("JUMPI not taken", 256, "PUSH1 0 PUSH2 @a JUMPI :a JUMPDEST"),
    ("MLOAD aligned", 256, "PUSH1 0x40 MLOAD POP"),
    ("MSTORE aligned", 256, "DUP1 PUSH1 0x40 MSTORE"),
    ("MLOAD unaligned", 128, "PUSH1 0x44 MLOAD POP"),
    ("MSTORE unaligned", 128, "DUP1 PUSH1 0x44 MSTORE"),
    ("MSTORE8", 128, "DUP1 PUSH1 0x44 MSTORE8"),
    ("CALLDATACOPY 32", 64, "PUSH1 32 PUSH1 4 PUSH1 0 CALLDATACOPY"),
    ("CALLDATACOPY 256", 64, "PUSH2 256 PUSH1 4 PUSH1 0 CALLDATACOPY"),
    ("MCOPY 32", 64, "PUSH1 32 PUSH1 4 PUSH1 0 MCOPY"),
    ("KECCAK256 64", 64, "PUSH1 64 PUSH1 0 KECCAK256 POP"),
    ("KECCAK256 256", 64, "PUSH2 256 PUSH1 0 KECCAK256 POP"),
    ("SLOAD warm", 64, "PUSH1 5 SLOAD POP"),
    ("SLOAD 8 slots", 8, " ".join("PUSH1 %d SLOAD POP" % i for i in range(8))),
    ("SLOAD 32 slots", 1, " ".join("PUSH1 %d SLOAD POP" % i for i in range(32))),
    ("SSTORE dirty", 32, "PUSH1 5 PUSH1 5 SSTORE PUSH1 6 PUSH1 5 SSTORE"),
    ("SSTORE same", 32, "PUSH1 6 PUSH1 5 SSTORE"),
    ("TLOAD", 64, "PUSH1 5 TLOAD POP"),
    ("TSTORE", 32, "PUSH1 5 PUSH1 5 TSTORE PUSH1 6 PUSH1 5 TSTORE"),
    ("BALANCE self", 64, "ADDRESS BALANCE POP"),
    ("SELFBALANCE", 64, "SELFBALANCE POP"),
    ("EXTCODESIZE", 64, "ADDRESS EXTCODESIZE POP"),
    ("LOG0 empty", 32, "PUSH1 0 PUSH1 0 LOG0"),
    ("LOG3 32", 32, "PUSH1 1 PUSH1 2 PUSH1 3 PUSH1 32 PUSH1 0 LOG3"),
    ("CALL no code", 32, "PUSH0 PUSH0 PUSH0 PUSH0 PUSH0 PUSH20 0x%s GAS CALL POP" % ("58" * 20)),
    ("CALL stop", 32, "PUSH0 PUSH0 PUSH0 PUSH0 PUSH0 PUSH20 0x%s GAS CALL POP" % ("57" * 20)),
    ("STATICCALL stop", 32, "PUSH0 PUSH0 PUSH0 PUSH0 PUSH20 0x%s GAS STATICCALL POP" % ("57" * 20)),
    ("DELEGATECALL stop", 32, "PUSH0 PUSH0 PUSH0 PUSH0 PUSH20 0x%s GAS DELEGATECALL POP" % ("57" * 20)),
    ("STATICCALL identity", 32, "PUSH1 32 PUSH0 PUSH1 32 PUSH0 PUSH1 4 GAS STATICCALL POP"),
    ("RETURN 32", 1, "PUSH1 32 PUSH0 RETURN"),
]


def assemble(words, code):
    labels, fixes = {}, []
    words = iter(words)
    for w in words:
        if w.startswith(":"):
            labels[w[1:]] = len(code)
        elif re.fullmatch(r"PUSH[1-9]\d*", w):
            n, arg = int(w[4:]), next(words)
            code.append(0x5F + n)
            if arg.startswith("@"):
                fixes.append((len(code), n, arg[1:]))
                arg = "0"
            code += int(arg, 0).to_bytes(n, "big")
        elif re.fullmatch(r"DUP\d+", w):
            code.append(0x7F + int(w[3:]))
        elif re.fullmatch(r"SWAP\d+", w):
            code.append(0x8F + int(w[4:]))
        else:
            code.append(OP[w])
    for at, n, label in fixes:
        code[at:at + n] = labels[label].to_bytes(n, "big")


def main():
    for name, copies, body in BODIES:
        code = bytearray()
        assemble(START.split(), code)
        for _ in range(copies):
            assemble(body.split(), code)
        code.append(0x00)
        print(name.replace(" ", "_"), max(copies, 1), code.hex())


if __name__ == "__main__":
    main()
