// Inputs shared by the parity test and the benchmark. Everything is derived from a seed.
export const hex = (bytes) => Buffer.from(bytes).toString('hex')
export const unhex = (text) => new Uint8Array(Buffer.from(text.replace(/\s+/g, ''), 'hex'))

export function random(seed) {
	let state = seed >>> 0
	const next = () => {
		state = (state + 0x6d2b79f5) >>> 0
		let t = Math.imul(state ^ (state >>> 15), 1 | state)
		t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t
		return (t ^ (t >>> 14)) >>> 0
	}
	return {
		int: (low, high) => low + (next() % (high - low + 1)),
		pick: (list) => list[next() % list.length],
		bytes: (length) => Uint8Array.from({ length }, () => next() & 255),
	}
}

export const push = (value, size) => {
	const digits = BigInt(value).toString(16)
	const width = size ?? Math.max(1, Math.ceil(digits.length / 2))
	return [0x5f + width, ...unhex(digits.padStart(width * 2, '0'))]
}
/** Return `size` bytes of memory from 0. */
export const ret = (size = 32) => [...push(size), ...push(0), 0xf3]
/** Copy calldata to memory, call `address` with all gas, return (success, output...). */
export const forward = (address, out) => [
	...[0x36, 0x5f, 0x5f, 0x37],
	...[...push(out), ...push(32), 0x36, 0x5f, 0x5f, ...push(address, 20), 0x5a, 0xf1],
	...[0x5f, 0x52],
	...ret(32 + out),
]

/** PUSH4 n; loop: DUP, MUL and ADD on an accumulator, count down; return the accumulator. */
export const loop = (count) => [
	...push(1),
	...push(count, 4),
	0x5b, // offset 7
	...[0x90, 0x80, 0x02, ...push(7), 0x01, 0x90],
	...[...push(1), 0x90, 0x03, 0x80, ...push(7), 0x57],
	...[0x50, 0x5f, 0x52],
	...ret(),
]
/** Hash a 1 KiB buffer `count` times, feeding each digest back. */
export const hashing = (count) => [
	...push(count, 4),
	0x5b, // offset 5
	...[...push(1024), 0x5f, 0x20, 0x5f, 0x52],
	...[...push(1), 0x90, 0x03, 0x80, ...push(5), 0x57],
	...ret(),
]
/** Call yourself with all gas until the calldata word is zero or a call fails. Returns the frames below. */
export const recurse = (self) => {
	const down = [
		...[...push(1), 0x90, 0x03, 0x5f, 0x52],
		...[...push(32), 0x5f, ...push(32), 0x5f, 0x5f, ...push(self, 20), 0x5a, 0xf1],
		...[0x5f, 0x51, 0x02, ...push(1), 0x01, 0x5f, 0x52, ...ret()], // success * below + 1
	]
	const head = 7
	return [0x5f, 0x35, 0x80, 0x15, ...push(head + down.length, 1), 0x57, ...down, 0x5b, ...ret()]
}

const word = (value) => BigInt(value).toString(16).padStart(64, '0')
const G1X = '17f1d3a73197d7942695638c4fa9ac0fc3688c4f9774b905a14e3a3f171bac586c55e83ff97a1aeffb3af00adb22c6bb'
const G1Y = '08b3f481e3aaa0f1a09e30ed741d8ae4fcf5e095d5d00af600db18cb2c04b3edd03cc744a2888ae40caa232946c5e7e1'
const blsG1 = '0'.repeat(32) + G1X + '0'.repeat(32) + G1Y
const bn = (n) => word(n)
const BN_P = 21888242871839275222246405745257275088696311157297823662689037894645226208583n
const BN_G2 = [
	11559732032986387107991004021392285783925812861821192530917403151452391805634n,
	10857046999023057135944570762232829481370756359578518086990519993285655852781n,
	4082367875863433681332203403145435568316851327593401208105741076214120093531n,
	8495653923123431417604973247489272438418190587263600148770280649306958101930n,
].map(bn).join('')

