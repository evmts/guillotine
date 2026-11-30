import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import test from "node:test";
import { INPUTS, check } from "../docs/arbitrum-networks.mjs";

const ROOT = resolve(import.meta.dirname, "..", "..");

// Minimal copies of the three inputs, in the shapes the real files use.
const ZIG = `//! - Chain IDs: Arbitrum One (42161), Arbitrum Sepolia (421614), Arbitrum Nova (42170)

pub const ArbOsVersion = enum(u64) {
    arbos_40_callisto = 40,
};

pub const ArbitrumChain = enum {
    arbitrum_one,
    arbitrum_sepolia,
    arbitrum_nova,

    pub fn chainId(self: ArbitrumChain) u64 {
        return switch (self) {
            .arbitrum_one => 42_161,
            .arbitrum_sepolia => 421_614,
            .arbitrum_nova => 42_170,
        };
    }

    pub fn name(self: ArbitrumChain) []const u8 {
        return switch (self) {
            .arbitrum_one => "arbitrum-one",
            .arbitrum_sepolia => "arbitrum-sepolia",
            .arbitrum_nova => "arbitrum-nova",
        };
    }

    pub fn fromChainId(chain_id: u64) ?ArbitrumChain {
        return switch (chain_id) {
            42_161 => .arbitrum_one,
            421_614 => .arbitrum_sepolia,
            42_170 => .arbitrum_nova,
            else => null,
        };
    }
};

pub const ArbitrumConfig = struct {};
`;

const STATUS = `## Performance

| Workload | Guillotine median |
| --- | ---: |
| \`contract/snailtracer\` | 37.86 ms (6.21 GGas/s), 1.25x faster than revm |

## Feature support

| Area | State |
| --- | --- |
| Base L2 / OP Stack | Bedrock through Jovian (pre-Azul). |
| Arbitrum Nitro | Experimental EVM host for One, Sepolia and Nova. L1 poster fees are estimates. Nitro fixture validation is outstanding. See \`src/layer2/README.md\`. |
`;

const README = `## Modules

- **\`base/\`** — Base Mainnet (\`8453\`) and Sepolia (\`84532\`) activation timestamps.
- **\`arbitrum/\`** — Arbitrum One (\`42161\`), Sepolia (\`421614\`) and Nova (\`42170\`): ArbOS versions and a real-EVM host.

## Arbitrum

Limits of the Arbitrum host:

- **L1 poster fees are estimates.** The estimation error has not been measured.

## Invariants

- Broader compatibility with Nitro fixtures remains unverified.
`;

const swap = (text, from, to) => {
  assert.ok(text.includes(from), `fixture lacks ${JSON.stringify(from)}`);
  return text.split(from).join(to);
};

test("clean inputs reconcile all three networks", () => {
  const { networks, errors } = check({ zig: ZIG, status: STATUS, readme: README });
  assert.deepEqual(errors, []);
  assert.deepEqual(
    networks.map((n) => `${n.slug} ${n.id}`),
    ["arbitrum-one 42161", "arbitrum-sepolia 421614", "arbitrum-nova 42170"],
  );
});

test("a chain ID changed in code makes every doc that states it stale", () => {
  const zig = swap(swap(ZIG, ".arbitrum_nova => 42_170", ".arbitrum_nova => 42_171"), "42_170 => .arbitrum_nova", "42_171 => .arbitrum_nova");
  const { errors } = check({ zig, status: STATUS, readme: README });
  assert.deepEqual(errors, [
    "src/layer2/arbitrum/chain_config.zig header: gives Arbitrum Nova chain ID 42170; src/layer2/arbitrum/chain_config.zig says 42171",
    "src/layer2/README.md: gives Arbitrum Nova chain ID 42170; src/layer2/arbitrum/chain_config.zig says 42171",
  ]);
});

test("a stale doc ID fails without a code change", () => {
  const readme = swap(README, "Sepolia (`421614`)", "Sepolia (`421613`)");
  const { errors } = check({ zig: ZIG, status: STATUS, readme });
  assert.deepEqual(errors, [
    "src/layer2/README.md: gives Arbitrum Sepolia chain ID 421613; src/layer2/arbitrum/chain_config.zig says 421614",
  ]);
});

test("a network missing from a doc fails", () => {
  const status = swap(STATUS, "for One, Sepolia and Nova.", "for One and Sepolia.");
  const readme = swap(README, " and Nova (`42170`)", "");
  const { errors } = check({ zig: ZIG, status, readme });
  assert.deepEqual(errors, [
    "src/layer2/README.md: does not list Arbitrum Nova (42170)",
    "docs/src/pages/status.mdx: does not list Arbitrum Nova (42170)",
  ]);
});

