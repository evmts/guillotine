#!/usr/bin/env node
/** Validates evals/suite.jsonl structure, declared fixtures, and checkers. */
import fs from "node:fs";
import path from "node:path";
import { spawnSync } from "node:child_process";

const EVALS_DIR = path.dirname(new URL(import.meta.url).pathname);
const suitePath = path.join(EVALS_DIR, "suite.jsonl");
const lines = fs.readFileSync(suitePath, "utf8").split("\n").filter((l) => l.trim().length > 0);
if (lines.length === 0) {
  console.error("error: evals/suite.jsonl is empty");
  process.exit(1);
}

const ids = new Set();
for (let i = 0; i < lines.length; i += 1) {
  const c = JSON.parse(lines[i]);
  for (const field of ["id", "title", "difficulty", "fixtures", "checker", "prompt"]) {
    if (c[field] === undefined) {
      console.error(`error: suite.jsonl:${i + 1} missing required field '${field}'`);
      process.exit(1);
    }
  }
  if (ids.has(c.id)) {
    console.error(`error: duplicate eval case id '${c.id}'`);
    process.exit(1);
  }
  ids.add(c.id);
  const checkerPath = path.join(EVALS_DIR, c.checker);
  if (!fs.existsSync(checkerPath)) {
    console.error(`error: missing checker ${c.checker} for case ${c.id}`);
    process.exit(1);
  }
  const syn = spawnSync(process.execPath, ["--check", checkerPath], { encoding: "utf8" });
  if (syn.status !== 0) {
    console.error(`error: syntax error in ${c.checker}: ${syn.stderr}`);
    process.exit(1);
  }
  for (const fx of c.fixtures) {
    const fp = path.join(EVALS_DIR, fx);
    if (!fs.existsSync(fp)) {
      console.error(`error: missing fixture ${fx} for case ${c.id}`);
      process.exit(1);
    }
  }
}

console.log(`evals/validate-suite: ${ids.size} case(s) valid`);
