#!/usr/bin/env python3
"""End-to-end tests for scripts/fetch-eest-fixtures.sh.

The real script, bash, curl and tar run against an HTTP server on 127.0.0.1. Only
`gh`, which the script prefers over api.github.com, is replaced: it returns release
metadata that points at that server. A dead HTTPS proxy blocks the real network.

Run: python3 -m unittest scripts/test_fetch_eest_fixtures.py
"""

import gzip
import hashlib
import http.server
import io
import json
import os
import pathlib
import subprocess
import tarfile
import tempfile
import threading
import unittest
import urllib.parse

SCRIPT_PATH = pathlib.Path(__file__).with_name("fetch-eest-fixtures.sh")
V1, V2 = "tests@v1.0.0", "tests@v2.0.0"
GH_SHIM = """#!/bin/sh
[ "$1 $2" = "auth status" ] && exit 0
[ "$1" = "api" ] && exec cat "$FAKE_GH_ROOT/$2"
exit 64
"""


def make_archive(files):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w") as tar:
        for name, text in files.items():
            entry = tarfile.TarInfo(name)
            entry.size = len(text)
            tar.addfile(entry, io.BytesIO(text.encode()))
    return gzip.compress(raw.getvalue(), mtime=0)


def release_files(version):
    return {
        "fixtures/.meta/index.json": f'{{"release": "{version}"}}',
        "fixtures/state_tests/frontier/add.json": f'{{"add": "{version}"}}',
        "fixtures/state_tests/osaka/clz.json": f'{{"clz": "{version}"}}',
        "fixtures/blockchain_tests/block.json": f'{{"block": "{version}"}}',
    }


class AssetHandler(http.server.BaseHTTPRequestHandler):
    """Serves release assets with byte ranges and queued one-shot faults."""

    def do_GET(self):
        body = self.server.assets[self.path]
        ranged = self.headers.get("Range")
        fault = self.server.faults.pop(0) if self.server.faults else None
        start = int(ranged[len("bytes=") : -1]) if ranged else 0
        status = 503 if fault == "unavailable" else 416 if start >= len(body) else 206 if ranged else 200
        payload = body[start:] if status < 300 else b"error page"
        self.server.requests.append((status, ranged))
        self.send_response(status)
        self.send_header("Content-Length", str(len(payload)))
        if status in (206, 416):
            span = f"{start}-{len(body) - 1}" if status == 206 else "*"
            self.send_header("Content-Range", f"bytes {span}/{len(body)}")
        self.end_headers()
        # An integer fault drops the connection after that many bytes.
        self.wfile.write(payload[:fault] if isinstance(fault, int) else payload)

    def log_message(self, *_args):
        pass


