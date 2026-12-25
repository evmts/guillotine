// Turn one execution-spec state-test case into an engine-neutral job.
export function intrinsicGas(data, accessList, fork) {
  let gas = 21000n
  for (const b of Buffer.from(data.slice(2), 'hex')) gas += b === 0 ? 4n : 16n
  for (const e of accessList ?? []) gas += 2400n + 1900n * BigInt(e.storageKeys.length)
  return gas
}
// EIP-4844 fake_exponential(1, excessBlobGas, fraction); EIP-7691 changed the fraction in Prague.
export function blobBaseFee(excess, fork) {
  const fraction = fork === 'Cancun' ? 3338477n : 5007716n
  let sum = 0n
  let term = fraction
  for (let i = 1n; term > 0n; i++) { sum += term; term = (term * excess) / (fraction * i) }
  return sum / fraction
}
const min = (a, b) => (a < b ? a : b)
const lower = (o) => Object.fromEntries(Object.entries(o).map(([k, v]) => [k.toLowerCase(), v]))

/** Returns { job, post } or { skip: reason } for cases outside the harness's single-call model. */
export function toJob(id, test, fork, index = 0) {
  const post = test.post[fork]?.[index]
  if (!post) return { skip: `no ${fork} post-state` }
  const tx = test.transaction
  if (!tx.to) return { skip: 'contract creation transaction' }
  if (post.expectException) return { skip: `transaction must be rejected (${post.expectException})` }
  if (tx.accessLists?.[post.indexes.data]?.length) return { skip: 'access list' }
  if (tx.authorizationList || tx.blobVersionedHashes) return { skip: 'typed transaction' }
  const data = tx.data[post.indexes.data]
  const txGas = BigInt(tx.gasLimit[post.indexes.gas])
  const gas = txGas - intrinsicGas(data)
  if (gas < 0n) return { skip: 'intrinsic gas exceeds limit' }
  const e = test.env
  const baseFee = BigInt(e.currentBaseFee ?? 0)
  const gasPrice = tx.gasPrice ? BigInt(tx.gasPrice) : min(BigInt(tx.maxFeePerGas), baseFee + BigInt(tx.maxPriorityFeePerGas))
  // Adapters execute below the transaction layer: buy gas and bump the nonce here, once, for all of them.
  const pre = structuredClone(lower(test.pre))
  const payer = pre[tx.sender.toLowerCase()]
  if (!payer) return { skip: 'sender has no account' }
  payer.balance = `0x${(BigInt(payer.balance) - txGas * gasPrice).toString(16)}`
  payer.nonce = `0x${(BigInt(payer.nonce) + 1n).toString(16)}`
  return {
    post: post.state ? lower(post.state) : null,
    job: {
      id, fork, to: tx.to.toLowerCase(), sender: tx.sender.toLowerCase(), value: tx.value[post.indexes.value], data,
      gas: String(gas), txGas: String(txGas), gasPrice: `0x${gasPrice.toString(16)}`,
      env: { number: e.currentNumber, timestamp: e.currentTimestamp, coinbase: e.currentCoinbase.toLowerCase(),
        gasLimit: e.currentGasLimit, baseFee: e.currentBaseFee ?? '0x0', prevRandao: e.currentRandom ?? '0x0',
        blobBaseFee: String(blobBaseFee(BigInt(e.currentExcessBlobGas ?? 0), fork)) },
      pre,
    },
  }
}