/** Valid input for each precompile: [name, address, input, output size]. `kzg` needs a digest. */
export function precompiles(sha256) {
	// The constant polynomial 1: the commitment is the group generator, the proof is infinity.
	const commitment = `97${G1X.slice(2)}`
	const versioned = `01${hex(sha256(unhex(commitment))).slice(2)}`
	const proof = `c0${'0'.repeat(94)}`
	return [
		// Signature of a known key over a known digest is not needed: any recoverable (r, s, v) will do.
		['ecrecover', 1, word(7) + word(27) + word(1) + word(1), 32],
		['sha256', 2, '00ff'.repeat(77), 32],
		['ripemd160', 3, '00ff'.repeat(77), 32],
		['identity', 4, '0123456789abcdef'.repeat(9), 72],
		['modexp', 5, word(32) + word(32) + word(32) + word(3) + word(BN_P - 2n) + word(BN_P), 32],
		['bn254 add', 6, bn(1) + bn(2) + bn(1) + bn(2), 64],
		['bn254 mul', 7, bn(1) + bn(2) + word(0x1234567890abcdefn), 64],
		['bn254 pairing', 8, bn(1) + bn(2) + BN_G2 + bn(1) + bn(BN_P - 2n) + BN_G2, 32],
		['blake2f', 9, `0000000c${'5a'.repeat(64)}${'a5'.repeat(128)}${'01'.repeat(16)}01`, 64],
		['kzg point evaluation', 10, versioned + word(5) + word(1) + commitment + proof, 64],
		['bls12-381 g1 add', 11, blsG1 + blsG1, 128],
		['bls12-381 g1 msm', 12, blsG1 + word(0x1234567890abcdefn), 128],
		['bls12-381 map fp to g1', 16, '0'.repeat(32) + word(9).padStart(96, '0'), 128],
		['bls12-381 map fp2 to g2', 17, ('0'.repeat(32) + word(9).padStart(96, '0')).repeat(2), 256],
	].map(([name, address, input, out]) => ({ name, address, input: unhex(input), out }))
}

// Opcodes with the kind of each operand, top of the stack first. w: any word, m: memory offset,
// n: length, s: storage slot, a: address, g: gas, b: byte index or shift, t: tiny value.
const OPS = Object.entries({
	0x01: 'ww', 0x02: 'ww', 0x03: 'ww', 0x04: 'ww', 0x05: 'ww', 0x06: 'ww', 0x07: 'ww', 0x08: 'www', 0x09: 'www',
	0x0a: 'wt', 0x0b: 'bw', 0x10: 'ww', 0x11: 'ww', 0x12: 'ww', 0x13: 'ww', 0x14: 'ww', 0x15: 'w', 0x16: 'ww',
	0x17: 'ww', 0x18: 'ww', 0x19: 'w', 0x1a: 'bw', 0x1b: 'bw', 0x1c: 'bw', 0x1d: 'bw', 0x20: 'mn', 0x30: '',
	0x31: 'a', 0x32: '', 0x33: '', 0x34: '', 0x35: 'm', 0x36: '', 0x37: 'mmn', 0x38: '', 0x39: 'mmn', 0x3a: '',
	0x3b: 'a', 0x3c: 'ammn', 0x3d: '', 0x3f: 'a', 0x40: 'w', 0x41: '', 0x42: '', 0x43: '', 0x44: '', 0x45: '',
	0x46: '', 0x47: '', 0x48: '', 0x51: 'm', 0x52: 'mw', 0x53: 'mw', 0x54: 's', 0x55: 'sw', 0x58: '', 0x59: '',
	0x5a: '', 0xa0: 'mn', 0xa1: 'mnw', 0xa4: 'mnwwww', 0xf0: 'tmn', 0xf1: 'gatmnmn', 0xf2: 'gatmnmn', 0xf4: 'gamnmn',
	0xf5: 'tmnw', 0xfa: 'gamnmn',
	// Cancun and later; an invalid opcode under Shanghai rules.
	0x49: 't', 0x4a: '', 0x5c: 's', 0x5d: 'sw', 0x5e: 'mmn',
}).map(([op, operands]) => [Number(op), operands])
const NOISE = [0x50, 0x80, 0x81, 0x90, 0x91, 0x56, 0xfe, 0x1e, 0x0c]

/** A random program. Most operands suit their opcode; some are arbitrary, to reach the errors. */
export function program(rng) {
	const operand = (kind) => {
		if (kind === 'w' || rng.int(0, 60) === 0) return rng.int(0, 2) ? push(rng.int(0, 255)) : push(`0x${hex(rng.bytes(32))}`, 32)
		if (kind === 'a') return push(rng.pick([0x11, 0x22, 0x33, 0x33, rng.int(1, 17), 0x100, 0xdead]))
		if (kind === 'g') return push(rng.pick([0, 2300, 30_000, 100_000]), 3)
		return push({ m: rng.int(0, 160), n: rng.int(0, 96), s: rng.int(0, 7), b: rng.int(0, 33) * rng.pick([1, 8]), t: rng.int(0, 3) }[kind])
	}
	const code = []
	for (let left = rng.int(3, 30); left > 0; left--) {
		if (rng.int(0, 30) === 0) {
			code.push(rng.pick(NOISE))
			continue
		}
		const [op, operands] = rng.pick(OPS)
		for (const kind of [...operands].reverse()) code.push(...operand(kind))
		code.push(op)
	}
	return new Uint8Array([...code, ...push(160), 0x5f, rng.int(0, 5) === 0 ? 0xfd : 0xf3])
}
