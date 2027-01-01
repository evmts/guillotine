// Runs the freestanding module the way a page would and checks it against Node's own Brotli.
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { brotliCompressSync, constants } from 'node:zlib'

const [, , wasm, root] = process.argv
const bytes = readFileSync(wasm)
const { instance } = await WebAssembly.instantiate(bytes, {})
const { memory, input, price, freeze, variant } = instance.exports
const at = input()
const put = (data, offset = 0) => new Uint8Array(memory.buffer, at + offset, data.length).set(data)
const reference = (data) =>
  brotliCompressSync(data, {
    params: { [constants.BROTLI_PARAM_QUALITY]: 1, [constants.BROTLI_PARAM_LGWIN]: 22 },
  }).length

const source = readFileSync(join(root, 'src/chains/robinhood/fees.zig'), 'utf8')
const text = source.slice(source.indexOf('const hex = '))
const digits = [...text.slice(0, text.indexOf(';')).matchAll(/"([0-9a-f]*)"/g)].map((m) => m[1]).join('')
const tx = Buffer.from(digits, 'hex')
put(tx)
if (price(tx.length) !== 184) throw new Error('mainnet receipt differs')
if (variant(tx.length) !== -1 || price(1 << 20) !== -1) throw new Error('misuse was accepted')

let seed = 4130
const random = (n) => ((seed = (Math.imul(seed, 1103515245) + 12345) >>> 0), (seed >>> 8) % n)
for (let i = 0; i < 20000; i++) {
  const spread = 1 + random(256)
  const data = Buffer.alloc(1 + random(3000), 0)
  for (let k = 0; k < data.length; k++) data[k] = random(4) ? data[Math.max(0, k - 32)] : random(spread)
  put(data)
  if (price(data.length) !== reference(data)) throw new Error(`differs from Node on case ${i}`)
}

const split = tx.length - 67
put(tx)
freeze(tx.length, split)
const draws = 50000
const tail = Buffer.alloc(64)
const start = performance.now()
let total = 0
for (let i = 0; i < draws; i++) {
  for (let k = 0; k < 64; k++) tail[k] = random(256)
  put(tail, split + 3)
  total += variant(tx.length)
}
const ms = performance.now() - start
console.log(
  `wasm ${bytes.length} bytes, no imports; 20000 inputs equal Node Brotli ${process.versions.brotli}; ` +
    `${draws} signatures in ${ms.toFixed(0)} ms, mean ${(total / draws).toFixed(2)} bytes`,
)
