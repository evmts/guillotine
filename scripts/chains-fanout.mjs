#!/usr/bin/env node
/**
 * Multi-Chain EVM Parallel Fan-Out & Verification Orchestrator (`scripts/chains-fanout.mjs`).
 *
 * Manages isolated `jj` workspaces for implementing, fuzzing, and benchmarking
 * the top 20 popular EVM chains following the Polygon PoS gold-standard pattern
 * (`src/chains/polygon/`, `test/fuzz/chains/polygon_fuzz.zig`, `bench/chains/polygon/`).
 *
 * Usage:
 *   node scripts/chains-fanout.mjs --list
 *   node scripts/chains-fanout.mjs --prompt bsc
 *   node scripts/chains-fanout.mjs --create-workspaces --chains bsc,hyperevm,monad
 *   node scripts/chains-fanout.mjs --verify /tmp/guillotine-chain-bsc --chain bsc [--cfbox]
 */
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, realpathSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';

export const TOP_20_CHAINS = [
  { slug: 'ethereum', name: 'Ethereum', chainId: 1, family: 'ethereum_l1', status: 'built-in', ref: 'src/evm.zig + bench/blocks/' },
  { slug: 'base', name: 'Base', chainId: 8453, family: 'op_stack', status: 'built-in', ref: 'src/layer2/base/ + bench/l2-suite/' },
  { slug: 'arbitrum', name: 'Arbitrum One', chainId: 42161, family: 'arbitrum_orbit', status: 'built-in', ref: 'src/layer2/arbitrum/ + bench/l2-suite/' },
  { slug: 'polygon', name: 'Polygon PoS', chainId: 137, family: 'custom_l1', status: 'pattern', ref: 'src/chains/polygon/ + bench/chains/polygon/' },
  { slug: 'bsc', name: 'BNB Chain (BSC)', chainId: 56, family: 'custom_l1', status: 'branch', ref: 'bnb-chain/bsc: Pascal/Lorentz/Maxwell/Fermi, 140M gas, 0x64..0x68 + 0x100 precompiles, BEP-95 burn, system 0x1000..0x1008' },
  { slug: 'hyperevm', name: 'HyperEVM (Hyperliquid)', chainId: 999, family: 'custom_l1', status: 'branch', ref: 'Hyperliquid L1: dual blocks (2M small / 30M big), read precompiles 0x0800..0x0810, CoreWriter 0x3333...3333, HYPE gas' },
  { slug: 'monad', name: 'Monad', chainId: 143, family: 'custom_l1', status: 'branch', ref: 'category-labs/monad: 128 KiB bytecode / 256 KiB initcode, gas_limit_upfront billing, MIP-8 128-slot cold page pricing (8100/100), 150M-200M gas, 30M tx cap, staking 0x1000' },
  { slug: 'robinhood', name: 'Robinhood Chain', chainId: 4663, family: 'arbitrum_orbit', status: 'branch', ref: 'Extends src/layer2/arbitrum/: Arbitrum Orbit/Nitro, 100ms blocks, FIFO sequencer, ETH gas, ArbOS 40+, RWA workloads' },
  { slug: 'avalanche', name: 'Avalanche C-Chain', chainId: 43114, family: 'custom_l1', status: 'branch', ref: 'ava-labs/coreth: Etna/Granite/Cancun/Prague, ACP-176 dynamic fee, Warp precompile 0x0200...0005, AVAX gas' },
  { slug: 'ink', name: 'Ink', chainId: 57073, family: 'op_stack', status: 'branch', ref: 'Extends src/layer2/optimism/: Kraken Superchain L2, Granite..Jovian timestamps, 1s blocks, Superchain EIP-1559' },
  { slug: 'arc', name: 'Arc (Circle)', chainId: 5042, family: 'custom_l1', status: 'branch', ref: 'Circle Reth L1: Malachite BFT ~0.5s, native 18-decimal USDC gas + 0x3600...0000 6-decimal ERC-20 interface' },
  { slug: 'plasma', name: 'Plasma', chainId: 9745, family: 'custom_l1', status: 'branch', ref: 'Reth + PlasmaBFT ~1s, 36M gas, XPL gas + zero-fee USDT protocol paymaster lane (BaseFeeSink.sponsored_zero)' },
  { slug: 'op_mainnet', name: 'OP Mainnet', chainId: 10, family: 'op_stack', status: 'branch', ref: 'Extends src/layer2/optimism/: explicit OP Mainnet (10) & Sepolia (11155420) superchain-registry fork timestamps + 7-profile benchmark' },
  { slug: 'mantle', name: 'Mantle', chainId: 5000, family: 'op_stack', status: 'branch', ref: 'Extends src/layer2/optimism/: MNT gas token, token-ratio L1 DA fee scaling, OP Succinct / EigenDA parameters' },
  { slug: 'xlayer', name: 'X Layer', chainId: 196, family: 'op_stack', status: 'branch', ref: 'Extends src/layer2/optimism/: OKX OP Stack L2, OKB gas token, 1s blocks, chain ID 196' },
  { slug: 'tempo', name: 'Tempo', chainId: 4217, family: 'custom_l1', status: 'branch', ref: '500M block gas (safeMemoryLimit 64 MiB), Simplex BFT 0.5s, no native gas token, TIP-20 6-decimal stablecoin gas + Fee AMM, type 0x76' },
  { slug: 'flare', name: 'Flare', chainId: 14, family: 'custom_l1', status: 'branch', ref: 'Avalanche C-Chain derived EVM, FLR gas, enshrined ContractRegistry 0xaD67..., FTSO/FDC/FAssets system contracts' },
  { slug: 'gnosis', name: 'Gnosis Chain', chainId: 100, family: 'custom_l1', status: 'branch', ref: 'xDAI gas, 5s blocks, 17M gas, EIP-1559 fee collector 0x1559000000000000000000000000000000000000, Pectra/Osaka + blobs' },
  { slug: 'cronos', name: 'Cronos', chainId: 25, family: 'custom_l1', status: 'branch', ref: 'Ethermint/Cosmos EVM, CRO gas, 40M-80M gas, Cosmos/IBC precompiles 0x64..0x66' },
  { slug: 'worldchain', name: 'World Chain', chainId: 480, family: 'op_stack', status: 'branch', ref: 'Extends src/layer2/optimism/: OP Stack Superchain L2, chain ID 480, 2s blocks, Priority Blockspace for Humans (PBH) hooks' },
];

