// Builds a candidate with the pinned `vibelang aot` and proves what came out. A candidate is accepted
// only when this harness built it from .vibe sources: a binary from elsewhere has no provenance.
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { byText, fail, sha256, sha256File } from "./util.mjs";

/** Libc calls the pinned native runtime makes. Any other import means foreign code was linked. */
const NATIVE_IMPORTS = new Set(("__libc_start_main __stack_chk_fail abort clock_gettime exit fflush fprintf fputc fputs free fwrite malloc realloc calloc memcmp memcpy memmove memset " +
  "nanosleep printf pthread_cond_broadcast pthread_cond_destroy pthread_cond_init pthread_cond_signal pthread_cond_wait pthread_create pthread_join pthread_mutex_destroy pthread_mutex_init " +
  "pthread_mutex_lock pthread_mutex_unlock putchar puts sched_yield snprintf sprintf stderr stdout strcmp strlen strncmp strtod strtoll strtol sysconf usleep vsnprintf fmod floor trunc isnan " +
  "__errno_location __printf_chk __fprintf_chk __snprintf_chk __memcpy_chk __ctype_b_loc __isoc23_strtoll __isoc23_strtol __isoc99_sscanf " +
  "__cxa_finalize __gmon_start__ _ITM_deregisterTMCloneTable _ITM_registerTMCloneTable").split(" "));
const NATIVE_LIBS = /^(libc|libm|libpthread|ld-linux[\w-]*)\.so(\.\d+)*$/;

/** Read the parts of an ELF64 little-endian file the checks need. */
export function readElf(file) {
  const b = fs.readFileSync(file);
  if (b.length < 64 || b.readUInt32BE(0) !== 0x7f454c46) return null;
  if (b[4] !== 2 || b[5] !== 1) fail("ARTIFACT", `${file} is not a 64-bit little-endian ELF`);
  const shoff = Number(b.readBigUInt64LE(40));
  const shentsize = b.readUInt16LE(58), shnum = b.readUInt16LE(60), shstr = b.readUInt16LE(62);
  const sections = [];
  for (let i = 0; i < shnum; i++) {
    const o = shoff + i * shentsize;
    sections.push({ name: b.readUInt32LE(o), type: b.readUInt32LE(o + 4), offset: Number(b.readBigUInt64LE(o + 24)), size: Number(b.readBigUInt64LE(o + 32)), link: b.readUInt32LE(o + 40), entsize: Number(b.readBigUInt64LE(o + 56)) });
  }
  const text = (sec, off) => {
    const start = sec.offset + off;
    return b.toString("latin1", start, b.indexOf(0, start));
  };
  if (!sections[shstr]) fail("ARTIFACT", `${file} has no section names`);
  for (const s of sections) s.name = text(sections[shstr], s.name);
  const imports = new Set(), defined = new Set(), needed = [];
  for (const s of sections) {
    if (s.type === 2 || s.type === 11) {
      for (let o = s.offset; o + 24 <= s.offset + s.size; o += 24) {
        const name = text(sections[s.link], b.readUInt32LE(o)).split("@")[0];
        if (!name) continue;
        (b.readUInt16LE(o + 6) === 0 ? imports : defined).add(name);
      }
    } else if (s.type === 6) {
      for (let o = s.offset; o + 16 <= s.offset + s.size; o += 16) if (b.readBigInt64LE(o) === 1n) needed.push(text(sections[s.link], Number(b.readBigUInt64LE(o + 8))));
    }
  }
  return { machine: b.readUInt16LE(18), sections: sections.map((s) => s.name), imports: [...imports].sort(byText), defined: [...defined].sort(byText), needed: needed.sort(byText), size: b.length };
}

/** Apple tools inspect a thin MH_EXECUTE product without running it. Reject
 * incomplete diagnostics and extra loaders. A Bun bundle has its own segment. */
