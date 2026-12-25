// A memory snapshot is the complete state of an instance only while the module has
// no other mutable state. This reads the binary to make sure that stays true.
import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { test } from "node:test";
import { path } from "./helpers.mjs";

const file = path("../dist/ckzg.wasm");
const skip = existsSync(file) ? false : "dist/ckzg.wasm is not built";
const SECTION = { global: 6, data: 11 };

function sections(binary) {
  const found = new Map();
  let position = 8;
  while (position < binary.length) {
    const id = binary[position++];
    const [size, start] = unsigned(binary, position);
    found.set(id, binary.subarray(start, start + size));
    position = start + size;
  }
  return found;
}

function unsigned(binary, position) {
  let value = 0;
  let shift = 0;
  let byte;
  do {
    byte = binary[position++];
    value |= (byte & 0x7f) << shift;
    shift += 7;
  } while (byte & 0x80);
  return [value >>> 0, position];
}

test("the stack pointer is the only mutable state outside linear memory", { skip }, () => {
  const parts = sections(readFileSync(file));
  const globals = parts.get(SECTION.global);
  const [count, start] = unsigned(globals, 0);
  assert.equal(count, 1);
  const [I32, MUTABLE, I32_CONST] = [0x7f, 1, 0x41];
  assert.deepEqual([...globals.subarray(start, start + 3)], [I32, MUTABLE, I32_CONST]);

  // The stack ends where static data begins, so an overflow traps at address 0.
  const [stackTop] = unsigned(globals, start + 3);
  const data = parts.get(SECTION.data);
  const [segments, first] = unsigned(data, 0);
  assert.equal(segments, 1);
  assert.deepEqual([...data.subarray(first, first + 2)], [0, I32_CONST]);
  assert.equal(unsigned(data, first + 2)[0], stackTop);
});

test("the module asks its host for nothing", { skip }, () => {
  assert.deepEqual(WebAssembly.Module.imports(new WebAssembly.Module(readFileSync(file))), []);
});
