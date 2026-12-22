"""Tests for prove.py. Run: python3 -m unittest blood/verify/test_prove.py

`FakeTools` stands in for the verifiers and `opt`, so these tests check only how
prove.py joins, checks and pins their results. They need no Blood, LLVM or Z3.
"""

import contextlib
import copy
import hashlib
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import prove as p  # noqa: E402
import verify_words as w  # noqa: E402

LIBRARY = "libguillotine_blood.dylib"


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def symbol(name):
    return f"blood$guillotine_guillotine.{name}${'0123456789abcdef' * 2}"


class FakeTools:
    """Writes the files each command would write. Hooks edit the reports or files first."""

    def __init__(self, package):
        self.package = package
        self.commands = []
        self.linker = None  # Set to a path to report a split build.
        self.edit_ir = self.edit_words = self.after_words = lambda *_: None

    def __call__(self, command, cwd=None):
        command = [str(part) for part in command]
        self.commands.append((command, cwd))
        if command[1].endswith("verify_ir.py"):
            self.verify_ir(command)
        elif command[1].endswith("verify_words.py"):
            self.verify_words(command)
        else:
            source = Path(cwd) / command[command.index("-o") - 1]
            Path(command[-1]).write_text("words of " + source.read_text())

    def verify_ir(self, command):
        ir = Path(command[2])
        work = ir.parent / "guillotine.ll.build-1"
        work.mkdir()
        files = {"raw_ir": work / "raw.ll", "library": work / LIBRARY}
        for name, path in files.items():
            path.write_text(name)
        modules = []
        for index, text in enumerate(["first", "second"] if self.linker else ["raw_ir"]):
            modules.append(work / f"module-{index}.ll")
            modules[-1].write_text(text)
        modules.sort(key=sha)
        link = {"path": str(self.linker), "sha256": sha(self.linker), "version": "LLVM 1"} if self.linker else None
        ir.write_text("normalized")
        functions = {
            name: {
                "proved": True,
                "limit": 7,
                "name": symbol(name),
                "external_bodies": ["blood$std.saturating_add"],
                "mutants": {"killed": 3, "survived": []},
            }
            for name in p.IR_FUNCTIONS
        }
        report = {
            "passed": True,
            "verifier_sha256": sha(p.HERE / "verify_ir.py"),
            "ir_sha256": sha(ir),
            "solver": "Z3 1",
            "functions": functions,
            "build": {
                "sources": p.v.digest(p.v.package_sources(self.package), self.package),
                "inherited_blood_variables": [],
                "raw_inputs": [{"path": str(path), "sha256": sha(path)} for path in modules],
                "link": link,
                "versions": {"blood": "blood 1", "cc": f"clang 1\nInstalledDir: {work}", "opt": "LLVM 1"},
                **{name: {"path": str(path), "sha256": sha(path)} for name, path in files.items()},
            },
        }
        self.edit_ir(report)
        Path(command[command.index("--report") + 1]).write_text(json.dumps(report))

    def verify_words(self, command):
        ir = Path(command[2])
        functions = {
            name: {
                "proved": True,
                "passed": True,
                "symbol": symbol(name),
                "mutants": {"refuted": 5, "rejected": 1, "survived": []},
            }
            for name in p.WORD_FUNCTIONS
        }
        report = {"passed": True, "ir": str(ir), "ir_sha256": sha(ir), "solver": "Z3 1", "functions": functions}
        self.edit_words(report)
        Path(command[command.index("--report") + 1]).write_text(json.dumps(report))
        self.after_words(ir.parent)


