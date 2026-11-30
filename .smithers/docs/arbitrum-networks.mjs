#!/usr/bin/env node
// Reconciles the public Arbitrum network names and chain IDs in the docs with
// `ArbitrumChain` in src/layer2/arbitrum/chain_config.zig, and keeps the
// status page's Arbitrum row experimental, limit-stating and free of blanket
// Nitro or benchmark claims. Reads exactly INPUTS. Run from the repo root:
//
//   node .smithers/docs/arbitrum-networks.mjs
//
// Exit 0 prints the reconciled networks; exit 1 prints one error per line.
import { readFileSync, realpathSync } from "node:fs";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";

export const CODE = "src/layer2/arbitrum/chain_config.zig";
export const STATUS = "docs/src/pages/status.mdx";
export const README = "src/layer2/README.md";
export const INPUTS = [CODE, STATUS, README];

// "Arbitrum One (42161)", "Sepolia (`421614`)".
const PAIR = /(?:Arbitrum\s+)?\b([A-Z][a-z]+)\s*\(`?(\d[\d_,]*)`?\)/g;
// "for One, Sepolia and Nova".
const LIST = /\bfor\s+([A-Z][a-z]+(?:(?:\s*,\s*(?:and\s+)?|\s+and\s+)[A-Z][a-z]+)*)/;
const CLAIMS = [
  [/\b(?:full|fully|complete|100%)\s+(?:Nitro|Arbitrum)\b/i, "blanket Nitro claim"],
  [/\bNitro[- ](?:compatible|equivalent|parity)\b/i, "blanket Nitro claim"],
  [/\bproduction[- ]ready\b/i, "production-readiness claim"],
  [/\bdrop-in\b/i, "drop-in claim"],
  [/\bfaster than\b|\b\d+(?:\.\d+)?\s*[x×]\s+(?:faster|slower)\b|\b[MG]Gas\/s\b/i, "benchmark promise"],
];

const digits = (text) => text.replace(/[_,]/g, "");
const label = (slug) => {
  const word = slug.replace(/^arbitrum-/, "");
  return word.charAt(0).toUpperCase() + word.slice(1);
};

function body(block, fn) {
  const match = block.match(new RegExp(`pub fn ${fn}\\([^)]*\\)[^{]*\\{([\\s\\S]*?)\\n    \\}`));
  return match ? match[1] : null;
}

// `.a, .b => value,` arms, one [tag, value] row per tag.
function arms(text) {
  const rows = [];
  for (const match of text.matchAll(/((?:\.\w+\s*,\s*)*\.\w+)\s*=>\s*([^,\n]+),/g)) {
    for (const tag of match[1].split(",")) rows.push([tag.trim().slice(1), match[2].trim()]);
  }
  return rows;
}

