/**
 * Node platform edge for Guillotine's VibeLang factory & MCP modules.
 *
 * VibeLang `.vibe` files never import `node:*` directly or touch Node globals;
 * this thin `.ts` bridge wraps filesystem and bounded subprocess calls as pure
 * `Effect.Effect` programs with typed errors and secret/path sanitization.
 */
import * as Effect from "effect/Effect"
import { execFileSync } from "node:child_process"
import { existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from "node:fs"
import { dirname, join, relative, resolve } from "node:path"
import { fileURLToPath } from "node:url"

export interface HostError {
  readonly _tag: "HostError"
  readonly op: string
  readonly target: string
  readonly message: string
}

const makeHostError = (op: string, target: string, cause: unknown): HostError => ({
  _tag: "HostError",
  op,
  target,
  message: cause instanceof Error ? cause.message : String(cause)
})

export interface CommandOutput {
  readonly exitCode: number
  readonly stdout: string
  readonly stderr: string
}

const SECRET_RE =
  /(ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|smat_[A-Za-z0-9_-]{12,}|sma_[A-Za-z0-9_-]{12,}|sk-[A-Za-z0-9]{20,}|\/Users\/[A-Za-z0-9_.-]+\/)/g

/**
 * Redact tokens and host home paths before persisting reports or emitting MCP payloads.
 * @throws {never}
 */
export const sanitizeText = (text: string): string =>
  text.replace(SECRET_RE, (match) => (match.startsWith("/Users/") ? "<repo-host>/" : "<redacted>"))

/**
 * Resolve the repository root relative to `.smithers/vibelang/` or `.smithers/mcp/`.
 * @throws {never}
 */
export const defaultRepoRoot = (): string => {
  const here = dirname(fileURLToPath(import.meta.url))
  let cur = here
  for (let i = 0; i < 6; i++) {
    if (existsSync(join(cur, "build.zig")) && existsSync(join(cur, ".smithers"))) {
      return cur
    }
    const parent = dirname(cur)
    if (parent === cur) break
    cur = parent
  }
  return process.cwd()
}

/** @throws {never} */
export const getArgv = (): ReadonlyArray<string> => process.argv.slice(2)

export const writeStdout = (text: string): Effect.Effect<void, never> =>
  Effect.sync(() => {
    process.stdout.write(text)
  })

export const writeStderr = (text: string): Effect.Effect<void, never> =>
  Effect.sync(() => {
    process.stderr.write(text)
  })

export const setExitCode = (code: number): Effect.Effect<void, never> =>
  Effect.sync(() => {
    process.exitCode = code
  })

export const pathExists = (root: string, rel: string): Effect.Effect<boolean, never> =>
  Effect.sync(() => existsSync(resolve(root, rel)))

export const readText = (root: string, rel: string): Effect.Effect<string, HostError> =>
  Effect.try({
    try: () => readFileSync(resolve(root, rel), "utf8"),
    catch: (cause) => makeHostError("readText", rel, cause)
  })

export const readJson = (root: string, rel: string): Effect.Effect<unknown, HostError> =>
  Effect.try({
    try: () => JSON.parse(readFileSync(resolve(root, rel), "utf8")) as unknown,
    catch: (cause) => makeHostError("readJson", rel, cause)
  })

export const writeText = (root: string, rel: string, content: string): Effect.Effect<void, HostError> =>
  Effect.try({
    try: () => {
      const full = resolve(root, rel)
      mkdirSync(dirname(full), { recursive: true })
      writeFileSync(full, content, "utf8")
    },
    catch: (cause) => makeHostError("writeText", rel, cause)
  })

export const listDir = (root: string, rel: string): Effect.Effect<ReadonlyArray<string>, HostError> =>
  Effect.try({
    try: () => {
      const dir = resolve(root, rel)
      if (!existsSync(dir)) return []
      return readdirSync(dir).sort()
    },
    catch: (cause) => makeHostError("listDir", rel, cause)
  })

export const listFilesRecursive = (
  root: string,
  rel: string,
  suffix?: string
): Effect.Effect<ReadonlyArray<string>, HostError> =>
  Effect.try({
    try: () => {
      const base = resolve(root, rel)
      if (!existsSync(base)) return []
      const out: Array<string> = []
      const skip = new Set(["node_modules", ".git", ".jj", ".zig-cache", "zig-out", "target", ".lake", "cache"])
      const walk = (dir: string): void => {
        for (const name of readdirSync(dir).sort()) {
          if (skip.has(name)) continue
          const full = join(dir, name)
          const st = statSync(full)
          if (st.isDirectory()) {
            walk(full)
          } else if (st.isFile() && (!suffix || name.endsWith(suffix))) {
            out.push(relative(root, full).replaceAll("\\", "/"))
          }
        }
      }
      walk(base)
      return out
    },
    catch: (cause) => makeHostError("listFilesRecursive", rel, cause)
  })

export const runCommand = (
  root: string,
  bin: string,
  args: ReadonlyArray<string>,
  timeoutMs = 60_000
): Effect.Effect<CommandOutput, never> =>
  Effect.sync(() => {
    const env = { ...process.env }
    delete env["SDKROOT"]
    const home = env["HOME"] ?? ""
    const extraPaths = [
      `${home}/.zvm/0.17.1`,
      `${home}/.uphill/bin`,
      `${home}/.bun/bin`,
      `${home}/.local/bin`
    ].filter((p) => p.length > 1)
    env["PATH"] = [...extraPaths, env["PATH"] ?? ""].join(":")

    try {
      const stdout = execFileSync(bin, [...args], {
        cwd: root,
        env,
        timeout: timeoutMs,
        encoding: "utf8",
        maxBuffer: 8 * 1024 * 1024,
        stdio: ["ignore", "pipe", "pipe"]
      })
      return { exitCode: 0, stdout: sanitizeText(stdout), stderr: "" }
    } catch (err: unknown) {
      const e = err as { status?: number; stdout?: string; stderr?: string; message?: string }
      return {
        exitCode: typeof e.status === "number" ? e.status : 1,
        stdout: sanitizeText(String(e.stdout ?? "")),
        stderr: sanitizeText(String(e.stderr ?? e.message ?? ""))
      }
    }
  })

/** @throws {never} */
export const stringifyJson = (value: unknown): string => `${JSON.stringify(value, null, 2)}\n`

/** @throws {never} */
export const parseJsonSafe = (raw: string): unknown | undefined => {
  try {
    return JSON.parse(raw) as unknown
  } catch {
    return undefined
  }
}
