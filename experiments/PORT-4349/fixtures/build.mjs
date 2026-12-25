// Regenerate the fixtures next to this file: npm install solc@0.9.0 && node build.mjs [directory with node_modules]
import { createRequire } from "node:module";
import fs from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
const here = fileURLToPath(new URL(".", import.meta.url));
const solc = createRequire(resolve(process.argv[2] ?? here, "package.json"))("solc");
const content = fs.readFileSync(here + "Workloads.sol", "utf8");
const settings = { optimizer: { enabled: true, runs: 200 }, evmVersion: "osaka", metadata: { bytecodeHash: "none", appendCBOR: false }, outputSelection: { "*": { "*": ["evm.deployedBytecode.object", "evm.methodIdentifiers"] } } };
const out = JSON.parse(solc.compile(JSON.stringify({ language: "Solidity", sources: { "Workloads.sol": { content } }, settings })));
for (const e of out.errors ?? []) console.log(e.formattedMessage);
const to = "0x00000000000000000000000000000000000c0de5", argument = 123456789012345678901n;
for (const [name, c] of Object.entries(out.contracts["Workloads.sol"])) {
  const input = "0x" + Object.values(c.evm.methodIdentifiers)[0] + argument.toString(16).padStart(64, "0");
  const fixture = {
    name: name.toLowerCase(), hardfork: "OSAKA", source: `Workloads.sol:${name}, solc ${solc.version()}, optimizer 200 runs`,
    accounts: [{ address: to, code: "0x" + c.evm.deployedBytecode.object }],
    tx: { to, value: "0x0", input, gas_limit: "0x1000000", access_list: [] },
  };
  fs.writeFileSync(`${here}${fixture.name}.json`, JSON.stringify(fixture, null, 1) + "\n");
  console.log(fixture.name, c.evm.deployedBytecode.object.length / 2, "bytes");
}
