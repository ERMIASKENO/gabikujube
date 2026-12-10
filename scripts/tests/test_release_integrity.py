"""Offline release-contract tests. No credentials, registries or network needed."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import release_integrity as release

SHA = "ab12345" + "0" * 33
DIGEST = "sha256:" + "1" * 64
OTHER = "sha256:" + "2" * 64
PAIR = ["frontend", "inventory"]


class ReleaseTest(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory(dir=os.getcwd())
        self.addCleanup(self.work.cleanup)
        self.root = Path(self.work.name)
        self.apps = self.root / "apps"
        for name in PAIR:
            (self.apps / name).mkdir(parents=True)

    def record(self, name="frontend", **fields):
        path = self.root / "digests" / f"digest-{name}" / f"{name}.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"service": name, "digest": DIGEST, "tag": SHA[:7], **fields}))
        return path

    def cli(self, mode, **env):
        return subprocess.run([sys.executable, str(ROOT / "scripts/ci/release_integrity.py"), mode],
                              cwd=self.root, env={**os.environ, "GITHUB_SHA": SHA, **env},
                              capture_output=True, text=True)

    def test_select_all_csv_set_and_deliberate_single(self):
        for request, want in [("all", PAIR), (" inventory, frontend,inventory ", PAIR), ("inventory", ["inventory"])]:
            with self.subTest(request=request):
                result = self.cli("select", SERVICES=request)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout), want)

    def test_reject_empty_unknown_and_malformed_requests(self):
        for request in ["", " ", ",", "frontend,", ",inventory", "frontend,,inventory", "all,frontend",
                        "front end", "frontend,missing", "frontend;exit 0", "../../inventory"]:
            with self.subTest(request=request), self.assertRaises(ValueError):
                release.selection(request, self.apps)
        with self.assertRaises(ValueError):
            release.selection("all", self.root / "apps/frontend")

    def test_auto_and_manual_two_service_happy_paths(self):
        for name in reversed(PAIR):
            self.record(name)
        cases = [("record", {"EXPECTED": json.dumps(PAIR)}),
                 ("promote", {"SERVICES": "inventory,frontend", "SOURCE": "ci-artifacts", "TARGET": "dev"})]
        for mode, env in cases:
            with self.subTest(mode=mode):
                result = self.cli(mode, **env)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout.removeprefix("items=")), [
                    {"service": s, "digest": DIGEST, "tag": SHA[:7]} for s in PAIR])

    def test_one_survivor_blocks_manual_and_ci_release(self):
        self.record("frontend")
        for mode, env in [("record", {"EXPECTED": json.dumps(PAIR)}),
                          ("promote", {"SERVICES": "frontend,inventory", "SOURCE": "ci-artifacts", "TARGET": "dev"})]:
            with self.subTest(mode=mode):
                result = self.cli(mode, **env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("digest-inventory", result.stderr)
                self.assertEqual(result.stdout, "")

    def test_single_service_and_unexpected_artifact(self):
        self.record("inventory")
        result = self.cli("record", EXPECTED='["inventory"]')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.record("frontend")
        result = self.cli("record", EXPECTED='["inventory"]')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unexpected=['digest-frontend']", result.stderr)

    def test_missing_outputs_never_become_empty_success(self):
        self.assertNotEqual(self.cli("record", EXPECTED=json.dumps(PAIR)).returncode, 0)
        for expected in ["", "[]", "{}", '["frontend","frontend"]', '["../outside"]']:
            with self.subTest(expected=expected):
                self.assertNotEqual(self.cli("record", EXPECTED=expected).returncode, 0)
        self.assertNotEqual(self.cli("promote", SERVICES="", SOURCE="ci-artifacts", TARGET="dev").returncode, 0)

    def test_artifact_names_metadata_and_commit_must_agree(self):
        for fields in [{"service": "inventory"}, {"tag": "edcba98"}, {"digest": "bogus"},
                       {"digest": release.PLACEHOLDER}, {"tag": None}]:
            with self.subTest(fields=fields):
                self.record(**fields)
                self.assertNotEqual(self.cli("record", EXPECTED='["frontend"]').returncode, 0)
        path = self.record()
        path.write_text("{")
        self.assertNotEqual(self.cli("record", EXPECTED='["frontend"]').returncode, 0)
        path = self.record()
        path.with_name("other.json").write_text(path.read_text())
        self.assertNotEqual(self.cli("record", EXPECTED='["frontend"]').returncode, 0)
        path.unlink()
        self.assertNotEqual(self.cli("record", EXPECTED='["frontend"]').returncode, 0)

    def test_staging_and_prod_account_for_every_requested_service(self):
        for target, previous in [("staging", "dev"), ("prod", "staging")]:
            seen = set()

            def read(path):
                seen.add((path.parts[0], path.stem))
                return {"tag": SHA[:7], "digest": OTHER if path.parts[0] == target and path.stem == "inventory" else DIGEST}

            result = release.git_plan(PAIR, target, Path(), read)
            self.assertEqual(result, [{"service": "inventory", "tag": SHA[:7], "digest": DIGEST}])
            self.assertEqual(seen, {(env, name) for env in [target, previous] for name in PAIR})

    def test_only_all_current_is_a_successful_empty_git_plan(self):
        valid = {"tag": SHA[:7], "digest": DIGEST}
        self.assertEqual(release.git_plan(PAIR, "staging", Path(), lambda _: valid), [])
        for broken in [None, {}, {"tag": "x", "digest": release.PLACEHOLDER}]:
            with self.subTest(broken=broken), self.assertRaises(ValueError):
                release.git_plan(PAIR, "staging", Path(), lambda p: broken if p.stem == "inventory" else valid)
        with self.assertRaises(ValueError):
            release.git_plan(PAIR, "dev", Path(), lambda _: valid)
        with self.assertRaises(ValueError):
            release.git_plan(PAIR, "prod", self.root)


if __name__ == "__main__":
    unittest.main(verbosity=2)