function readMachO(file) {
  const header = Buffer.alloc(32);
  const fd = fs.openSync(file, "r");
  try {
    if (fs.readSync(fd, header) !== header.length || header.readUInt32LE() !== 0xfeedfacf || header.readUInt32LE(12) !== 2) return null;
  } finally { fs.closeSync(fd); }
  const inspect = (tool, flag) => {
    const r = spawnSync(tool, [flag, path.resolve(file)], { encoding: "utf8", timeout: 15000 });
    if (r.status !== 0 || r.stderr.trim()) fail("ARTIFACT", `cannot inspect ${file} with ${tool}`);
    return r.stdout;
  };
  const commands = inspect("/usr/bin/otool", "-l").split(/^Load command \d+$/m).slice(1);
  if (!commands.length || commands.length !== header.readUInt32LE(16)) fail("ARTIFACT", "incomplete Mach-O load commands");
  const size = fs.statSync(file).size;
  const bun = commands.some((c) => /^\s*cmd LC_SEGMENT_64$/m.test(c) && /sectname __bun\s+segname __BUN\s/.test(c));
  if (bun) return { sections: [".bun"], size };
  const needed = [], imports = [], defined = [];
  for (const c of commands) {
    const cmd = /^\s*cmd (\S+)/m.exec(c)?.[1];
    if (!cmd) fail("ARTIFACT", "missing Mach-O load command");
    if (cmd === "LC_LOAD_DYLINKER" || cmd.includes("DYLIB")) {
      const name = /^\s*name (.+) \(offset \d+\)$/m.exec(c)?.[1];
      if (!name) fail("ARTIFACT", "missing Mach-O library name");
      needed.push(name);
    }
  }
  for (const row of inspect("/usr/bin/nm", "-P").trim().split("\n")) {
    const [raw, type] = row.trim().split(/\s+/);
    if (!raw || !type) fail("ARTIFACT", "incomplete Mach-O symbol table");
    (type === "U" ? imports : defined).push(raw.replace(/^_/, ""));
  }
  return { sections: [], size, imports: imports.sort(byText), defined, needed };
}

/** What an executable is: "aot-native", "bun-standalone", or a rejection. Never a guess. */
export function identify(file) {
  const elf = readElf(file);
  const image = elf ?? (process.platform === "darwin" ? readMachO(file) : null);
  if (!image) return { kind: "unsupported", reason: "unsupported executable format" };
  if (image.sections.includes(".bun")) return { kind: "bun-standalone", size: image.size, note: "JavaScript on JavaScriptCore inside a Bun executable; not native code" };
  const apple = new Set(["__stack_chk_guard", "__stderrp", "__stdoutp", "__error"]);
  const foreign = image.imports.filter((x) => !NATIVE_IMPORTS.has(x) && (elf || !apple.has(x)));
  if (foreign.length) return { kind: "unsupported", reason: `imports outside the native runtime: ${foreign.slice(0, 8).join(", ")}` };
  const libs = image.needed.filter((x) => elf ? !NATIVE_LIBS.test(x) : !["/usr/lib/dyld", "/usr/lib/libSystem.B.dylib"].includes(x));
  if (libs.length) return { kind: "unsupported", reason: `links ${libs.join(", ")}` };
  const zig = image.defined.filter((x) => /guillotine|voltaire|zevm|^evm_|\bzig\b|__zig/i.test(x));
  if (zig.length) return { kind: "unsupported", reason: `contains baseline symbols: ${zig.slice(0, 8).join(", ")}` };
  if (!image.defined.includes("g_pool") || !image.defined.includes("main")) return { kind: "unsupported", reason: "lacks the vibelang aot native runtime" };
  return { kind: "aot-native", size: image.size, imports: image.imports };
}

