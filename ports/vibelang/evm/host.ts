// What the command line entry needs from the process. Platform code, which a .vibe
// file does not use directly; `vibelang aot` lowers neither Effect's platform
// services nor VibeLang's `module` blocks, so it lives in a .ts file.

import { readFileSync, writeSync } from "node:fs"

let opened = new Uint8Array(0)

/** @throws {never} */
export function argument(i: number, out: Uint8Array): number {
  const text = process.argv[i + 2]
  if (text === undefined) return -1
  const bytes = Buffer.from(text)
  if (bytes.length > out.length) return -1
  out.set(bytes)
  return bytes.length
}

// The size of the file, or -1 when it cannot be read; the reason goes to stderr.
/** @throws {never} */
export function openFile(path: Uint8Array): number {
  try {
    opened = new Uint8Array(readFileSync(Buffer.from(path)))
    return opened.length
  } catch (e) {
    console.error(String(e))
    return -1
  }
}

/** @throws {never} */
export function readFile(out: Uint8Array): void { out.set(opened) }

/** @throws {never} */
export function writeTo(fd: number, bytes: Uint8Array): void {
  let at = 0
  while (at < bytes.length) at += writeSync(fd, bytes, at)
}

/** @throws {never} */
export function clock(): number { return Bun.nanoseconds() }
/** @throws {never} */
export function leave(code: number): void { process.exitCode = code }
