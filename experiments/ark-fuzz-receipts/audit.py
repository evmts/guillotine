#!/usr/bin/env python3
"""Local-only subject map and reported-evidence reducer; not a test runner."""

import argparse
from dataclasses import dataclass
import json
from pathlib import Path
import re
import tomllib


BASE = "b3ceefa75f953820689e2cd2aa8bbbe917d2c387"
MANIFEST = "lib/ark/fuzz/Cargo.toml"
CI = ".github/workflows/fuzz.yml"
SOURCES = (
    "Cargo.toml", MANIFEST, "lib/ark/Cargo.toml", "lib/ark/src/lib.rs",
    CI, "build.zig", "lib/bn254.zig", "lib/voltaire/Cargo.toml",
    "lib/voltaire/build.zig", "lib/voltaire/lib/build.zig",
    "lib/voltaire/lib/bn254.zig",
)


def source_map(root):
    """Pin-specific source anchors, not a general Cargo/Zig/Actions parser."""
    texts = {p: (root / p).read_text(encoding="utf-8") for p in SOURCES}
    outer, fuzz, parent, portable = (
        tomllib.loads(texts[p]) for p in
        ("Cargo.toml", MANIFEST, "lib/ark/Cargo.toml", "lib/voltaire/Cargo.toml")
    )
    (binary,) = fuzz["bin"]
    workspace = outer["workspace"]["members"]
    command = "cargo test --locked -p bn254_wrapper -- --nocapture"
    cli_lines = re.findall(r"(?m)^\s*run: (cargo test[^\n]+)$", texts[CI])
    checks = {
        "nested unpublished binary": (
            fuzz["package"]["publish"] is False
            and fuzz["package"]["metadata"]["cargo-fuzz"] is True
            and fuzz["workspace"]["members"] == ["."]
            and fuzz["dependencies"]["bn254_wrapper"]["path"] == ".."
            and binary["name"] == "bn254_bls_ffi"
            and binary["path"] == "fuzz_targets/bn254_bls_ffi.rs"
            and binary["test"] is False
        ),
        "parent-only workspace command": (
            "lib/ark" in workspace and "lib/ark/fuzz" not in workspace
            and parent["package"]["name"] == "bn254_wrapper"
            and command in cli_lines and MANIFEST not in texts[CI]
            and binary["name"] not in texts[CI]
        ),
        "shared implementation": (
            '#[path = "../../voltaire/src/crypto/bn254_wrapper.rs"]'
            in texts["lib/ark/src/lib.rs"]
        ),
        "root runtime wiring": (
            'b.dependency("voltaire", ' in texts["build.zig"]
            and "Bn254Lib.createBn254Library" in texts["build.zig"]
            and 'if (target.result.cpu.arch.isWasm()) return null;' in texts["lib/bn254.zig"]
            and '"libbn254_wrapper.a"' in texts["lib/bn254.zig"]
            and 'b.step("test-precompiles",' in texts["build.zig"]
        ),
        "separate portable recipe": (
            portable["lib"]["name"] == "crypto_wrappers"
            and "ark-bls12-381" in portable["dependencies"]
            and portable["features"]["portable"] == ["tiny-keccak"]
            and "lib_build.createCargoBuildStep(b, optimize, target)" in texts["lib/voltaire/build.zig"]
            and all('cargo_build.addArg("' + x + '");' in texts["lib/voltaire/lib/build.zig"]
                    for x in ("wasm32-unknown-unknown", "--no-default-features", "--features", "portable"))
            and "wasm32-unknown-unknown/{s}/libcrypto_wrappers.a" in texts["lib/voltaire/lib/bn254.zig"]
        ),
    }
    unmatched = [k for k, okay in checks.items() if not okay]
    if unmatched:
        raise ValueError("source map drift: " + ", ".join(unmatched))
    return {
        "source_map_base": BASE,
        "declared_fuzz_subject": MANIFEST + "#" + binary["name"],
        "configured_parent_job": command,
        "shared_source": "lib/voltaire/src/crypto/bn254_wrapper.rs",
        "wasm_recipe": "lib/voltaire/Cargo.toml#crypto_wrappers wasm32-unknown-unknown portable",
        "asserts_execution": False,
    }


@dataclass(frozen=True)
class Case:
    revision: str
    entrypoint: str
    target: str
    config: str
    fixture_set: str

    def __post_init__(self):
        if not isinstance(self.revision, str) or not re.fullmatch("[0-9a-f]{40}", self.revision):
            raise ValueError("revision must be a full source SHA")
        if not all(isinstance(v, str) and v and v == v.strip()
                   for v in (self.entrypoint, self.target, self.config, self.fixture_set)):
            raise ValueError("entrypoint, target, config and fixture_set must be nonempty exact identifiers")


@dataclass(frozen=True)
class Receipt:
    """One producer report for one case, without merging partial reports."""
    case: Case
    build: str
    fixtures: str

    def __post_init__(self):
        if self.build not in ("pass", "fail", "unrecorded"):
            raise ValueError("invalid build status")
        if self.fixtures not in ("pass", "fail", "unrecorded"):
            raise ValueError("invalid fixture status")
        if self.fixtures != "unrecorded" and self.build != "pass":
            raise ValueError("fixture report must include its successful build")

    @property
    def status(self):
        if self.build == "fail":
            return "BUILD_FAILED_REPORTED"
        if self.fixtures == "fail":
            return "FIXTURE_FAILED_REPORTED"
        if self.fixtures == "pass":
            return "FIXTURE_PASS_REPORTED"
        if self.build == "pass":
            return "BUILT_ONLY"
        return "UNRECORDED"


def verdict(statuses):
    if len(statuses) > 1:
        return "CONFLICT"
    return next(iter(statuses), "UNRECORDED")


def scan(cases, receipts):
    """Exact-filter each requested row independently (reference, not upstream)."""
    return [verdict({r.status for r in receipts if r.case == key}) for key in cases]


def index(cases, receipts):
    """Stream reports, retaining only distinct statuses for requested cases."""
    hits = {key: set() for key in cases}
    for row in receipts:
        bucket = hits.get(row.case)
        if bucket is not None:
            bucket.add(row.status)
    return [verdict(hits[key]) for key in cases]


def reduce_json(document):
    cases = [Case(**c) for c in document["cases"]]
    receipts = (Receipt(Case(**r["case"]), r["build"], r["fixtures"])
                for r in document["receipts"])
    return index(cases, receipts)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sources", type=Path)
    parser.add_argument("--reports", type=Path)
    args = parser.parse_args()
    if not (args.sources or args.reports):
        parser.error("provide --sources and/or --reports")
    result = {}
    if args.sources:
        result["source"] = source_map(args.sources)
    if args.reports:
        doc = json.loads(args.reports.read_text(encoding="utf-8"))
        result["reported_statuses"] = reduce_json(doc)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
