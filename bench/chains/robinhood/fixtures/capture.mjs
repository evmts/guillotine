// Capture reference input and output from Robinhood's archive Nitro client.
import { writeFile } from "node:fs/promises";

const endpoint = process.env.ROBINHOOD_ARCHIVE_RPC ?? "https://robinhood.rpc.pinax.network";
async function rpc(method, params) {
  const response = await fetch(endpoint, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
  });
  if (!response.ok) throw Error(method + " HTTP " + response.status);
  const { result, error } = await response.json();
  if (error || result == null) throw Error(method + " " + JSON.stringify(error));
  return result;
}

async function save(name, block, request, trace, signed = {}) {
  const [call, prestate, diff] = await Promise.all([
    trace({ tracer: "callTracer", tracerConfig: { withLog: true } }),
    trace({ tracer: "prestateTracer" }),
    trace({ tracer: "prestateTracer", tracerConfig: { diffMode: true } }),
  ]);
  if (call.error) throw Error(name + " reverted: " + call.error);
  if (signed.receipt && signed.receipt.gasUsed !== call.gasUsed) throw Error(name + " receipt gas mismatch");
  const { transactions, ...header } = block;
  // The tracer records only slots read during execution. The chain ID also
  // lives in ArbOS storage. It is set once at genesis and enables independent
  // verification of the snapshot's network identity.
  const system = "0xa4b05fffffffffffffffffffffffffffffffffff";
  const key = "0x15fed0451499512d95f3ec5a41c878b9de55f21878b5b4e190d4667ec709b404";
  const id = await rpc("eth_getStorageAt", [system, key, block.number]);
  if (BigInt(id) !== 4663n) throw Error(name + " ArbOS chain ID mismatch");
  prestate[system].storage[key] = id;
  const fixture = { chainId: 4663, header, request, ...signed, call, prestate, diff };
  await writeFile(new URL(name + ".json", import.meta.url), JSON.stringify(fixture, null, 2) + "\n");
}

async function transaction(name, hash) {
  const [request, envelope, receipt] = await Promise.all([
    rpc("eth_getTransactionByHash", [hash]),
    rpc("eth_getRawTransactionByHash", [hash]),
    rpc("eth_getTransactionReceipt", [hash]),
  ]);
  const block = await rpc("eth_getBlockByHash", [receipt.blockHash, false]);
  if (request.blockHash !== block.hash || block.transactions[Number(request.transactionIndex)] !== hash) {
    throw Error(name + " block mismatch");
  }
  await save(name, block, request, config => rpc("debug_traceTransaction", [hash, config]), { envelope, receipt });
}

async function message(name, number, hash, request, overrides = {}) {
  const block = await rpc("eth_getBlockByNumber", [number, false]);
  if (block.hash !== hash) throw Error(name + " block mismatch");
  await save(name, block, request, config => rpc("debug_traceCall", [request, number, { ...config, ...overrides }]),
    { ...overrides, estimationEnvelope: await estimationEnvelope(request) });
}

// Nitro l1pricing.makeFakeTxForMessage uses an unsigned dynamic-fee message
// with deterministic filler signature fields to estimate its batch size.
async function estimationEnvelope(request) {
  const labels = ["Nonce", "GasTipCap", "GasFeeCap", "R", "S"];
  const [nonce, tip, fee, r, s] = await Promise.all(labels.map(label =>
    rpc("web3_sha3", ["0x" + Buffer.from(label).toString("hex")])));
  const integer = n => {
    const str = n.toString(16);
    return n === 0n ? Buffer.alloc(0) : Buffer.from(str.padStart(str.length + str.length % 2, "0"), "hex");
  };
  const rlp = (data, list = false) => {
    if (!list && data.length === 1 && data[0] < 128) return data;
    const len = integer(BigInt(data.length));
    const prefix = data.length < 56 ? Buffer.from([(list ? 192 : 128) + data.length]) :
      Buffer.concat([Buffer.from([(list ? 247 : 183) + len.length]), len]);
    return Buffer.concat([prefix, data]);
  };
  const quantity = x => rlp(integer(BigInt(x)));
  const fields = [quantity(0), quantity(nonce.slice(0, 18)), quantity(request.gasPrice ?? tip.slice(0, 10)),
    quantity(request.gasPrice ?? fee.slice(0, 10)), quantity(request.gas), rlp(Buffer.from(request.to.slice(2), "hex")),
    quantity(0), rlp(Buffer.from((request.data ?? "0x").slice(2), "hex")), rlp(Buffer.alloc(0), true),
    quantity(3n * 42161n), quantity(r), quantity(s)];
  return "0x02" + rlp(Buffer.concat(fields), true).toString("hex");
}

if (await rpc("eth_chainId", []) !== "0x1237") throw Error("Wrong archive chain");
await transaction("native-transfer", "0x7b07ced140e366f8d6bcc2d620d97b119c96e4ad63d2ad33f567ad19dc8bbc9a");
await transaction("amm-swap", "0x25d2ea0439aa81f2032f15c59582370e612541080727a0019a748c1fad788fe5");
await message("stock-transfer", "0x7d48ebe", "0x792bed4ec7d267a013669fa5faf72881a769550b82dd9d3794dc5eca5ded0d1d", {
  from: "0x97c0bdbb21eccae3f91947f8e28b6f58807a3db9",
  to: "0xd0601ce157db5bdc3162bbac2a2c8af5320d9eec",
  data: "0xa9059cbb" + "dc0ffeedc0ffeedc0ffeedc0ffeedc0ffeedc0ff".padStart(64, "0") + "1".padStart(64, "0"),
  gas: "0x493e0", gasPrice: "0x13134d0",
});
const wrapper = "0x000000000000000000000000000000000000ff01";
await message("arbsys", "0x" + (131353396).toString(16),
  "0xbf62296ff9e1eabfb3152c57e84213bf55e9babf9bcfe4bbea83d00020938a18",
  { to: wrapper, gas: "0x186a0" },
  { stateOverrides: { [wrapper]: { code: "0x63051038f25f5260205f6004601c60645afa505f515f5260205ff3" } } });
