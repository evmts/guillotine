// Directed whole-transaction cases: every rule at its edge, in every compared fork.
// usage: node chain.mjs <out file>
import { writeFileSync } from "node:fs"
import { secp256k1 } from "@noble/curves/secp256k1.js"
import { keccak_256 } from "@noble/hashes/sha3.js"

const h = (n) => n.toString(16)
const lines = []
const A = "7e5f4552091a69125d5dfcb7b8c2659029395bdf" // sender
const RICH = 10n ** 20n
const MAX = (1n << 256n) - 1n
const MAX64 = (1n << 64n) - 1n
const FORKS = [0, 1, 3, 4, 5, 8, 10, 11, 15, 16, 17, 18, 19, 20]
const C1_FIRST = "e0b7449f26b95a39b953d1221d1bd325e6d9cf21" // the first account c1 creates
const RET = "5f5260205ff3"
let fork = 0

// One world: accounts, then transactions.
function world(accounts, body, { base = fork >= 11 ? 7n : 0n, blobFee = 1n, limit = 30000000n, chain = 1 } = {}) {
  lines.push("reset", `fork ${h(fork)}`, `chain ${h(chain)}`, `block 64 3e8 0 5 cb ${h(limit)} ${h(base)} ${h(blobFee)} 0`)
  if (!accounts.some((a) => a.startsWith(A))) lines.push(`acct ${A} ${h(RICH)} 0 -`)
  for (const a of accounts) lines.push(a.startsWith("slot") ? a : `acct ${a}`)
  lines.push(...body, "state", "root")
}
const tx = (o = {}) => {
  const { type = 0, from = A, to = "c1", nonce = "-", gas = 100000n, price = 10n, tip = "-", value = 0n, cap = "-", input = "-" } = o
  const n = (v) => (typeof v === "string" ? v : h(v))
  return `txn ${h(type)} ${from} ${to} ${n(nonce)} ${h(gas)} ${n(price)} ${n(tip)} ${h(value)} ${n(cap)} ${input}`
}
const NOBODY = "2b5ad5c4795c026514f8317c7a215e218dccd6cf"
const AUTH = "auth 1 c1 0 0 1 1"
const BLOB = "blob 01" + "00".repeat(31)

// An authorization by the published test key 2, who is NOBODY, for chain 1.
function signed(target, nonce, parityShift = 0) {
  const rlp = (n) => (n === 0 ? "80" : h(n).padStart(2, "0"))
  const body = "0194" + target.padStart(40, "0") + rlp(nonce)
  const key = new Uint8Array(32)
  key[31] = 2
  const s = Buffer.from(secp256k1.sign(keccak_256(Buffer.from("05" + h(0xc0 + body.length / 2) + body, "hex")), key, { prehash: false, format: "recovered" })).toString("hex")
  const short = (x) => x.replace(/^0+/, "")
  return `auth 1 ${target} ${h(nonce)} ${h(parseInt(s.slice(0, 2), 16) + parityShift)} ${short(s.slice(2, 66))} ${short(s.slice(66))}`
}

