// Host I/O for stream adapters: stdin, stdout and the clock. No EVM logic belongs here.
import { readFileSync } from "node:fs";

/** @throws {never} */
export function readLines(): string[] {
  const text = readFileSync(0, "utf8");
  return text === "" ? [] : text.trimEnd().split("\n");
}

/** @throws {never} */
export function writeLines(lines: string[]): void {
  process.stdout.write(lines.join("\n") + "\n");
}

/** @throws {never} */
export function nanoseconds(): number {
  return Bun.nanoseconds();
}
