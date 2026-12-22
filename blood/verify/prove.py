#!/usr/bin/env python3
"""Build the Blood library once, run both verifiers on its IR, and pin the result.

`--out` must not exist. Only a complete pass writes `ir_pins.json` there, next to
a copy of the library that was built with the proved IR. See WORDS.md.
"""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

import verify_ir as v

HERE = Path(__file__).resolve().parent
PACKAGE = HERE.parent
VERIFIERS = ("prove.py", "verify_ir.py", "verify_words.py")
TOOLS = ("blood", "cc", "opt", "z3")
WORD_PASSES = "sroa,instcombine,simplifycfg"
# Listed here, not imported, so that dropping a specification fails the run.
IR_FUNCTIONS = {"memory_gas_cost", "word_count"}
WORD_FUNCTIONS = {
    "word_add", "word_sub", "word_lt", "word_and", "word_or", "word_xor", "word_not", "word_is_zero", "word_is_negative",
}  # fmt: skip


def run(command: list, cwd: Path | None = None) -> None:
    subprocess.run([str(part) for part in command], check=True, cwd=cwd)


def require(condition: bool, message: str) -> None:
    if not condition:
        raise v.Reject(message)


def check_hash(path: Path, sha256: str) -> None:
    require(v.artifact(path)["sha256"] == sha256, f"{path.name} does not match its reported hash")


def built(item: dict, out: Path) -> Path:
    """Returns a build output after checking that this run wrote it."""
    path = Path(item["path"]).resolve()
    require(path.is_relative_to(out), f"{path.name} is outside the output directory")
    check_hash(path, item["sha256"])
    return path


def raw_inputs(build: dict, out: Path, opt: str) -> tuple[list[str], dict]:
    """Checks the modules behind the raw IR. Returns their hashes and the linker's pin, if it ran."""
    for item in build["raw_inputs"]:
        built(item, out)
    hashes = [item["sha256"] for item in build["raw_inputs"]]
    link = build["link"]
    require(hashes != [] and hashes == sorted(set(hashes)), "the raw modules are missing, repeated or out of order")
    if len(hashes) == 1:
        require(link is None and hashes[0] == build["raw_ir"]["sha256"], "the raw IR is not the captured module")
        return hashes, {}
    require(link is not None, "the raw modules were not linked")
    linker = Path(opt).with_name("llvm-link")
    require(link["path"] == str(linker), "llvm-link is not the one next to opt")
    check_hash(linker, link["sha256"])
    return hashes, {"llvm-link": {"sha256": link["sha256"], "version": link["version"]}}


def snapshot(tools: dict[str, str]) -> dict:
    return {
        "sources": v.digest(v.package_sources(PACKAGE), PACKAGE),
        "verifiers": v.digest([HERE / name for name in VERIFIERS], HERE),
        "tools": {name: v.artifact(Path(path))["sha256"] for name, path in tools.items()},
    }


def functions(report: dict, expected: set[str], symbol_key: str, refuted_key: str) -> dict:
    """Checks that every expected function and its negative tests passed. Returns the pins."""
    require(report["passed"] is True and "error" not in report, "a verifier report did not pass")
    require(report["functions"].keys() == expected, "a verifier report has missing or unexpected functions")
    pins = {}
    for name, entry in sorted(report["functions"].items()):
        require(entry["proved"] is True and entry.get("passed", True) is True, f"{name} is not proved")
        require("error" not in entry, f"{name} has an error")
        symbol, mutants = entry[symbol_key], entry["mutants"]
        require(re.fullmatch(v.MANGLED.format(name=name), symbol) is not None, f"{name} has the wrong symbol")
        require(mutants[refuted_key] > 0 and mutants["survived"] == [], f"{name} failed its mutant tests")
        counts = {"refuted": mutants[refuted_key], "rejected": mutants.get("rejected", 0), "survived": 0}
        extra = {key: entry[key] for key in ("limit", "external_bodies") if key in entry}
        pins[name] = {"symbol": symbol, **extra, "mutants": counts}
    return pins


