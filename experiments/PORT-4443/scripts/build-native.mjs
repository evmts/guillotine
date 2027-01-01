// Builds two Node-API addons from the vendored c-kzg sources:
//   dist/baseline.node  today's binding (bindings/node.js/src/kzg.cxx), unmodified
//   dist/async.node     native/async_addon.cc, the best improvement in the same stack
//
//   node scripts/build-native.mjs --ckzg <c-kzg-4844> --addon-api <node-addon-api dir> [--out dist]
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdirSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";

const here = dirname(fileURLToPath(import.meta.url));
const { values } = parseArgs({
  options: {
    ckzg: { type: "string" },
    "addon-api": { type: "string" },
    headers: { type: "string", default: resolve(dirname(process.execPath), "..", "include", "node") },
    out: { type: "string", default: join(here, "..", "dist") },
  },
});
if (!values.ckzg || !values["addon-api"]) {
  console.error("--ckzg and --addon-api are required");
  process.exit(2);
}
const ckzg = resolve(values.ckzg);
const out = resolve(values.out);
mkdirSync(out, { recursive: true });

function compile(command, args) {
  const run = spawnSync(command, args, { stdio: "inherit" });
  if (run.error) throw run.error;
  if (run.status !== 0) process.exit(run.status ?? 1);
}

// The same definitions and optimisation level as binding.gyp and node-gyp's Release build.
const common = ["-O3", "-fPIC", "-D__BLST_PORTABLE__", "-I", join(ckzg, "src"), "-I", join(ckzg, "blst", "bindings")];
const objects = {
  blst: ["cc", join(ckzg, "blst", "src", "server.c")],
  assembly: ["cc", join(ckzg, "blst", "build", "assembly.S")],
  ckzg: ["cc", join(ckzg, "src", "ckzg.c"), "-Wno-missing-braces"],
};
for (const [name, [compiler, source, ...flags]] of Object.entries(objects)) {
  compile(compiler, [...common, ...flags, "-c", source, "-o", join(out, `${name}.o`)]);
}
const addons = {
  baseline: join(ckzg, "bindings", "node.js", "src", "kzg.cxx"),
  async: join(here, "..", "native", "async_addon.cc"),
};
for (const [name, source] of Object.entries(addons)) {
  compile("c++", [
    ...common, "-std=c++17", "-fexceptions", "-DNAPI_CPP_EXCEPTIONS", "-shared",
    "-I", resolve(values["addon-api"]), "-I", values.headers,
    source, ...Object.keys(objects).map((object) => join(out, `${object}.o`)),
    "-o", join(out, `${name}.node`),
  ]);
}
copyFileSync(join(ckzg, "src", "trusted_setup.txt"), join(out, "trusted_setup.txt"));
console.log(`built ${Object.keys(addons).map((name) => join(out, `${name}.node`)).join(" ")}`);
