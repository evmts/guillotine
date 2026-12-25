// Just enough WASI preview 1 to run the TinyGo runner in a page or in Node:
// arguments, a clock, stdout and stderr. Everything else reports "not supported".
export async function runWasi(module, args) {
  let memory, out = "", err = "";
  const text = new TextEncoder(), argv = ["runner", ...args].map((a) => text.encode(a + "\0"));
  const view = () => new DataView(memory.buffer);
  class Exit extends Error { constructor(code) { super(`exit ${code}`); this.code = code; } }
  const known = {
    args_sizes_get(count, size) { view().setUint32(count, argv.length, true); view().setUint32(size, argv.reduce((n, a) => n + a.length, 0), true); return 0; },
    args_get(list, at) { for (const a of argv) { view().setUint32(list, at, true); new Uint8Array(memory.buffer).set(a, at); list += 4; at += a.length; } return 0; },
    environ_sizes_get(count, size) { view().setUint32(count, 0, true); view().setUint32(size, 0, true); return 0; },
    environ_get: () => 0,
    fd_prestat_get: () => 8, // EBADF: no preopened directories
    clock_time_get(_, __, at) { view().setBigUint64(at, BigInt(Math.round(performance.now() * 1e6)), true); return 0; },
    fd_write(fd, list, n, written) {
      let total = 0;
      for (let i = 0; i < n; i++) {
        const at = view().getUint32(list + 8 * i, true), len = view().getUint32(list + 8 * i + 4, true);
        const s = new TextDecoder().decode(new Uint8Array(memory.buffer, at, len));
        if (fd === 1) out += s; else err += s;
        total += len;
      }
      view().setUint32(written, total, true);
      return 0;
    },
    random_get(at, n) { crypto.getRandomValues(new Uint8Array(memory.buffer, at, n)); return 0; },
    proc_exit(code) { throw new Exit(code); },
  };
  const imports = Object.fromEntries(WebAssembly.Module.imports(module).map((i) => [i.name, known[i.name] ?? (() => 52)]));
  const { exports } = await WebAssembly.instantiate(module, { wasi_snapshot_preview1: imports });
  memory = exports.memory;
  let code = 0;
  try { exports._start(); } catch (e) { if (!(e instanceof Exit)) throw new Error(`${e.message}: ${out}${err}`); code = e.code; }
  if (code) throw new Error(err.trim() || `exit ${code}`);
  return out;
}