test("duplicate IDs in code and duplicate names or rows in docs fail", () => {
  const zig = swap(ZIG, ".arbitrum_sepolia => 421_614,", ".arbitrum_sepolia => 42_161,");
  assert.ok(check({ zig, status: STATUS, readme: README }).errors.includes(
    "src/layer2/arbitrum/chain_config.zig: chain ID 42161 is used by .arbitrum_one and .arbitrum_sepolia",
  ));

  const status = swap(STATUS, "for One, Sepolia and Nova.", "for One, One, Sepolia and Nova.");
  assert.deepEqual(check({ zig: ZIG, status, readme: README }).errors, [
    "docs/src/pages/status.mdx: lists Arbitrum One twice",
  ]);

  const row = STATUS.split("\n").find((l) => l.startsWith("| Arbitrum"));
  assert.deepEqual(check({ zig: ZIG, status: `${STATUS}${row}\n`, readme: README }).errors, [
    "docs/src/pages/status.mdx: expected exactly one Arbitrum feature row, found 2",
  ]);
});

test("orphan networks in docs or orphan fromChainId arms in code fail", () => {
  const status = swap(STATUS, "for One, Sepolia and Nova.", "for One, Sepolia, Nova and Orbit.");
  assert.deepEqual(check({ zig: ZIG, status, readme: README }).errors, [
    "docs/src/pages/status.mdx: lists Arbitrum Orbit, which ArbitrumChain does not define",
  ]);

  const zig = swap(ZIG, "            else => null,", "            42_000 => .arbitrum_one,\n            else => null,");
  assert.deepEqual(check({ zig, status: STATUS, readme: README }).errors, [
    "src/layer2/arbitrum/chain_config.zig: fromChainId maps 42000 to .arbitrum_one, but .arbitrum_one.chainId() is 42161",
  ]);
});

test("blanket Nitro claims, benchmark promises and dropped limits fail", () => {
  const claim = swap(STATUS, "Experimental EVM host", "Experimental, full Nitro EVM host");
  assert.deepEqual(check({ zig: ZIG, status: claim, readme: README }).errors, [
    'docs/src/pages/status.mdx: Arbitrum text makes a blanket Nitro claim: "full Nitro"',
  ]);

  const bench = swap(STATUS, "Nitro fixture validation is outstanding.", "2x faster than Nitro.");
  assert.deepEqual(check({ zig: ZIG, status: bench, readme: README }).errors, [
    'docs/src/pages/status.mdx: Arbitrum text makes a benchmark promise: "2x faster"',
  ]);

  const status = swap(swap(STATUS, "Experimental EVM host", "EVM host"), " L1 poster fees are estimates.", "");
  const readme = swap(README, "**L1 poster fees are estimates.**", "**L1 poster fees match Nitro.**");
  assert.deepEqual(check({ zig: ZIG, status, readme }).errors, [
    'src/layer2/README.md: "## Arbitrum" no longer states that L1 poster fees are estimates',
    "docs/src/pages/status.mdx: Arbitrum row no longer says experimental",
    "docs/src/pages/status.mdx: Arbitrum row no longer states that L1 poster fees are estimates",
  ]);
});

test("unrelated edits to the same files do not change the verdict", () => {
  const status = swap(swap(STATUS, "37.86 ms (6.21 GGas/s), 1.25x", "12.00 ms (9.99 GGas/s), 4.00x"), "(pre-Azul)", "(Azul)");
  const readme = swap(README, "Sepolia (`84532`)", "Sepolia (`84533`)");
  const zig = swap(ZIG, "arbos_40_callisto = 40", "arbos_41_dia = 41");
  assert.deepEqual(check({ zig, status, readme }).errors, []);
});

test("the Smithers declaration lists exactly the files the checker reads", () => {
  const source = readFileSync(resolve(ROOT, ".smithers/PACKAGE.ts"), "utf8");
  const block = source.match(/const arbitrumDocsSources = S\.Filegroup\(\{[\s\S]*?\n\}\)/);
  assert.ok(block, "arbitrumDocsSources filegroup not found in .smithers/PACKAGE.ts");
  assert.doesNotMatch(block[0], /S\.glob\(/);
  const declared = [...block[0].matchAll(/S\.file\("\/\/([^"]+)"\)/g)].map((m) => m[1]);
  assert.deepEqual(declared.sort(), [...INPUTS].sort());
});
