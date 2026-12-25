import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
/** The repository that holds ports/vibelang/parity. */
export const REPO = path.resolve(ROOT, "../../..");

export const sha256 = (data) => createHash("sha256").update(data).digest("hex");
export const sha256File = (file) => sha256(fs.readFileSync(file));
/** The object id git gives a file's content. It ties a worktree file to the baseline tree. */
export const gitBlob = (data) => createHash("sha1").update(`blob ${data.length}\0`).update(data).digest("hex");
export const readJson = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
export const byText = (a, b) => (a < b ? -1 : a > b ? 1 : 0);

/** JSON with sorted keys, so equal values have equal digests. */
export function canonical(value) {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (value && typeof value === "object")
    return `{${Object.keys(value).sort(byText).filter((k) => value[k] !== undefined).map((k) => `${JSON.stringify(k)}:${canonical(value[k])}`).join(",")}}`;
  return JSON.stringify(value);
}

export function writeJson(file, value) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, `${JSON.stringify(value, null, 2)}\n`);
}

/** A failure the harness reports as a verdict, not a crash. Exit code 1. */
export class ParityError extends Error {
  constructor(code, message) {
    super(`${code}: ${message}`);
    this.code = code;
  }
}
export const fail = (code, message) => { throw new ParityError(code, message); };

export function requireKeys(value, required, optional, where) {
  if (!value || typeof value !== "object" || Array.isArray(value)) fail("SCHEMA", `${where} must be an object`);
  for (const k of required) if (!(k in value)) fail("SCHEMA", `${where} lacks "${k}"`);
  for (const k of Object.keys(value)) if (!required.includes(k) && !optional.includes(k)) fail("SCHEMA", `${where} has unknown key "${k}"`);
}
/** A repository-relative path that cannot leave the repository. */
export function repoPath(rel, where) {
  if (typeof rel !== "string" || !rel || path.isAbsolute(rel) || rel.split("/").includes("..")) fail("PATH", `${where}: "${rel}" is not a path inside the repository`);
  return path.join(REPO, rel);
}