def prove(args: argparse.Namespace) -> None:
    out = args.out.resolve()
    out.mkdir()
    tools = {name: v.tool(getattr(args, name)) for name in TOOLS}
    before = snapshot(tools)
    solver = ["--z3", tools["z3"], "--timeout", args.timeout]

    ir, ir_json = out / "guillotine.ll", out / "verify_ir.json"
    compilers = [part for name in ("blood", "cc", "opt") for part in (f"--{name}", tools[name])]
    command = [sys.executable, HERE / "verify_ir.py", ir, "--build", PACKAGE, "--mutants", "--report", ir_json]
    run([*command, *compilers, *solver])
    ir_report = json.loads(ir_json.read_text())
    ir_pins = functions(ir_report, IR_FUNCTIONS, "name", "killed")
    build = ir_report["build"]
    require(build["sources"] == before["sources"], "the sources changed before the build")
    require(ir_report["verifier_sha256"] == before["verifiers"]["verify_ir.py"], "verify_ir.py changed")

    raw = built(build["raw_ir"], out)
    words, words_json = out / "words.ll", out / "verify_words.json"
    # A relative input name keeps the build directory out of the normalized IR.
    run([tools["opt"], "-S", f"-passes={WORD_PASSES}", raw.name, "-o", words], cwd=raw.parent)
    run([sys.executable, HERE / "verify_words.py", words, "--mutants", "--report", words_json, *solver])
    words_report = json.loads(words_json.read_text())
    word_pins = functions(words_report, WORD_FUNCTIONS, "symbol", "refuted")

    built(build["raw_ir"], out)
    input_hashes, linker = raw_inputs(build, out, tools["opt"])
    library = built(build["library"], out)
    check_hash(ir, ir_report["ir_sha256"])
    check_hash(words, words_report["ir_sha256"])
    require(snapshot(tools) == before, "the sources, verifiers or tools changed during the run")

    versions = {**build["versions"], "z3": ir_report["solver"]}
    pins = {
        "sources": before["sources"],
        "verifiers": before["verifiers"],
        "tools": {
            # clang prints its install directory, which can be a personal path.
            name: {"sha256": before["tools"][name], "version": re.sub(r"\n?InstalledDir:.*", "", versions[name])}
            for name in TOOLS
        }
        | linker,
        "inherited_blood_variables": build["inherited_blood_variables"],
        "raw_inputs_sha256": input_hashes,
        "raw_ir_sha256": build["raw_ir"]["sha256"],
        "library": {"file": library.name, "sha256": build["library"]["sha256"]},
        "verify_ir": {"passes": v.PASSES, "ir_sha256": ir_report["ir_sha256"], "functions": ir_pins},
        "verify_words": {"passes": WORD_PASSES, "ir_sha256": words_report["ir_sha256"], "functions": word_pins},
    }
    text = json.dumps(pins, indent=2) + "\n"
    private = {str(out), str(PACKAGE.parent), str(Path.home())} - {"/"}
    require(not any(path in text for path in private), "the pins contain a local path")

    copied = out / library.name
    shutil.copyfile(library, copied)
    check_hash(copied, build["library"]["sha256"])
    (out / "ir_pins.json").write_text(text)
    print(f"PASSED: {len(ir_pins)} + {len(word_pins)} functions, pinned in {out / 'ir_pins.json'}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, required=True, help="new directory for the pins, library, IR and reports")
    parser.add_argument("--blood", default="blood", help="Blood compiler")
    parser.add_argument("--cc", default="/usr/bin/clang", help="C compiler that Blood runs")
    default_opt = v.HOMEBREW_OPT if Path(v.HOMEBREW_OPT).exists() else "opt"
    parser.add_argument("--opt", default=default_opt, help="LLVM opt used for both normalizations")
    parser.add_argument("--z3", default="z3", help="Z3 binary")
    parser.add_argument("--timeout", type=int, default=120, help="seconds per solver query")
    args = parser.parse_args(argv)
    try:
        prove(args)
    except KeyError as error:
        print(f"FAIL: a report lacks {error}", file=sys.stderr)
    except (v.Reject, OSError, subprocess.CalledProcessError, AttributeError, TypeError, ValueError) as error:
        print(f"FAIL: {error}", file=sys.stderr)
    else:
        return 0
    return 1


if __name__ == "__main__":
    sys.exit(main())