/** Networks `ArbitrumChain` defines: [{ tag, slug, label, id }]. */
export function parseCode(zig, errors = []) {
  const fail = (message) => errors.push(`${CODE}: ${message}`);
  const start = zig.indexOf("pub const ArbitrumChain = enum {");
  const end = start < 0 ? -1 : zig.indexOf("pub const ArbitrumConfig", start);
  if (start < 0 || end < 0) {
    fail("ArbitrumChain enum not found");
    return [];
  }
  const block = zig.slice(start, end);
  const first = block.indexOf("pub fn");
  const tags = [...block.slice(0, first < 0 ? block.length : first).matchAll(/^\s+(\w+),\s*$/gm)].map((m) => m[1]);
  const chainId = body(block, "chainId");
  const name = body(block, "name");
  const fromChainId = body(block, "fromChainId");
  if (chainId === null || name === null || fromChainId === null) {
    fail("ArbitrumChain.chainId, name or fromChainId not found");
    return [];
  }
  if (tags.length === 0) {
    fail("ArbitrumChain defines no networks");
    return [];
  }
  const ids = new Map(arms(chainId).map(([tag, value]) => [tag, digits(value)]));
  const slugs = new Map(arms(name).map(([tag, value]) => [tag, value.replace(/"/g, "")]));
  const back = [...fromChainId.matchAll(/(\d[\d_]*)\s*=>\s*\.(\w+)\s*,/g)].map((m) => [digits(m[1]), m[2]]);

  const networks = [];
  const owner = new Map();
  const labels = new Set();
  for (const tag of tags) {
    const id = ids.get(tag);
    const slug = slugs.get(tag);
    if (id === undefined || slug === undefined) {
      fail(`.${tag} has no ${id === undefined ? "chainId" : "name"} arm`);
      continue;
    }
    if (owner.has(id)) fail(`chain ID ${id} is used by .${owner.get(id)} and .${tag}`);
    owner.set(id, tag);
    if (labels.has(label(slug))) fail(`name ${slug} duplicates the label ${label(slug)}`);
    labels.add(label(slug));
    if (!back.some(([value, target]) => value === id && target === tag)) {
      fail(`fromChainId(${id}) does not return .${tag}`);
    }
    networks.push({ tag, slug, label: label(slug), id });
  }
  for (const [value, target] of back) {
    if (ids.get(target) !== value) {
      fail(`fromChainId maps ${value} to .${target}, but .${target}.chainId() is ${ids.get(target) ?? "missing"}`);
    }
  }
  return networks;
}

// Every listed name must exist in code with the same ID, once; every code
// network must be listed. `id` is undefined when the doc names it without one.
function reconcile(path, listed, networks, errors) {
  const fail = (message) => errors.push(`${path}: ${message}`);
  const byLabel = new Map(networks.map((network) => [network.label, network]));
  const seen = new Set();
  for (const [name, id] of listed) {
    if (seen.has(name)) {
      fail(`lists Arbitrum ${name} twice`);
      continue;
    }
    seen.add(name);
    const network = byLabel.get(name);
    if (network === undefined) {
      fail(`lists Arbitrum ${name}${id === undefined ? "" : ` (${id})`}, which ArbitrumChain does not define`);
      continue;
    }
    if (id !== undefined && id !== network.id) {
      fail(`gives Arbitrum ${name} chain ID ${id}; ${CODE} says ${network.id}`);
    }
  }
  for (const network of networks) {
    if (!seen.has(network.label)) fail(`does not list Arbitrum ${network.label} (${network.id})`);
  }
}

const pairs = (text) => [...text.matchAll(PAIR)].map((m) => [m[1], digits(m[2])]);

function claims(path, text, errors) {
  for (const [pattern, what] of CLAIMS) {
    const match = text.match(pattern);
    if (match) errors.push(`${path}: Arbitrum text makes a ${what}: "${match[0]}"`);
  }
}

function only(path, lines, what, errors) {
  if (lines.length !== 1) {
    errors.push(`${path}: expected exactly one ${what}, found ${lines.length}`);
    return null;
  }
  return lines[0];
}

/** Returns { networks, errors }; an empty `errors` means the docs are fresh. */
export function check({ zig, status, readme }) {
  const errors = [];
  const networks = parseCode(zig, errors);
  if (networks.length === 0) return { networks, errors };

  const header = only(CODE, zig.split("\n").filter((l) => l.startsWith("//! - Chain IDs:")), "`//! - Chain IDs:` line", errors);
  if (header !== null) reconcile(`${CODE} header`, pairs(header), networks, errors);

  const module = only(README, readme.split("\n").filter((l) => l.startsWith("- **`arbitrum/`**")), "- **`arbitrum/`** line", errors);
  if (module !== null) reconcile(README, pairs(module), networks, errors);
  const section = readme.match(/^## Arbitrum\n([\s\S]*?)(?=^## |(?![\s\S]))/m);
  if (section === null) {
    errors.push(`${README}: missing "## Arbitrum" section`);
  } else {
    if (!section[1].includes("L1 poster fees are estimates")) {
      errors.push(`${README}: "## Arbitrum" no longer states that L1 poster fees are estimates`);
    }
    claims(README, `${module ?? ""}\n${section[1]}`, errors);
  }

  const row = only(STATUS, status.split("\n").filter((l) => /^\|\s*Arbitrum\b/.test(l)), "Arbitrum feature row", errors);
  if (row !== null) {
    const state = row.split("|").slice(2).join("|");
    const withIds = pairs(state);
    const list = state.match(LIST);
    const names = list === null ? [] : list[1].split(/\s*,\s*(?:and\s+)?|\s+and\s+/).map((n) => [n, undefined]);
    if (withIds.length === 0 && names.length === 0) errors.push(`${STATUS}: Arbitrum row names no networks`);
    else reconcile(STATUS, withIds.length > 0 ? withIds : names, networks, errors);
    if (!/\bexperimental\b/i.test(state)) errors.push(`${STATUS}: Arbitrum row no longer says experimental`);
    if (!/\bestimate/i.test(state)) errors.push(`${STATUS}: Arbitrum row no longer states that L1 poster fees are estimates`);
    if (!state.includes("src/layer2/README.md")) errors.push(`${STATUS}: Arbitrum row no longer links src/layer2/README.md for its limits`);
    claims(STATUS, state, errors);
  }
  return { networks, errors };
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  const read = (path) => readFileSync(resolve(process.cwd(), path), "utf8");
  const { networks, errors } = check({ zig: read(CODE), status: read(STATUS), readme: read(README) });
  if (errors.length > 0) {
    console.error(errors.join("\n"));
    process.exit(1);
  }
  console.log(`Arbitrum docs ok: ${networks.map((n) => `${n.slug} ${n.id}`).join(", ")}`);
}
