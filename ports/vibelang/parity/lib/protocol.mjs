// Adapter protocol v1. One request per line in, one response per line out, in order.
//
//   adapter:  vibelang-parity 1 <name> <op>[,<op>...]
//   harness:  <id> <op> <arg>...            words are lower-case hex without 0x; empty bytes are "-"
//   adapter:  <id> ok <word>...   |   <id> err <CODE>
//   adapter:  end <count>
//
// Everything else is a failure: a missing, extra, repeated or reordered line, a nonzero exit, a
// signal, a timeout, or any text on stderr.
import { spawnSync } from "node:child_process";
import { fail } from "./util.mjs";

const WORD = /^(?:-|[0-9a-z_]+)$/;
const REQUEST_WORD = /^(?:-|[0-9a-z_.]+)$/;

export function encode(requests) {
  return requests.map((r, i) => {
    for (const a of r.args) if (!REQUEST_WORD.test(a)) fail("PROTOCOL", `request ${i} has a malformed word "${String(a).slice(0, 40)}"`);
    return `${i} ${r.op} ${r.args.join(" ")}`.trimEnd();
  }).join("\n") + "\n";
}

export function decode(text, requests, name = "adapter") {
  if (!text.endsWith("\n")) fail("PROTOCOL", `${name}: output does not end in a newline`);
  const lines = text.slice(0, -1).split("\n");
  const head = /^vibelang-parity 1 ([\w.-]+) ([\w.,]+)$/.exec(lines[0] ?? "");
  if (!head) fail("PROTOCOL", `${name}: bad header "${(lines[0] ?? "").slice(0, 80)}"`);
  const ops = new Set(head[2].split(","));
  if (lines.length !== requests.length + 2) fail("PROTOCOL", `${name}: ${lines.length - 2} responses to ${requests.length} requests`);
  if (lines.at(-1) !== `end ${requests.length}`) fail("PROTOCOL", `${name}: bad trailer "${lines.at(-1).slice(0, 80)}"`);
  const responses = requests.map((r, i) => {
    const parts = lines[i + 1].split(" ");
    if (parts[0] !== String(i)) fail("PROTOCOL", `${name}: line ${i} answers "${parts[0].slice(0, 20)}"`);
    if (parts[1] === "ok" && parts.length > 2 && parts.slice(2).every((w) => WORD.test(w))) return `ok ${parts.slice(2).join(" ")}`;
    if (parts[1] === "err" && parts.length === 3 && /^[A-Z][A-Z0-9_]*$/.test(parts[2])) return `err ${parts[2]}`;
    return fail("PROTOCOL", `${name}: malformed response "${lines[i + 1].slice(0, 120)}"`);
  });
  for (const r of requests) if (!ops.has(r.op)) fail("PROTOCOL", `${name} does not declare ${r.op}`);
  return { name: head[1], ops: [...ops], responses };
}

export function runProcess(command, input, { timeout = 60000, name = command[0] } = {}) {
  const r = spawnSync(command[0], command.slice(1), { input, encoding: "utf8", timeout, maxBuffer: 2 ** 30, env: { PATH: process.env.PATH ?? "", LC_ALL: "C" } });
  if (r.error) fail("ADAPTER", `${name}: ${r.error.code === "ETIMEDOUT" ? `no answer within ${timeout} ms` : `${r.error.message}; exit ${r.status ?? r.signal}: ${(r.stderr ?? "").trim().slice(0, 400)}`}`);
  if (r.signal) fail("ADAPTER", `${name}: killed by ${r.signal}`);
  if (r.status !== 0) fail("ADAPTER", `${name}: exit ${r.status}: ${r.stderr.trim().slice(0, 400)}`);
  if (r.stderr.trim()) fail("ADAPTER", `${name}: wrote to stderr: ${r.stderr.trim().slice(0, 400)}`);
  return r.stdout;
}

/** Send `requests` in batches and return one response string per request. */
export function ask(command, requests, { batch = 5000, ...opts } = {}) {
  const out = [];
  for (let i = 0; i < requests.length; i += batch) {
    const part = requests.slice(i, i + batch);
    out.push(...decode(runProcess(command, encode(part), opts), part, opts.name ?? command[0]).responses);
  }
  return out;
}
