"""CREATE/CREATE2 model checks for the default Cancun configuration."""

import re

from prove_paths import required
from prove_words import prove, source

MAX = (1 << 64) - 1


def overhead(handler, evm):
    cfg = source("evm_config.zig")
    limit = int(re.search(r"max_initcode_size: u32 = (\d+),", cfg)[1])
    runtime = int(re.search(r"max_bytecode_size: u32 = (\d+),", cfg)[1])
    required(handler, "if (init_code_len > FrameType.config.max_initcode_size)")
    required(evm, "if (result.output.len > max_code_size)")
    prove("CREATE size limits", f"(and (= (<= x {limit}) (<= x 49152)) (= (<= y {runtime}) (<= y 24576)))",
          "(and (<= 0 x) (<= 0 y))", integer=True)
    required(handler, "const words: u64 = (init_code_len + 31) / 32;")
    required(handler, "if (is_create2) overhead +|= words *| GasConstants.Keccak256WordGas;")
    required(evm, "const hash_cost = init_words_c2 * GasConstants.Keccak256WordGas;")
    # x initcode length, y available gas. Compare the two word charges
    # against full 32-byte chunks plus one when a remainder exists.
    domain = f"(and (<= 0 x) (<= x {limit}) (<= 0 y) (<= y {MAX}))"
    for kind, factor in (("CREATE", 2), ("CREATE2", 8)):
        extra = "0" if kind == "CREATE" else "(* 6 words)"
        prove(kind + " charge and admission", f"""
            (let ((words (div (+ x 31) 32))
                  (chunks (+ (div x 32) (ite (= (mod x 32) 0) 0 1))))
              (let ((cost (+ 32000 (* 2 words) {extra})))
                (and (= cost (+ 32000 (* {factor} chunks))) (<= cost {MAX})
                     (= (< y cost) (< (- y 32000) (* {factor} chunks))))))""", domain, integer=True)
    prove("CREATE2 flooring hash cost", "(= (div (* 6 x) 32) (* 6 (div (+ x 31) 32)))",
          domain, negative=True, integer=True)
    required(evm, "if (result.gas_left >= deposit_cost) { result.gas_left -= deposit_cost;")
    prove("runtime deposit fits and conserves gas", f"""
        (let ((cost (* 200 x)))
          (and (<= cost {MAX}) (= (>= y cost) (>= (div y 200) x))
               (=> (>= y cost) (and (<= 0 (- y cost)) (= (+ cost (- y cost)) y)))))""",
          f"(and (<= 0 x) (<= x {runtime}) (<= 0 y) (<= y {MAX}))", integer=True)


def outcomes(handler, evm):
    required(evm, "if (account.nonce == std.math.maxInt(u64)) return null;")
    required(evm, "const creation_nonce = account.nonce; account.nonce += 1;")
    required(evm, "const creation_nonce = if (is_transaction) creator.nonce - 1 else creator.nonce;")
    required(evm, "if (account.nonce == 0) return error.TransactionNonceNotIncremented; return account.nonce - 1;")
    # x is the nonce before admission. The transaction path has already
    # incremented it once, the opcode path increments in beginCreate.
    prove("same address nonce and one increment", f"""
        (let ((tx_before_create (+ x 1)) (op_before_create x))
          (and (= (- tx_before_create 1) op_before_create)
               (= tx_before_create (+ op_before_create 1)) (<= tx_before_create {MAX})))""",
          f"(and (<= 0 x) (< x {MAX}))", integer=True)
    required(evm, "if (precheck.collides) { self.journal.revert_to_snapshot(snapshot_id);")
    for suffix in ("executeCreate", "executeCreate2"):
        body = evm.split("fn " + suffix + "(", 1)[1].split("self.executeCreateInternal(", 1)[0]
        positions = [body.index(x) for x in ("self.beginCreate(", "self.journal.create_snapshot()",
                                              "self.checkCreateCollision(", "CallResult.failed(retained)")]
        if positions != sorted(positions):
            raise ValueError("review snapshot order")
    # y = sufficient funds and depth, z = enclosing frame commits.
    scope = f"(and (<= 0 x) (<= x {MAX}) (<= 0 y) (<= y 1) (<= 0 z) (<= z 1))"
    prove("collision preserves admitted nonce until outer rollback", f"""
        (let ((saved (ite (or (= y 0) (= x {MAX})) x (+ x 1))))
          (let ((final (ite (= z 1) saved x)))
            (and (<= final {MAX}) (= (- final x) (ite (and (= (+ y z) 2) (< x {MAX})) 1 0)))))""",
          scope, integer=True)
    prove("snapshot taken before increment", f"(= x (+ x 1))",
          f"(and {scope} (= y 1) (= z 1) (< x {MAX}))", negative=True, integer=True)
    required(handler, "if (result.success and result.created_address != null)")
    required(handler, "self.stack.push_unsafe(address_utils.toWord(WordType, result.created_address.?));")
    prove("20-byte address zero-extends without truncation",
          "(= ((_ zero_extend 96) ((_ extract 159 0) x)) x)",
          f"(bvult x (_ bv{1 << 160} 256))")


if __name__ == "__main__":
    system = source("instructions/handlers_system.zig")
    machine = source("evm.zig")
    overhead(system, machine)
    outcomes(system, machine)