const FORBIDDEN = [
  [/\bbun:ffi\b|\bdlopen\b|\bforeign\s+"c"/, "foreign function call"],
  [/\bwith\s*\{\s*type\s*:/, "import attribute that builds or embeds foreign code"],
  [/\bWebAssembly\b|\.wasm\b|\.node\b/, "WebAssembly or native addon"],
  [/\bchild_process\b|\bBun\.(spawn|spawnSync|\$)|\bworker_threads\b/, "subprocess or worker"],
  [/\beval\s*\(|\bnew\s+Function\b|\brequire\s*\(|\bimport\s*\(/, "code loaded at run time"],
  [/\bexperimental-ffi\b|\bnode:ffi\b/, "foreign function call"],
];
const HOST_IMPORTS = new Set(["node:fs"]);

export function stripComments(src) {
  return src.replace(/("(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*')|\/\/[^\n]*|\/\*[\s\S]*?\*\//g, (m, str) => str ?? " ");
}

/** Every local source the entry reaches. A `.ts` module is host I/O only and must be declared as such. */
export function sourceClosure(entry, host = []) {
  const seen = new Map();
  const visit = (file) => {
    const abs = path.resolve(file);
    if (seen.has(abs)) return;
    if (!fs.existsSync(abs)) fail("SOURCE", `${abs} does not exist`);
    const raw = fs.readFileSync(abs, "utf8");
    const src = stripComments(raw);
    const vibe = abs.endsWith(".vibe");
    if (!vibe && !host.map((h) => path.resolve(h)).includes(abs)) fail("SOURCE", `${path.basename(abs)} is not a .vibe file and is not declared as a host module`);
    for (const [re, what] of FORBIDDEN) if (re.test(src)) fail("SOURCE", `${path.basename(abs)} uses a ${what}: ${re.exec(src)[0]}`);
    seen.set(abs, { file: abs, sha256: sha256(raw), language: vibe ? "vibelang" : "typescript-host", lines: src.split("\n").filter((l) => l.trim()).length });
    for (const m of src.matchAll(/(?:\bfrom|\bimport)\s*["']([^"']+)["']/g)) {
      const spec = m[1];
      if (spec.startsWith("./") || spec.startsWith("../")) visit(path.resolve(path.dirname(abs), spec));
      else if (vibe || !HOST_IMPORTS.has(spec)) fail("SOURCE", `${path.basename(abs)} imports "${spec}"`);
    }
  };
  visit(entry);
  return [...seen.values()].sort((a, b) => byText(a.file, b.file));
}

export function checkCompiler(toolchain, compiler, expected = toolchain.vibelang) {
  if (!compiler || !fs.existsSync(compiler)) fail("TOOLCHAIN", "set VIBELANG_BINARY to the compiler built from the pinned revision (README, Toolchain)");
  const r = spawnSync(compiler, ["--version"], { encoding: "utf8", timeout: 30000 });
  const version = r.stdout?.trim().split("\n")[0];
  if (version !== expected.version) fail("TOOLCHAIN", `compiler reports "${version}", expected "${expected.version}"`);
  const info = spawnSync("go", ["version", "-m", compiler], { encoding: "utf8", timeout: 30000 });
  if (info.status !== 0) fail("TOOLCHAIN", "cannot read the compiler's Go build information (is go on PATH?)");
  const revision = /vcs\.revision=([0-9a-f]{40})/.exec(info.stdout)?.[1];
  if (revision !== expected.revision) fail("TOOLCHAIN", `compiler was built from ${revision ?? "an unrecorded revision"}, expected ${expected.revision}`);
  if (/vcs\.modified=true/.test(info.stdout)) fail("TOOLCHAIN", "compiler was built from a modified checkout");
  return { version, revision, sha256: sha256File(compiler) };
}

/** Compile `entry` ahead of time and return the verified artifact record. */
export function buildCandidate({ entry, host = [], target, out, compiler, toolchain }) {
  if (target !== "native" && target !== "bun") fail("TARGET", `unknown target "${target}"`);
  const identity = checkCompiler(toolchain, compiler);
  const sources = sourceClosure(entry, host);
  if (target === "native" && sources.some((s) => s.language !== "vibelang")) fail("SOURCE", "a native candidate must be .vibe only");
  fs.mkdirSync(path.dirname(out), { recursive: true });
  const flags = target === "native" ? ["--target=native", "--preview-native"] : ["--target=bun", "--threads", "1"];
  const emitted = `${out}.${target === "native" ? "c" : "ts"}`;
  for (const [args, what] of [[[...flags, "--emit-only", "-o", emitted], "emit"], [[...flags, "-o", out], "build"]]) {
    const r = spawnSync(compiler, ["aot", entry, ...args], { encoding: "utf8", timeout: 300000 });
    if (r.status !== 0) fail("AOT", `${what} of ${path.basename(entry)} for ${target} failed:\n${(r.stderr || r.stdout || String(r.error)).trim().slice(0, 2000)}`);
  }
  const found = identify(out);
  const want = target === "native" ? "aot-native" : "bun-standalone";
  if (found.kind !== want) fail("ARTIFACT", `${path.basename(out)} is ${found.kind}${found.reason ? ` (${found.reason})` : ""}, expected ${want}`);
  if (target === "native" && !fs.readFileSync(emitted, "utf8").startsWith("/* Generated by vibelang aot (--target=native)")) fail("ARTIFACT", "emitted C lacks the compiler's banner");
  return { artifact: out, sha256: sha256File(out), kind: found.kind, size: found.size, target, compiler: identity, emittedSha256: sha256File(emitted), sources };
}