export function renderChainPrompt(chain) {
  return [
    `# Task: Production Support, Fuzzing & Benchmarks for ${chain.name} (Chain ID ${chain.chainId})`,
    ``,
    `Implement full production support, unit tests, E2E host tests, fuzz tests, multi-config Guillotine benchmarks, and cross-EVM head-to-head benchmarks for **${chain.name}** (\`slug = "${chain.slug}"\`, \`chain_id = ${chain.chainId}\`, \`family = .${chain.family}\`).`,
    ``,
    `## Mandatory Reference Pattern`,
    `Read and mirror these files verbatim in style, safety, modularity, and rigor:`,
    `- \`docs/dev/CHAINS-PATTERN.md\``,
    `- \`src/chains/polygon/\` (README.md, mod.zig, hardforks.zig, system_contracts.zig, eip1559.zig, fees.zig, precompiles.zig, config.zig, host.zig)`,
    `- \`test/fuzz/chains/polygon_fuzz.zig\``,
    `- \`bench/chains/polygon/\` (bench_polygon.zig, guillotine_polygon_bridge.zig, compare/)`,
    ``,
    `## Chain Consensus Scope (${chain.name})`,
    `${chain.ref}`,
    `Verify exact upstream client constants (hardfork block/timestamp schedules, addresses, precompiles, gas rules) before coding. Zero stubs, zero \`error.NotImplemented\`, zero swallowed \`catch {}\`.`,
    ``,
    `## Non-Negotiable Quality & Verification Gates`,
    `1. Every \`src/chains/${chain.slug}/*.zig\` file <= 500 lines, every function <= 70 lines, every line <= 120 chars, \`zig fmt --check\`, inline \`test\` blocks, and concise \`README.md\`.`,
    `2. \`python3 scripts/check-unit-test-inventory.py && python3 scripts/check-tigerstyle.py && python3 scripts/check-memory-audit.py\` all exit 0 (add any new \`src/chains/${chain.slug}/\` alloc/deinit scopes to \`MEMORY.md\`).`,
    `3. \`zig build && zig build test-chains && zig build test-opcodes\` passes. Keep unit/fuzz CI to <= 3 EvmProfiles (\`portable\`, \`optimized\`, \`jit_aggressive\`) for fast 20-chain compiles; sweep all 7 EvmProfiles in \`bench_${chain.slug}.zig\`.`,
    `4. Always use \`fuzz_alloc.get()\` (never \`std.testing.allocator\`) in exported fuzz functions. \`zig build test-fuzz -Dtest-filter='${chain.name}'\` AND \`zig build fuzz-campaign-chains -Dchain=${chain.slug} -Doptimize=ReleaseSafe -Dstrip=true -- --iters=5000 --threads=4\` pass with 0 crashes/leaks.`,
    `5. \`zig build bench-chain-${chain.slug}\` passes 0-tolerance parity across all 7 \`EvmProfile\`s.`,
    `6. \`zig build bench-chain-${chain.slug}-bridge -Dcpu=native\` + Rust comparator (\`bench/chains/${chain.slug}/compare/\`) passes 0-tolerance wei/gas/storage parity against >= 2 tuned peer EVM configs (\`revm\`/\`op-revm\`/\`evm2\`).`,
    `7. Commit cleanly with \`jj\` (never raw git CLI).`,
  ].join('\n');
}

