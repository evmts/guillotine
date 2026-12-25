// Negative controls: copy a built package and break one thing. The parity test must notice.
//
//   node scripts/damage.mjs <package-dir> <new-dir> <keccak | gas | created-address | storage-order>
//
// `keccak` flips one bit of a Keccak round constant inside guillotine.wasm. The others change one
// line of the JavaScript that packs or unpacks records.
import { cpSync, existsSync, readFileSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

const [from, to, kind] = process.argv.slice(2)
if (!from || !to || existsSync(to)) throw new Error('usage: node scripts/damage.mjs <package-dir> <new-dir> <kind>')
cpSync(from, to, { recursive: true })

/** Signed LEB128, the way wasm stores `i64.const`. */
function leb(value) {
	const out = []
	for (;;) {
		const byte = Number(value & 0x7fn)
		value >>= 7n
		if ((value === 0n && !(byte & 64)) || (value === -1n && byte & 64)) return Buffer.from([...out, byte])
		out.push(byte | 128)
	}
}
const JS = {
	gas: ['view.setBigUint64(88, gas, true)', 'view.setBigUint64(88, gas - 1n, true)'],
	'created-address': ['createdAddress: created ? createdAddress : null', 'createdAddress: null'],
	'storage-order': ['"guillotine_set_storage", address, key, value', '"guillotine_set_storage", address, value, key'],
}
if (kind === 'keccak') {
	const file = join(to, 'dist/guillotine.wasm')
	const wasm = readFileSync(file)
	const constant = 0x8000000080008081n // round 21
	const raw = Buffer.alloc(8)
	raw.writeBigUInt64LE(constant)
	let changed = 0
	for (const needle of [raw, Buffer.concat([Buffer.from([0x42]), leb(BigInt.asIntN(64, constant))])]) {
		for (let at = wasm.indexOf(needle); at >= 0; at = wasm.indexOf(needle, at + 1)) {
			wasm[at + (needle === raw ? 0 : 1)] ^= 2
			changed++
		}
	}
	if (changed === 0) throw new Error('no Keccak round constant found')
	writeFileSync(file, wasm)
	console.log(`changed ${changed} constant(s)`)
} else {
	const file = join(to, 'dist/portable.js')
	const text = readFileSync(file, 'utf8')
	const [find, replace] = JS[kind] ?? []
	const count = find ? text.split(find).length - 1 : 0
	if (count === 0) throw new Error(`nothing to change for ${kind}`)
	writeFileSync(file, text.replaceAll(find, replace))
	console.log(`changed ${count} line(s)`)
}
