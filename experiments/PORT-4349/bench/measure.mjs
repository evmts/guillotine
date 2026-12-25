// Engine-neutral measurement, shared by Node, Bun and the browser page.
import { compile, fromHex, instantiate, toHex, transactionGas } from "../evm2wasm.mjs";
import { runWasi } from "./wasi.mjs";

export const median = (v) => v.slice().sort((a, b) => a - b)[v.length >> 1];

/** Fixture JSON in the format bench/compare/workloads uses. */
export function parse(w) {
  const account = w.accounts.find((a) => a.address.toLowerCase() === w.tx.to.toLowerCase()), input = fromHex(w.tx.input);
  return { name: w.name, codeHex: account.code.slice(2), inputHex: w.tx.input.slice(2), limit: w.tx.gas_limit, input, ...transactionGas(input) };
}
const total = (c, left) => Math.max(c.floor, Number(c.limit) - left);

/** Warm for 150 ms, then take the median of 41 batches of at least 0.5 ms each. */
function sample(call) {
  const until = performance.now() + 150, start = performance.now();
  let calls = 0;
  while (performance.now() < until) { for (let i = 0; i < 4; i++) call(); calls += 4; }
  const batch = Math.max(1, Math.ceil(0.5 / ((performance.now() - start) / calls))), samples = [];
  for (let s = 0; s < 41; s++) {
    const t = performance.now();
    for (let i = 0; i < batch; i++) call();
    samples.push(((performance.now() - t) / batch) * 1e6);
  }
  return median(samples);
}

export async function compiled(c, keccak256) {
  const contract = await instantiate(compile(fromHex(c.codeHex)), { keccak256 }), gas = Number(c.limit) - c.intrinsic;
  let status;
  const ns = sample(() => { status = contract.run(c.input, gas); });
  return { ns, gas: total(c, contract.gasLeft), output: toHex(contract.output), success: status === 1 };
}

/** @tevm/guillotine-mini, the interpreter Guillotine's guides name for browsers, through its documented API. */
export async function mini(c, createEvm, wasm) {
  const evm = await createEvm({ wasm, hardfork: "osaka" }), call = { bytecode: fromHex(c.codeHex), data: c.input, gas: BigInt(Number(c.limit) - c.intrinsic) };
  let r;
  const ns = sample(() => { r = evm.callSync(call); });
  evm.dispose();
  return { ns, gas: total(c, Number(r.gasRemaining)), output: r.outputHex, success: r.success };
}

/** The TinyGo runner built for wasip1. It reports its own median unless the page clock is too coarse for single calls. */
export async function tinygo(c, module, mode, coarse) {
  const run = async (samples) => { const t = performance.now(), r = JSON.parse(await runWasi(module, [mode, c.codeHex, c.inputHex, c.limit, String(samples)])); return [r, performance.now() - t]; };
  const [, pilot] = await run(60), n = Math.min(50000, Math.max(100, Math.ceil((80 * 150) / pilot)));
  await run(n); // lets the engine finish optimizing the shared module
  const [r, long] = await run(2 * n);
  const ns = coarse ? ((long - (await run(n))[1]) / n) * 1e6 : r.median_ns;
  return { ns, gas: r.gas_used, output: r.output_hex, success: r.success };
}
