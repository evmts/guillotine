// The heavy cryptographic libraries behind the rarely used precompiles.
//
// The port contains no curve, hash or pairing code of its own. Everything here
// goes through the public interface of a maintained library:
//   @noble/curves      secp256k1 recovery, P-256 verification, modular power
//   @ethereumjs/evm    BN254, BLS12-381 and BLAKE2 F on raw precompile bytes
//   micro-eth-signer   KZG proof verification with the public mainnet setup
//
// This is a .ts file because the libraries throw, which synchronous VibeLang code
// never does. A `module` block would hold it, but `vibelang aot` rejects those.

import { createHash } from "node:crypto"
import { Common, Hardfork, Mainnet } from "@ethereumjs/common"
import { NobleBLS, NobleBN254, getActivePrecompiles, paramsEVM } from "@ethereumjs/evm"
import { pow } from "@noble/curves/abstract/modular.js"
import { p256 } from "@noble/curves/nist.js"
import { secp256k1 } from "@noble/curves/secp256k1.js"
import { trustedSetup } from "@paulmillr/trusted-setups/small-kzg.js"
import { KZG } from "micro-eth-signer/kzg.js"
import { ripemd160 } from "@noble/hashes/legacy.js"
import { keccak_256 } from "@noble/hashes/sha3.js"

const blsLib = new NobleBLS()
const bnLib = new NobleBN254()
let kzg: KZG | undefined = undefined

// The uncompressed public key without its 0x04 tag.
function recoverKey(hash: Uint8Array, r: bigint, s: bigint, parity: number): Uint8Array {
  const signature = new secp256k1.Signature(r, s, parity)
  return signature.recoverPublicKey(hash).toBytes(false).slice(1)
}

function verifyP256(input: Uint8Array): boolean {
  const key = new Uint8Array(65)
  key[0] = 4
  key.set(input.subarray(96, 160), 1)
  return p256.verify(input.slice(32, 96), input.slice(0, 32), key, { prehash: false, lowS: false })
}

function modularPower(base: bigint, exponent: bigint, modulus: bigint): bigint {
  // The library requires a modulus above one and does not reduce a first power.
  return modulus === 1n ? 0n : pow(base % modulus, exponent, modulus) % modulus
}

function bnAdd(input: Uint8Array): Uint8Array { return bnLib.add(input) }
function bnMul(input: Uint8Array): Uint8Array { return bnLib.mul(input) }
function bnPairing(input: Uint8Array): Uint8Array { return bnLib.pairing(input) }
function blsG1Add(input: Uint8Array): Uint8Array { return blsLib.addG1(input) }
function blsG1Msm(input: Uint8Array): Uint8Array { return blsLib.msmG1(input) }
function blsG2Add(input: Uint8Array): Uint8Array { return blsLib.addG2(input) }
function blsG2Msm(input: Uint8Array): Uint8Array { return blsLib.msmG2(input) }
function blsPairing(input: Uint8Array): Uint8Array { return blsLib.pairingCheck(input) }
function blsMapG1(input: Uint8Array): Uint8Array { return blsLib.mapFPtoG1(input) }
function blsMapG2(input: Uint8Array): Uint8Array { return blsLib.mapFP2toG2(input) }

function blake2F(input: Uint8Array): Uint8Array {
  const common = new Common({ chain: Mainnet, hardfork: Hardfork.Istanbul, params: paramsEVM })
  const f = getActivePrecompiles(common).get("0000000000000000000000000000000000000009")
  if (f === undefined) throw new Error("the BLAKE2 F precompile is missing from @ethereumjs/evm")
  const result = f({ data: input, gasLimit: 4294967296n, common, _EVM: undefined as never })
  if (result instanceof Promise) throw new Error("the BLAKE2 F precompile is not synchronous")
  if (result.exceptionError !== undefined) throw result.exceptionError
  return result.returnValue
}

function hex(b: Uint8Array): string { return "0x" + Buffer.from(b).toString("hex") }

// Loads the public setup. Kept apart from verifyKzg, which throws on bad input.
function loadKzg(): KZG {
  if (kzg === undefined) kzg = new KZG(trustedSetup)
  return kzg
}

function verifyKzg(input: Uint8Array): boolean {
  return loadKzg().verifyProof(
    hex(input.subarray(96, 144)), hex(input.subarray(32, 64)), hex(input.subarray(64, 96)), hex(input.subarray(144, 192)),
  )
}

function bigOf(b: Uint8Array): bigint {
  return b.length === 0 ? 0n : BigInt("0x" + Buffer.from(b).toString("hex"))
}

// `input` holds three 32-byte lengths and then the operands in full.
function modexpBytes(input: Uint8Array): Uint8Array {
  const size = (at: number) => Number(bigOf(input.subarray(at, at + 32)))
  const exp = 96 + size(0)
  const mod = exp + size(32)
  const value = modularPower(bigOf(input.subarray(96, exp)), bigOf(input.subarray(exp, mod)), bigOf(input.subarray(mod)))
  return Buffer.from(value.toString(16).padStart(size(64) * 2, "0"), "hex")
}

function recoverAddress(input: Uint8Array): Uint8Array {
  const key = recoverKey(input.slice(0, 32), bigOf(input.subarray(64, 96)), bigOf(input.subarray(96, 128)), input[63]! - 27)
  return keccak_256(key).fill(0, 0, 12)
}

function ripemdWord(input: Uint8Array): Uint8Array {
  const out = new Uint8Array(32)
  out.set(ripemd160(input), 12)
  return out
}

// Hashes, BLAKE2 F and MODEXP get checked input, so an exception there is a bug.
const total = new Map<number, (input: Uint8Array) => Uint8Array>([
  [2, (input) => createHash("sha256").update(input).digest()], [3, ripemdWord], [5, modexpBytes], [9, blake2F],
])

// The libraries reject malformed points, scalars and signatures by throwing. KZG
// and P-256 verification answer one byte for valid and none for invalid.
const partial = new Map<number, (input: Uint8Array) => Uint8Array>([
  [1, recoverAddress], [6, bnAdd], [7, bnMul], [8, bnPairing],
  [0x0a, (input) => new Uint8Array(verifyKzg(input) ? 1 : 0)],
  [0x0b, blsG1Add], [0x0c, blsG1Msm], [0x0d, blsG2Add], [0x0e, blsG2Msm], [0x0f, blsPairing], [0x10, blsMapG1], [0x11, blsMapG2],
  [0x100, (input) => new Uint8Array(verifyP256(input) ? 1 : 0)],
])

// Runs the library operation of precompile `op` on `input` and writes its answer
// to `out`. Returns the bytes written, or -1 when the library refuses the input.
/** @throws {never} */
export function runLibrary(op: number, input: Uint8Array, out: Uint8Array): number {
  // A copy: a library must never see, or keep, the live EVM memory.
  const own = input.slice()
  const run = total.get(op)
  if (run !== undefined) {
    const answer = run(own)
    out.set(answer, 0)
    return answer.length
  }
  const guarded = partial.get(op)
  if (guarded === undefined) throw new Error("no library operation for precompile " + op)
  // Outside the handler: a setup that does not load is no verdict on the input.
  if (op === 0x0a) loadKzg()
  let answer: Uint8Array
  try {
    answer = guarded(own)
  } catch {
    return -1
  }
  out.set(answer, 0)
  return answer.length
}

/** @throws {never} */
export function keccakOf(input: Uint8Array, out: Uint8Array): void { out.set(keccak_256(input), 0) }