function parseArgs(argv) {
  const opts = { list: false, prompt: null, createWorkspaces: false, chains: null, allRemaining: false, verify: null, chain: null, cfbox: false, outDir: '/tmp/guillotine-chains' };
  for (let i = 2; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--list') opts.list = true;
    else if (a === '--prompt') opts.prompt = argv[++i];
    else if (a === '--create-workspaces') opts.createWorkspaces = true;
    else if (a === '--all-remaining') opts.allRemaining = true;
    else if (a === '--chains') opts.chains = argv[++i].split(',').map((s) => s.trim()).filter(Boolean);
    else if (a === '--verify') opts.verify = argv[++i];
    else if (a === '--chain') opts.chain = argv[++i];
    else if (a === '--cfbox') opts.cfbox = true;
    else if (a === '--out-dir') opts.outDir = argv[++i];
    else throw new Error(`Unknown flag: ${a}`);
  }
  return opts;
}

function main() {
  const opts = parseArgs(process.argv);
  if (opts.list) {
    console.log('| # | Slug | Chain | ID | Family | Status |');
    console.log('| :-: | :--- | :--- | ---: | :--- | :--- |');
    TOP_20_CHAINS.forEach((c, idx) => {
      console.log(`| ${idx + 1} | \`${c.slug}\` | ${c.name} | ${c.chainId} | \`${c.family}\` | ${c.status} |`);
    });
    return;
  }
  if (opts.prompt) {
    const c = TOP_20_CHAINS.find((x) => x.slug === opts.prompt);
    if (!c) throw new Error(`Unknown chain slug: ${opts.prompt}`);
    console.log(renderChainPrompt(c));
    return;
  }
  if (opts.createWorkspaces) {
    const targets = opts.allRemaining
      ? TOP_20_CHAINS.filter((c) => c.status === 'branch')
      : TOP_20_CHAINS.filter((c) => opts.chains?.includes(c.slug));
    if (!targets.length) throw new Error('Specify --chains a,b or --all-remaining');
    mkdirSync(opts.outDir, { recursive: true });
    for (const c of targets) {
      const wsDir = resolve(opts.outDir, `chain-${c.slug}`);
      if (!existsSync(wsDir)) {
        execFileSync('jj', ['workspace', 'add', wsDir, '-r', 'main'], { stdio: 'inherit' });
      }
      const promptPath = resolve(opts.outDir, `prompt-${c.slug}.md`);
      writeFileSync(promptPath, renderChainPrompt(c) + '\n');
      console.log(`Ready: ${wsDir} (prompt: ${promptPath})`);
    }
    return;
  }
  if (opts.verify) {
    if (!opts.chain) throw new Error('--verify requires --chain <slug>');
    const verifyCmd = [
      `python3 scripts/check-unit-test-inventory.py`,
      `python3 scripts/check-tigerstyle.py`,
      `python3 scripts/check-memory-audit.py`,
      `zig fmt --check src/chains/${opts.chain}/`,
      `zig build test-chains`,
      `zig build test-fuzz -Dtest-filter=${opts.chain}`,
      `zig build fuzz-campaign-chains -Dchain=${opts.chain} -Doptimize=ReleaseSafe -Dstrip=true -- --iters=5000 --threads=4`,
      `zig build bench-chain-${opts.chain}`,
    ].join(' && ');
    if (opts.cfbox) {
      execFileSync(resolve(process.env.HOME || '', '.vibe-orch/bin/cfbox'), ['run', '--cpu', '4', opts.verify, '--', 'bash', '-lc', verifyCmd], { stdio: 'inherit' });
    } else {
      execFileSync('bash', ['-lc', verifyCmd], { cwd: opts.verify, stdio: 'inherit' });
    }
    return;
  }
  console.log('Usage: node scripts/chains-fanout.mjs --list | --prompt <slug> | --create-workspaces --all-remaining | --verify <dir> --chain <slug> [--cfbox]');
}

if (process.argv[1] && import.meta.url === `file://${realpathSync(process.argv[1])}`) main();