class FetchEestFixturesE2E(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = pathlib.Path(tmp.name).resolve()
        self.cache = self.root / "cache"
        shim = self.root / "bin" / "gh"
        shim.parent.mkdir()
        shim.write_text(GH_SHIM, encoding="utf-8")
        shim.chmod(0o755)
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), AssetHandler)
        self.server.assets, self.server.faults, self.server.requests = {}, [], []
        threading.Thread(target=self.server.serve_forever, args=(0.02,), daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def publish(self, tag, served, advertised=None, repo="local/fixtures"):
        """Serve `served`; the release advertises (and this returns) the digest of `advertised`."""
        quoted = urllib.parse.quote(tag, safe="")
        self.server.assets[f"/{quoted}"] = served
        meta = self.root / "gh" / "repos" / repo / "releases" / "tags" / quoted
        meta.parent.mkdir(parents=True, exist_ok=True)
        digest = hashlib.sha256(advertised or served).hexdigest()
        asset = {
            "name": "fixtures.tar.gz",
            "browser_download_url": f"http://127.0.0.1:{self.server.server_port}/{quoted}",
            "digest": "sha256:" + digest,
        }
        meta.write_text(json.dumps({"tag_name": tag, "assets": [asset]}), encoding="utf-8")
        return digest

    def fetch(self, *args, tag=V1, repo="local/fixtures", code=0, digest=""):
        env = {
            "PATH": f"{self.root / 'bin'}{os.pathsep}{os.environ['PATH']}",
            "HOME": str(self.root),
            "FAKE_GH_ROOT": str(self.root / "gh"),
            "https_proxy": "http://127.0.0.1:9",
            "EEST_CACHE_DIR": str(self.cache),
            "EEST_REPO": repo,
            "EEST_SHA256": digest,
            "EEST_RELEASE_TAG": tag,
        }
        command = ["bash", str(SCRIPT_PATH), *args]
        result = subprocess.run(command, env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, code, result.stderr)
        return result

    def assert_active(self, tag, version):
        """The path specs/eest_runner.zig opens holds exactly this release's state tests."""
        self.assertEqual(os.readlink(self.cache / "current"), tag.replace("@", "_"))
        tree = self.cache / "current" / "fixtures"
        found = {str(p.relative_to(tree.parent)): p.read_text() for p in tree.rglob("*") if p.is_file()}
        expected = {k: v for k, v in release_files(version).items() if "blockchain_tests" not in k}
        self.assertEqual(found, expected)

    def test_first_fetch_installs_and_the_second_downloads_nothing(self):
        digest = self.publish(V1, make_archive(release_files("one")))
        first = self.fetch("--print-dir")
        installed = self.cache / "tests_v1.0.0"
        self.assertEqual(first.stdout, f"{installed}/fixtures/state_tests\n")
        self.assert_active(V1, "one")
        # The tarball and staging directory are gone; the state-test runners read STAMP.
        self.assertEqual(sorted(p.name for p in installed.iterdir()), ["STAMP", "fixtures"])
        stamp = f"tag={V1}\nasset=fixtures.tar.gz\nsha256={digest}\n"
        self.assertEqual((installed / "STAMP").read_text(), stamp)
        self.assertEqual((self.cache / ".gitignore").read_text(), "*\n")

        self.assertEqual(self.fetch("--print-dir").stdout, first.stdout)
        self.assertEqual(self.server.requests, [(200, None)])

    def test_dropped_download_resumes_after_a_transient_server_error(self):
        self.publish(V1, make_archive(release_files("one")))
        self.server.faults = [100, "unavailable"]
        self.fetch(code=18)  # curl: partial file
        self.assertFalse((self.cache / "current").exists())
        self.fetch()
        self.assertEqual(self.server.requests, [(200, None), (503, "bytes=100-"), (206, "bytes=100-")])
        self.assert_active(V1, "one")

    def test_rejected_upgrades_keep_the_active_release_until_a_good_download(self):
        self.publish(V1, make_archive(release_files("one")))
        self.fetch()
        good = make_archive(release_files("two"))
        self.publish(V2, good[:-1] + bytes([good[-1] ^ 1]), advertised=good)
        self.assertIn("checksum mismatch", self.fetch(tag=V2, code=1).stderr)
        self.assert_active(V1, "one")

        empty = {"fixtures/.meta/index.json": "{}", "fixtures/state_tests/README": "no JSON"}
        self.publish(V2, make_archive(empty))
        self.assertIn("no state test JSON files", self.fetch(tag=V2, code=1).stderr)
        self.assert_active(V1, "one")

        self.publish(V2, good)
        self.fetch(tag=V2)
        self.assert_active(V2, "two")

    def test_force_replaces_a_modified_tree(self):
        self.publish(V1, make_archive(release_files("one")))
        self.fetch()
        state_tests = self.cache / "current" / "fixtures" / "state_tests"
        (state_tests / "frontier" / "add.json").write_text("edited", encoding="utf-8")
        (state_tests / "stale.json").write_text("{}", encoding="utf-8")
        self.fetch("--force")
        self.assert_active(V1, "one")

    def test_offline_uses_exact_stamp_without_querying_github(self):
        digest = self.publish(V1, make_archive(release_files("one")))
        path = self.fetch("--print-dir").stdout
        self.publish(V2, make_archive(release_files("two")))
        self.fetch(tag=V2)
        # Make every GitHub invocation observable, including gh auth status.
        (self.root / "bin" / "gh").write_text('#!/bin/sh\ntouch "$HOME/contacted"\nexit 1\n')
        before = self.server.requests.copy()
        result = self.fetch("--offline", "--print-dir", digest=digest)
        self.assertEqual(result.stdout, path)
        self.assert_active(V1, "one")
        for bad in ("", "0" * 64):
            self.assertIn("offline", self.fetch("--offline", tag=V2, digest=bad, code=1).stderr)
        self.assertIn("offline", self.fetch("--offline", "--force", digest=digest, code=1).stderr)
        self.assert_active(V1, "one")
        self.assertFalse((self.root / "contacted").exists())
        self.assertEqual(self.server.requests, before)

    def test_offline_pin_needs_both_the_stamp_and_the_state_directory(self):
        pinned = "tests@v21.0.3"
        root = self.cache / pinned.replace("@", "_")
        args = dict(tag="", repo="")
        self.assertIn("offline", self.fetch("--offline", code=1, **args).stderr)
        (root / "fixtures").mkdir(parents=True)
        digest = "46bd48fb71a23da084218fe856fe442ab0c8d00c85c1c1aead0d2a965804fd24"
        stamp = f"tag={pinned}\nasset=fixtures.tar.gz\nsha256={digest}\n"
        (root / "STAMP").write_text(stamp)
        self.assertIn("offline", self.fetch("--offline", code=1, **args).stderr)
        state = root / "fixtures" / "state_tests"
        state.mkdir()
        self.assertEqual(self.fetch("--offline", "--print-dir", **args).stdout.strip(), str(state))
        (root / "STAMP").write_text(stamp.replace("fixtures.tar.gz", "other.tar.gz"))
        self.assertIn("offline", self.fetch("--offline", code=1, **args).stderr)
        self.assertEqual(self.server.requests, [])

    def test_pinned_release_with_another_digest_is_refused_before_download(self):
        self.publish("tests@v21.0.3", make_archive(release_files("moved")), repo="ethereum/execution-specs")
        # Empty overrides select the script's own pinned tag and repository.
        self.assertIn("but the pinned digest is", self.fetch(tag="", repo="", code=1).stderr)
        self.assertEqual(self.server.requests, [])


if __name__ == "__main__":
    unittest.main()