class ProveTest(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        self.package = self.root / "package"
        (self.package / "src").mkdir(parents=True)
        (self.package / "package.blood").write_text("package")
        self.source = self.package / "src" / "word.blood"
        self.source.write_text("source")
        self.options = []
        for name in p.TOOLS:
            path = self.root / name
            path.write_text(name)
            path.chmod(0o755)
            self.options += [f"--{name}", str(path)]
        self.out = self.root / "out"
        self.tools = FakeTools(self.package)

    def run_main(self):
        errors = io.StringIO()
        with (
            mock.patch.object(p, "PACKAGE", self.package),
            mock.patch.object(p, "run", self.tools),
            contextlib.redirect_stdout(io.StringIO()),
            contextlib.redirect_stderr(errors),
        ):
            return p.main(["--out", str(self.out), *self.options]), errors.getvalue()

    def fails(self, reason):
        code, errors = self.run_main()
        self.assertEqual(code, 1)
        self.assertRegex(errors, reason)
        self.assertFalse((self.out / "ir_pins.json").exists())
        self.assertFalse((self.out / LIBRARY).exists())

    def test_expected_functions_match_the_verifiers(self):
        self.assertEqual(p.IR_FUNCTIONS, set(p.v.PRODUCTION))
        self.assertEqual(p.WORD_FUNCTIONS, set(w.SPECS))
        self.assertEqual((len(p.IR_FUNCTIONS), len(p.WORD_FUNCTIONS)), (2, 9))

    def test_pins_everything_that_was_proved(self):
        self.assertEqual(self.run_main(), (0, ""))
        text = (self.out / "ir_pins.json").read_text()
        pins = json.loads(text)
        self.assertNotIn(str(self.root), text)
        self.assertEqual(pins["sources"], p.v.digest(p.v.package_sources(self.package), self.package))
        self.assertEqual(pins["library"], {"file": LIBRARY, "sha256": sha(self.out / LIBRARY)})
        self.assertEqual(pins["raw_ir_sha256"], sha(self.out / "guillotine.ll.build-1" / "raw.ll"))
        self.assertEqual(pins["verify_ir"]["ir_sha256"], sha(self.out / "guillotine.ll"))
        self.assertEqual(pins["verify_words"]["ir_sha256"], sha(self.out / "words.ll"))
        self.assertEqual(pins["verifiers"].keys(), {"prove.py", "verify_ir.py", "verify_words.py"})
        self.assertEqual(pins["tools"]["cc"], {"sha256": sha(self.root / "cc"), "version": "clang 1"})
        self.assertEqual(pins["tools"]["z3"]["version"], "Z3 1")
        self.assertEqual(
            pins["verify_words"]["functions"]["word_add"],
            {"symbol": symbol("word_add"), "mutants": {"refuted": 5, "rejected": 1, "survived": 0}},
        )
        gas = pins["verify_ir"]["functions"]["memory_gas_cost"]
        self.assertEqual((gas["limit"], gas["mutants"]["refuted"]), (7, 3))
        self.assertEqual(pins["raw_inputs_sha256"], [pins["raw_ir_sha256"]])
        self.assertEqual(pins["tools"].keys(), set(p.TOOLS))

    def split(self):
        self.tools.linker = self.root / "llvm-link"
        self.tools.linker.write_text("llvm-link")
        self.tools.linker.chmod(0o755)

    def test_pins_the_linker_and_inputs_of_a_split_build(self):
        self.split()
        self.assertEqual(self.run_main(), (0, ""))
        text = (self.out / "ir_pins.json").read_text()
        pins = json.loads(text)
        self.assertNotIn(str(self.root), text)
        work = self.out / "guillotine.ll.build-1"
        self.assertEqual(pins["raw_inputs_sha256"], sorted(sha(work / f"module-{index}.ll") for index in range(2)))
        self.assertEqual(pins["raw_ir_sha256"], sha(work / "raw.ll"))
        self.assertEqual(pins["tools"]["llvm-link"], {"sha256": sha(self.root / "llvm-link"), "version": "LLVM 1"})

    def test_bad_link_records_are_refused(self):
        def edit(change):
            return lambda report: change(report["build"])

        work = "guillotine.ll.build-1"
        cases = {
            "no inputs": (True, "edit_ir", edit(lambda build: build.update(raw_inputs=[]))),
            "inputs out of order": (True, "edit_ir", edit(lambda build: build["raw_inputs"].reverse())),
            "repeated input": (True, "edit_ir", edit(lambda build: build.update(raw_inputs=build["raw_inputs"][:1] * 2))),
            "input outside": (True, "edit_ir", edit(lambda build: build["raw_inputs"][0].update(path=str(self.source)))),
            "input hash": (True, "edit_ir", edit(lambda build: build["raw_inputs"][0].update(sha256="0" * 64))),
            "no link": (True, "edit_ir", edit(lambda build: build.update(link=None))),
            "link hash": (True, "edit_ir", edit(lambda build: build["link"].update(sha256="0" * 64))),
            "link path": (True, "edit_ir", edit(lambda build: build["link"].update(path=str(self.root / "opt")))),
            "missing record": (True, "edit_ir", edit(lambda build: build.pop("link"))),
            "missing inputs": (False, "edit_ir", edit(lambda build: build.pop("raw_inputs"))),
            "one input is not the raw IR": (False, "edit_ir", edit(lambda build: build["raw_inputs"][0].update(build["library"]))),
            "one input was linked": (False, "edit_ir", edit(lambda build: build.update(link={}))),
            "linker replaced": (True, "after_words", lambda _: (self.root / "llvm-link").write_text("changed")),
            "input replaced": (True, "after_words", lambda out: (out / work / "module-1.ll").write_text("changed")),
        }
        for name, (split, hook, change) in cases.items():
            with self.subTest(name):
                self.setUp()
                if split:
                    self.split()
                setattr(self.tools, hook, change)
                self.fails("FAIL")

    def test_both_verifiers_run_with_mutants_on_the_same_raw_ir(self):
        self.run_main()
        (first, _), (opt, cwd), (second, _) = self.tools.commands
        self.assertEqual(first[first.index("--build") + 1], str(self.package))
        self.assertIn("--mutants", first)
        self.assertIn("--mutants", second)
        self.assertEqual(Path(cwd) / opt[3], self.out / "guillotine.ll.build-1" / "raw.ll")
        self.assertEqual(opt[1:3], ["-S", "-passes=sroa,instcombine,simplifycfg"])
        self.assertEqual(second[2], str(self.out / "words.ll"))

    def test_an_existing_output_directory_is_refused(self):
        self.out.mkdir()
        self.fails("File exists")
        self.assertEqual(self.tools.commands, [])

    def test_a_missing_tool_is_refused(self):
        (self.root / "opt").unlink()
        self.fails("cannot find")

    def test_drift_is_refused(self):
        def during_build(report):
            report["build"]["sources"]["src/word.blood"] = "0" * 64

        cases = {
            "source edited during the run": lambda _: self.source.write_text("changed"),
            "source added during the run": lambda _: (self.package / "src" / "new.blood").write_text("new"),
            "tool replaced during the run": lambda _: (self.root / "z3").write_text("changed"),
            "raw": lambda out: (out / "guillotine.ll.build-1" / "raw.ll").write_text("changed"),
            "library": lambda out: (out / "guillotine.ll.build-1" / LIBRARY).write_text("changed"),
            "normalized": lambda out: (out / "guillotine.ll").write_text("changed"),
            "words": lambda out: (out / "words.ll").write_text("changed"),
            "build": None,
        }
        for name, hook in cases.items():
            with self.subTest(name):
                self.setUp()
                if hook:
                    self.tools.after_words = hook
                else:
                    self.tools.edit_ir = during_build
                self.fails("changed|hash")

    def test_bad_reports_are_refused(self):
        def change(*keys, value=None):
            def edit(report):
                for key in keys[:-1]:
                    report = report[key]
                if value is None:
                    del report[keys[-1]]
                else:
                    report[keys[-1]] = copy.deepcopy(value)

            return edit

        ir, word = ("functions", "word_count"), ("functions", "word_lt")
        cases = [
            ("edit_ir", change("passed", value=False)),
            ("edit_ir", change("passed", value="yes")),
            ("edit_ir", change("error", value="broken")),
            ("edit_ir", change("verifier_sha256", value="0")),
            ("edit_ir", change("ir_sha256", value="0")),
            ("edit_ir", change("build")),
            ("edit_ir", change("build", "library", "path", value=str(self.source))),
            ("edit_ir", change("build", "library", "sha256", value="0")),
            ("edit_ir", change("build", "raw_ir", "sha256", value="0")),
            ("edit_ir", change(*ir)),
            ("edit_ir", change("functions", "extra", value={"proved": True})),
            ("edit_ir", change(*ir, "proved", value=False)),
            ("edit_ir", change(*ir, "error", value="broken")),
            ("edit_ir", change(*ir, "name", value=symbol("memory_gas_cost"))),
            ("edit_ir", change(*ir, "mutants")),
            ("edit_ir", change(*ir, "mutants", "killed", value=0)),
            ("edit_ir", change(*ir, "mutants", "survived", value=["x"])),
            ("edit_words", change("passed", value=False)),
            ("edit_words", change("ir_sha256", value="0")),
            ("edit_words", change(*word)),
            ("edit_words", change(*word, "proved", value=False)),
            ("edit_words", change(*word, "passed", value=False)),
            ("edit_words", change(*word, "symbol", value="word_lt")),
            ("edit_words", change(*word, "mutants")),
            ("edit_words", change(*word, "mutants", "refuted", value=0)),
            ("edit_words", change(*word, "mutants", "survived", value=["x"])),
        ]
        for index, (hook, edit) in enumerate(cases):
            with self.subTest(index=index, hook=hook):
                self.setUp()
                setattr(self.tools, hook, edit)
                self.fails("FAIL")

    def test_missing_and_malformed_reports_are_refused(self):
        for text in (None, "", "[]", "{}", "null"):
            with self.subTest(text=text):
                self.setUp()
                original = self.tools.verify_words

                def broken(command):
                    original(command)
                    report = Path(command[command.index("--report") + 1])
                    report.unlink()
                    if text is not None:
                        report.write_text(text)

                self.tools.verify_words = broken
                self.fails("FAIL")

    def test_a_failing_command_is_refused(self):
        with self.assertRaises(subprocess.CalledProcessError):
            p.run([sys.executable, "-c", "raise SystemExit(1)"])

        def fail(_):
            raise subprocess.CalledProcessError(1, "verify_words.py")

        self.tools.verify_words = fail
        self.fails("exit status 1")


if __name__ == "__main__":
    unittest.main()
