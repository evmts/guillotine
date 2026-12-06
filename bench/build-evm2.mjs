#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import {
  currentHost, evm2Profile, evm2Rustflags, evm2Variants, fileSha256, pairBinaries, verifyCargoDispatch,
  verifyReleaseProfile, verifyRustc,
} from "./evm2.mjs";

const [suite = "both", extra] = process.argv.slice(2);
if (extra || !["both", "compare", "blocks"].includes(suite)) {
  throw new Error("Usage: node bench/build-evm2.mjs [both|compare|blocks]");
}
const suites = {
  compare: { crate: "compare/runners/rust-evm2", binDir: "compare/bin", name: "compare-evm2" },
  blocks: { crate: "blocks/runners/evm2", binDir: "blocks/bin", name: "blocks-evm2" },
};

function build(suite, runner, spec) {
  const crate = resolve(import.meta.dirname, runner.crate);
  const manifest = join(crate, "Cargo.toml");
  const target = join(crate, "target", spec.toolchain);
  const env = { ...process.env, EVM2_DISPATCH_BACKEND: spec.selection, RUSTFLAGS: evm2Rustflags };
  for (const key of Object.keys(env)) {
    if (key.startsWith("CARGO_PROFILE_RELEASE_") || key.startsWith("CARGO_TARGET_") ||
        ["CARGO_ENCODED_RUSTFLAGS", "RUSTC", "RUSTC_BOOTSTRAP", "RUSTC_WRAPPER", "RUSTC_WORKSPACE_WRAPPER",
          "RUSTUP_TOOLCHAIN", "CARGO_BUILD_TARGET", "CARGO_BUILD_RUSTC", "CARGO_BUILD_RUSTC_WRAPPER",
          "CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER"].includes(key)) delete env[key];
  }
  const run = (args) => execFileSync("rustup", ["run", spec.toolchain, ...args], {
    encoding: "utf8", env, maxBuffer: 64 * 1024 * 1024, stdio: ["ignore", "pipe", "inherit"],
  });

  // Bind Cargo to the selected rustc even when a user's Cargo config names a different compiler.
  const compiler = execFileSync("rustup", ["which", "--toolchain", spec.toolchain, "rustc"], {
    encoding: "utf8", env, stdio: ["ignore", "pipe", "inherit"],
  }).trim();
  Object.assign(env, { RUSTC: compiler, RUSTC_WRAPPER: "", RUSTC_WORKSPACE_WRAPPER: "" });
  const rustc = run([compiler, "-Vv"]);
  verifyRustc(rustc, spec);
  const hostTarget = rustc.match(/^host: (.+)$/m)?.[1];
  if (!hostTarget) throw new Error("rustc did not identify its native target");
  const nativeTargetCfgs = run([compiler, "--print", "cfg", "-C", "target-cpu=native"]).trim().split("\n");
  const metadata = JSON.parse(run(["cargo", "metadata", "--locked", "--format-version", "1", "--manifest-path", manifest]));
  const featureArgs = spec.variant === "nightly" ? ["--features", "nightly"] : [];
  const messages = run([
    "cargo", "build", "--locked", "--release", "--no-default-features", ...featureArgs, "--manifest-path", manifest,
    "--target", hostTarget, "--target-dir", target, "--message-format=json-render-diagnostics",
    "--config", "profile.release.opt-level=3", "--config", 'profile.release.lto="fat"',
    "--config", "profile.release.codegen-units=1", "--config", 'profile.release.panic="abort"',
  ]).trim().split("\n").map((line) => JSON.parse(line));
  const cfgs = verifyCargoDispatch(metadata, messages, spec);
  // lto, codegen-units and panic do not appear in Cargo's JSON; they rely on the --config flags above.
  const cargoProfile = verifyReleaseProfile(metadata, messages, runner.name, spec);
  const artifacts = messages.filter((msg) =>
    msg.reason === "compiler-artifact" && msg.target.name === runner.name && msg.executable);
  if (artifacts.length !== 1) throw new Error(`${runner.name}: expected exactly one Cargo executable`);
  const receipt = {
    suite,
    variant: spec.variant,
    toolchain: spec.toolchain,
    rustc: rustc.trim(),
    evm2_rev: spec.rev,
    dispatch_selection: spec.selection,
    cargo_cfgs: cfgs,
    rustflags: evm2Rustflags,
    profile: evm2Profile,
    cargo_profile: cargoProfile,
    native_target_cfgs: nativeTargetCfgs,
    host: currentHost(),
    built_at: new Date().toISOString(),
    binary_sha256: fileSha256(artifacts[0].executable),
    cargo_lock_sha256: fileSha256(join(crate, "Cargo.lock")),
  };
  mkdirSync(dirname(spec.bin), { recursive: true });
  const suffix = `.${process.pid}.tmp`;
  copyFileSync(artifacts[0].executable, spec.bin + suffix);
  writeFileSync(spec.bin + ".json" + suffix, JSON.stringify(receipt, null, 2) + "\n");
  renameSync(spec.bin + suffix, spec.bin);
  renameSync(spec.bin + ".json" + suffix, spec.bin + ".json");
  console.log(`${spec.label} (${spec.cfg}): ${spec.bin} [${receipt.binary_sha256}]`);
}

for (const name of suite === "both" ? Object.keys(suites) : [suite]) {
  const runner = suites[name];
  for (const spec of pairBinaries(name, resolve(import.meta.dirname, runner.binDir))) {
    try {
      build(name, runner, spec);
    } catch (error) {
      console.error(`${name} / ${spec.label}: ${error.message}`);
      process.exitCode = 1;
    }
  }
}