for (fork of FORKS) {
  // intrinsic gas and the EIP-7623 floor, one below and exactly
  for (const input of ["-", "00".repeat(100), "ff".repeat(100), "00ff".repeat(50)]) {
    for (let gas = 20999n; gas < 21002n; gas++) world([], [tx({ gas: gas + (input === "-" ? 0n : 0n), input })])
    const bytes = input === "-" ? [] : [...Buffer.from(input, "hex")]
    const zeros = bytes.filter((b) => b === 0).length
    for (const per of [4, 17]) {
      const tokens = BigInt(zeros + (bytes.length - zeros) * per)
      for (const rate of [4n, 10n]) for (const d of [-1n, 0n, 1n]) world([], [tx({ gas: 21000n + rate * tokens + d, input })])
      for (const words of [0n, 2n * BigInt(Math.ceil(bytes.length / 32))]) for (const d of [-1n, 0n]) world([], [tx({ to: "-", gas: 53000n + 4n * tokens + words + d, input })])
    }
  }
  // the block's gas limit and the EIP-7825 cap
  for (const gas of [16777215n, 16777216n, 16777217n, 30000000n, 30000001n, 1n << 50n, (1n << 50n) + 1n, MAX64]) world([], [tx({ gas, price: 7n })])
  world([], [tx({ gas: 50001n })], { limit: 50000n })
  world([], [tx({ gas: 50000n })], { limit: 50000n })
  // funds: exactly enough and one wei less, products and sums past 2^256
  for (const d of [-1n, 0n]) {
    world([`${A} ${h(100000n * 10n + 5n + d)} 0 -`], [tx({ value: 5n })])
    if (fork >= 11) world([`${A} ${h(100000n * 20n + 5n + d)} 0 -`], [tx({ type: 2, price: 20n, tip: 1n, value: 5n })])
    if (fork >= 16) world([`${A} ${h(100000n * 20n + 131072n * 9n + 5n + d)} 0 -`], [BLOB, tx({ type: 3, price: 20n, tip: 1n, value: 5n, cap: 9n })])
  }
  for (const price of [MAX, 1n << 200n, 1n << 239n, 1n << 240n, MAX / 100000n, MAX / 100000n + 1n]) {
    world([`${A} ${h(MAX)} 0 -`], [tx({ price })])
    world([`${A} ${h(MAX)} 0 -`], [tx({ price, value: MAX - price })])
    if (fork >= 11) world([`${A} ${h(MAX)} 0 -`], [tx({ type: 2, price, tip: price })])
    if (fork >= 16) world([`${A} ${h(MAX)} 0 -`], [BLOB, tx({ type: 3, price: 20n, tip: 1n, cap: price })])
  }
  world([`${A} ${h(MAX)} 0 -`], [tx({ value: MAX })])
  // the recipient or the fee recipient would pass 2^256
  world([`c1 ${h(MAX)} 1 -`], [tx({ value: 1n })])
  world([`c2 ${h(MAX)} 1 00`, "c1 5 1 600060006000600060016" + "0c25af160005260206000f3"], [tx()])
  world([`c2 ${h(MAX)} 1 -`, "c1 5 1 60c2ff"], [tx(), tx()])
  world([`4 ${h(MAX)} 1 -`, "c1 5 1 6000600060006000600160045af160005260206000f3"], [tx()])
  world([`cb ${h(MAX)} 1 -`], [tx()])
  world([`f2e246bb76df876cef8b38ae84130f4f55de395b ${h(MAX)} 0 -`], [tx({ to: "-", value: 1n }), tx({ to: "-" })])
  // c1 (nonce 1) creates over an account with a storage slot, then with one cleared
  world(["c1 5 1 600060006000f060005260206000f3"], [tx(), tx()])
  for (const v of [0, 1]) world(["c1 5 1 600060006000f060005260206000f3", `slot ${C1_FIRST} 7 ${v}`], [tx(), tx()])
  // prices around the base fee
  for (const price of [6n, 7n, 8n]) {
    world([], [tx({ price })])
    for (const tip of [0n, 1n, price, price + 1n]) world([], [tx({ type: 2, price, tip })])
  }
  if (fork >= 11) world([`${A} ${h(MAX)} 0 -`], [tx({ type: 2, price: MAX / 100000n, tip: MAX / 100000n })], { base: 5n })
  // nonces, their limit, senders that do not exist or hold code
  for (const nonce of [0n, 1n, 2n, MAX64]) world([`${A} ${h(RICH)} 1 -`], [tx({ nonce })])
  for (const nonce of [MAX64 - 1n, MAX64]) for (const to of ["c1", "-"]) world([`${A} ${h(RICH)} ${h(nonce)} -`], [tx({ to })])
  world([], [tx({ from: NOBODY })])
  world([], [tx({ from: NOBODY, price: 0n })], { base: 0n })
  for (const code of ["00", "ef01", "ef0100" + "00".repeat(19) + "c1", "ef0101" + "00".repeat(19) + "c1", "ef0100" + "00".repeat(20) + "c1"]) world([`${A} ${h(RICH)} 0 ${code}`], [tx()])
  // every type with every field it may lack or not carry
  for (const type of [0, 1, 2, 3, 4, 5, 6, 127]) {
    for (const tip of ["-", 1n]) {
      world([], [tx({ type, tip })])
      world([], [tx({ type, tip, to: "-", input: "00" })])
      world([], ["access c2 1", tx({ type, tip })])
      world([], [AUTH, tx({ type, tip })])
      world([], [BLOB, tx({ type, tip })])
      world([], [BLOB, tx({ type, tip, cap: 5n })])
      world([], [tx({ type, tip, cap: 5n })])
      world([], [BLOB, AUTH, tx({ type, tip, cap: 5n })])
    }
  }
  // blobs: number, version, fee cap
  if (fork >= 16) {
    for (const n of [0, 1, 2, 6, 7, 9, 10]) world([], ["blob" + (" 01" + "00".repeat(31)).repeat(n), tx({ type: 3, tip: 1n, cap: 5n })])
    world([], ["blob 02" + "00".repeat(31), tx({ type: 3, tip: 1n, cap: 5n })])
    world([], [BLOB + " " + "00".repeat(32), tx({ type: 3, tip: 1n, cap: 5n })])
    for (const cap of [4n, 5n, 6n]) world([`c1 0 1 5f49${RET}`], [BLOB, tx({ type: 3, tip: 1n, cap })], { blobFee: 5n })
  }
  // what the access list, the target and the fee recipient have warm
  if (fork >= 10) {
    for (const who of ["c1", "c2", "cb", "c4", "5", "100", "11", "12"]) {
      world([`c1 0 1 5a60${who.padStart(2, "0").slice(-2)}31505a90035f5260205ff3`.replaceAll("5f", "6000")], ["access c2 1", "access c4", tx({ type: 1 })])
    }
    world(["c1 0 1 600154600254600354", "slot c1 1 5"], ["access c1 1 2", tx({ type: 1 })])
    world(["c1 0 1 600154600254600354"], ["access c1 1 1", "access c1 1", tx({ type: 1 })])
  }
  // creations: collisions, deployed code limits, the price of the code, init code limits
  const made = "f2e246bb76df876cef8b38ae84130f4f55de395b" // A with nonce 0
  for (const taken of [`${made} 5 0 -`, `${made} 0 1 -`, `${made} 0 0 00`]) world([taken], [tx({ to: "-", input: "60016000f3", value: 3n })])
  world([`${made} 0 0 -`, ], [`slot ${made} 1 1`, tx({ to: "-", input: "60016000f3" })])
  for (const size of ["6000", "6001"]) world([], [tx({ to: "-", gas: 6000000n, input: `61${size}6000f3` })])
  for (const first of ["ef", "ee"]) world([], [tx({ to: "-", input: `60${first}60005360016000f3` })])
  for (let gas = 53000n; gas < 54000n; gas += 97n) world([], [tx({ to: "-", gas: gas + 100n, input: "60026000f3" })])
  for (const n of [49151, 49152, 49153]) world([], [tx({ to: "-", gas: 5000000n, input: "00".repeat(n) })])
  world([], [tx({ to: "-", input: "60016000fd", value: 9n }), tx({ to: "-", input: "fe", value: 9n }), tx({ to: "-", value: 9n })])
  // refunds and their cap, selfdestructs, logs of failed and successful messages
  world(["c1 0 1 " + "6000600055" + "6000600155" + "6000600255", "slot c1 0 1", "slot c1 1 1", "slot c1 2 1"], [tx(), tx()])
  world(["c1 0 1 " + Array.from({ length: 30 }, (_, i) => `600060${h(i).padStart(2, "0")}55`).join(""), ...[]], [...Array.from({ length: 30 }, (_, i) => `slot c1 ${h(i)} 1`), tx({ gas: 1000000n }), tx({ gas: 1000000n, input: "ff".repeat(900) })])
  world(["c1 9 1 60c2ff"], [tx({ value: 1n }), tx({ value: 1n })])
  world(["c1 9 1 30ff"], [tx({ value: 1n }), tx({ value: 1n })])
  world([], [tx({ to: "-", input: "30ff", value: 7n }), tx({ to: "-", input: "60c2ff", value: 7n }), tx({ to: "-", input: "60c1ff", value: 7n })])
  for (const end of ["00", "fd", "fe"]) world(["c1 0 1 " + "60aa60bb60206000a2" + (end === "fd" ? "60006000fd" : end)], [tx()])
  // transient storage and refunds do not cross transactions
  world(["c1 0 1 " + (fork >= 16 ? "60015c60005560016001" + "5d" : "600160005500")], [tx(), tx()])
  // empty accounts disappear, the fee recipient included
  world(["c2 0 0 -"], [tx({ to: "c2" }), tx({ to: "c4", price: fork >= 11 ? 7n : 0n })])
  world([`${A} ${h(RICH)} 0 -`], [tx({ to: A, value: 5n }), tx({ to: "cb", value: 5n })])
  // precompiles and delegations to them as targets
  for (const to of ["1", "2", "3", "4", "5", "6", "9", "a", "b", "100"]) world([], [tx({ to, input: "aabb", value: 1n }), tx({ to })])
  world(["c1 5 0 ef0100" + "00".repeat(19) + "04", "c2 5 0 ef0100" + "00".repeat(19) + "c3", "c3 5 0 ef0100" + "00".repeat(19) + "c4", "c4 0 1 306000523360205260406000f3"],
    [tx({ input: "aa" }), tx({ to: "c2" }), tx({ to: "c3" })])
  // a delegation to a precompile runs no code, even when that address holds some
  world(["c1 5 1 ef0100" + "00".repeat(19) + "04", "4 0 1 60aa60005260206000f3", "c2 5 1 6020600060006000600060c161fffff160005160005260206000f3"], [tx(), tx({ to: "c2" })])
  // authorities: warm afterwards, with code of their own, with a nonce, with odd parities
  if (fork >= 17) {
    const ask = `c1 0 1 5a73${NOBODY}31505a900360005260206000f3`
    const fields = { type: 4, tip: 1n, gas: 300000n }
    for (const who of ["0 0 -", "5 0 -", "5 1 -", "5 0 00", "5 0 ef0100" + "00".repeat(19) + "c2", "5 0 ef0100" + "00".repeat(20)]) {
      for (const nonce of [0, 1]) world([`${NOBODY} ${who}`, ask], [signed("c2", nonce), tx(fields), signed("0", nonce + 1), tx(fields)])
    }
    // an authority that a call without value touched earlier in the block
    world([ask, `c3 0 1 6000600060006000600073${NOBODY}5af100`], [tx({ to: NOBODY }), tx({ to: "c3" }), signed("c2", 0), tx(fields)])
    for (const shift of [2, 27, 255, 256, 65536]) world([ask], [signed("c2", 0, shift), tx(fields)])
    world([ask], [signed("c1", 0), signed("c2", 1), signed("4", 2), tx({ ...fields, to: NOBODY, input: "aabb" })])
  }
  // a fork change in one world
  world(["c1 0 1 5a600531505a900360005500"], [tx(), "system c1 -", `fork ${h(fork === 18 ? 17 : 18)}`, "system c1 -", tx({ gas: 200000n }), "system c1 -"])
  // accounts that exist though they are empty, which EIP-161 ended: reached by a call, a
  // refused call, a selfdestruct, a creation and the fee; each is priced again after
  const reach = (a) => `6000600060006000600073${a.padStart(40, "0")}5af150`, priced = (a) => `5a${reach(a)}5a900360005500`
  for (const again of ["ee", "c4", "cb", "4"]) {
    world([`c1 5 1 ${reach("ee")}${reach("4")}00`, "c2 5 1 73" + "ee".padStart(40, "0") + "ff", `c3 0 1 ${priced(again)}`],
      [tx({ price: 0n }), tx({ to: "c3", price: 0n }), tx({ to: "c2", price: 0n }), tx({ to: "c3" }), tx({ to: "ee" }), tx({ to: "c3" })], { base: 0n })
    world([`c1 0 1 ${reach("ee")}fe`, `c3 0 1 ${priced(again)}`], [tx({ price: 0n }), tx({ to: "c3", price: 0n }), tx({ to: again, price: 0n }), tx({ to: "c3", price: 0n })], { base: 0n })
  }
  world([], [tx({ to: "-", input: "61010060003960f860006000f000", price: 0n }), tx({ to: "-", input: "60086000f3", gas: 54400n }), tx({ to: "-", input: "60006000f3" }), tx({ to: "-", input: "600435ff" })], { base: 0n })
  world(["c1 9 1 60006000600060006000600460006000f050"], [tx(), tx({ value: 4n })])
  // A deposit too dear: Frontier keeps the account without code and still returns the code.
  world([], Array.from({ length: 24 }, (_, i) => tx({ to: "-", input: "602a60005260206000f3", gas: 21400n + 400n * BigInt(i), price: 0n })), { base: 0n })
  // the next block's blob gas
  if (fork >= 16) {
    const lots = [0n, 1n, 393215n, 393216n, 393217n, 786431n, 786432n, 786433n, 1179648n, 10n ** 7n, 3n * 10n ** 8n, 10n ** 9n, 10n ** 12n, (1n << 48n) - 1n]
    const bases = [0n, 1n, 7n, 15n, 16n, 17n, 31n, 32n, 33n, 10n ** 9n, 1n << 251n, 1n << 252n, MAX]
    const step = (bpo) => [`bpo ${bpo}`, ...lots.flatMap((e) => [0n, 131072n, 1310720n, 1835008n, 1966080n, 2752512n].flatMap((u) => bases.map((b) => `excess ${h(e)} ${h(u)} ${h(b)}`)))]
    if (fork >= 18) world([], [...step(1), ...step(2), "bpo 0"])
    world([], lots.flatMap((e) => [0n, 131072n, 393216n, 786432n, 1179648n].flatMap((u) => bases.map((b) => `excess ${h(e)} ${h(u)} ${h(b)}`))))
  }
  if (fork >= 19) {
    // EIP-2780: the base cost by what is touched, one below and exactly
    for (const [o, base] of [[{ to: A }, 12000n], [{ to: A, value: 1n }, 12000n], [{}, 15000n], [{ to: "ee" }, 15000n], [{ value: 1n }, 21000n], [{ to: "-" }, 44000n], [{ to: "-", input: "00".repeat(40) }, 44164n], [{ input: "ff".repeat(60) }, 17400n], [{ to: "-", input: "ff".repeat(4000) }, 172000n]])
      for (const gas of [base - 1n, base, base + 1n, base + 300000n]) world([], [tx({ ...o, gas })])
    // EIP-8037: the gas above 2^24 pays for slots, accounts and code, and for nothing else
    const cap = 1n << 24n, slots = "c1 5 1 6001600155600160025560016003556001600455", grows = "60016001555b600556"
    for (const extra of [0n, 1n, 97919n, 97920n, 97921n, 183600n, 300000n, 391680n, 391681n, 2000000n]) {
      for (const end of ["00", "5f5ffd", "fe", "5b601456", "5f6001555a5f5260205ff3", "5f5f5f5f600160ee5af15a5f5260205ff3", "6001600a53600160095ff000"]) world([slots + end], [tx({ gas: cap + extra }), tx({ gas: cap + extra })])
      world([], [tx({ to: "-", input: "61010060003960f860006000f000", gas: cap + extra }), tx({ to: "-", input: "6103005ff3", gas: cap + extra }), tx({ to: "-", input: "600160015560035ff3", gas: cap + extra }), tx({ to: "-", input: "60016001555f5ffd", gas: cap + extra })])
      world([`c1 0 1 ${grows}`, "c2 1 1 5f5f5f5f5f60c15af15f5f5f5f60c15af45a5f5260205ff3"], [tx({ gas: cap + extra }), tx({ to: "c2", gas: cap + extra })])
      // Static frames: a read, faults, and each refused change but those that are new state (README, "Known differences").
      for (const callee of ["5f545f5260205ff3", "fe", "5f5ffd", "5f5f55", "5f5fa0", "5f5f5ff0", "60eeff"])
        world(["c1 5 1 5f5f5f5f60c25afa5f5260205ff3", `c2 5 1 ${callee}`], [tx({ gas: cap + extra })])
      // An inner frame clears the slot the outer one paid for, and fails.
      for (const callee of ["5f6001555f5ffd", "5f600155fe", "5f600155600160025560016003555f5ffd", "5f600155600160025560016003555bfe", "5f60015500"])
        for (const call of ["5f5f5f5f60c25af4", "5f5f5f5f60c2612710f4"])
          world([`c1 5 1 6001600155${call}5a5f5260205ff3`, `c2 5 1 ${callee}`], [tx({ gas: cap + extra })])
      // What is left of the gas for state is not the next system call's.
      world(["c1 5 1 00", "c2 5 1 fe", "c3 5 1 60016002555a5f5260205ff3"], [tx({ gas: cap + extra }), "system c3 -", tx({ to: "c2", gas: cap + extra }), "system c3 -"])
      world([slots + "00"], [`sim ${tx({ gas: cap + extra }).slice(4)}`, tx({ to: "ee", value: 1n, gas: cap + extra })])
    }
  }
  // simulations: no lasting effect, no block limit, no funds with simfree
  const sim = (o, verb) => tx(o).replace("txn", verb)
  const store = "c1 0 1 60016001555a60025560006000a04760005260206000f3"
  for (const verb of ["sim", "simfree"]) {
    world([store], [sim({ gas: 1n << 52n }, verb), sim({ gas: (1n << 52n) - 1n, price: 0n }, verb)], { base: 0n })
    world([store], [sim({ value: 3n }, verb), tx({ value: 3n }), sim({ value: 3n }, verb)])
    world([store], [sim({ from: NOBODY, value: 3n }, verb), sim({ from: NOBODY, price: 0n }, verb)], { base: 0n })
    world([store], [sim({ gas: 60000n, value: 3n }, verb), sim({ gas: 16777216n }, verb), sim({ gas: 1n << 40n }, verb)], { limit: 50000n })
    world([store], [sim({ to: "-", input: "60016000f3" }, verb), sim({ to: "-", input: "33ff" }, verb), sim({ nonce: 1n }, verb)])
    world([`${A} 5 0 -`, "c1 2 1 6000600060006000600760c25af160005260206000f3"], [sim({ value: 3n, price: 0n }, verb), sim({ value: 9n, price: 0n }, verb), sim({ price: 0n }, verb)], { base: 0n })
    // what the sender still has while it runs, and a tip that the coinbase cannot take
    const left = "c1 0 1 32315f52" + "60205ff3"
    world([left], [sim({}, verb), sim({ gas: 1n << 30n, value: 5n }, verb)])
    world([`${A} 5 0 -`, left], [sim({}, verb), sim({ value: 5n, price: 0n }, verb)])
    world([left, `cb ${h(MAX)} 0 -`], [sim({}, verb), tx()])
    world([`c1 ${h(MAX)} 1 -`], [sim({ value: 1n }, verb), sim({ price: MAX }, verb), sim({ price: MAX / 100000n, value: MAX }, verb)])
    world([`${A} 5 0 -`, "c1 2 1 600060006007f060005260206000f3"], [sim({ price: 0n }, verb)], { base: 0n })
  }
  world([`c2 ${h(MAX)} 0 -`], ["withdraw c1 5 c1 6", "withdraw c1 1 c2 1 c3 1", "withdraw c2 0 c4 0", `withdraw c5 ${h(MAX)}`, "withdraw c5 1"])
  world(["c1 0 1 6007600155602a60005260206000f3"], ["system c1 -"])
  // system calls before, between and after transactions; withdrawals
  const probe = "5a600531505a90036000555a60c131505a9003600155335f5500".replace("5f", "6002")
  world([`c1 0 1 ${probe}`], ["system c1 -", tx(), "system c1 aabb", "system c2 -", "withdraw c1 0", "withdraw c5 0", "withdraw c5 1", `withdraw c5 ${h(MAX - 1n)}`])
  world(["c1 0 1 fe", "c2 0 1 60016000556000600060006000600060c161fffff1", "c3 0 1 6001600055600060006000600060c161fffffa60005260206000fd"], ["system c1 -", "system c2 -", "system c3 -"])
}
writeFileSync(process.argv[2], lines.join("\n") + "\n")
