"""Offline retirement checks. No cloud tools, credentials or repository state are used."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
GUARD = "scripts/ops/require-writable-env.sh"


class DevFreeze(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(dir=ROOT)
        self.addCleanup(scratch.cleanup)
        self.repo = Path(scratch.name)
        self.log = self.repo / "calls"
        self.log.touch()
        self.stubs = self.repo / "stubs.sh"
        self.stubs.write_text(
            'record() { printf "%s\\n" "$*" >> "$CALLS"; }\n'
            'az() {\n  record az "$@"\n  case "$*" in\n'
            '    "storage blob exists "*) echo "${EXISTS:-true}"; return "${AZ_RC:-0}";;\n'
            '    "aks show "*) printf "Running\\nSucceeded\\n";;\n'
            '  esac\n}\n'
            + "".join(f'{cmd}() {{ record {cmd} "$@"; }}\n'
                      for cmd in ("terraform", "kubectl", "helm", "git", "gh", "jq", "yq"))
        )

    def invoke(self, script, *args, **env):
        self.log.write_text("")
        return subprocess.run(
            ["bash", str(script), *args], cwd=self.repo, capture_output=True, text=True,
            env={"PATH": os.defpath, "HOME": str(self.repo), "CALLS": str(self.log),
                 "BASH_ENV": str(self.stubs), **env},
            timeout=10,
        )

    def denied(self, path, *args, **env):
        result = self.invoke(ROOT / path, *args, **env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("retirement freeze", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_denies_dev_before_any_tool_including_with_explicit_targets(self):
        for cmd in ("start", "node-image-upgrade", "rotate-certs", "allow-my-address", "credentials"):
            with self.subTest(command=cmd):
                self.denied("scripts/ops/aks-ops.sh", cmd, "--env", "dev", "--subscription", "fixture")
        for names in (["--env", "dev"], ["--resource-group", "RG-fixture-DEV", "--cluster", "aks-fixture-dev"],
                      ["--env", "staging", "--cluster", "aks-fixture-dev"]):
            self.denied("scripts/ops/pause-resume.sh", "resume", *names, "--skip-workload-check", "--yes")
        self.denied("scripts/bootstrap/bootstrap-cluster.sh", "--env", "dev", "--resource-group", "group",
                    "--cluster", "cluster")
        self.denied("scripts/bootstrap/github-oidc.sh", "--env", "dev", "--repo", "test/test",
                    "--subscription", "fixture", "--configure-github")
        self.denied("scripts/ci/bump-gitops.sh", TARGET="dev")
        for action in ("apply", "destroy"):
            self.denied("scripts/ops/tf.sh", "dev", action, "all")

    def test_status_and_existing_shutdown_still_work(self):
        result = self.invoke(ROOT / "scripts/ops/pause-resume.sh", "status", "--env", "dev")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "running")
        self.assertNotIn("start", self.log.read_text())
        result = self.invoke(ROOT / "scripts/ops/aks-ops.sh", "stop", "--env", "dev", DRY_RUN="true")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("[dry-run]", result.stderr)
        self.assertEqual(self.log.read_text(), "")

    def test_supports_nondev_and_rejects_an_unidentified_write(self):
        for target in ("staging", "prod"):
            result = self.invoke(ROOT / "scripts/ops/aks-ops.sh", "start", "--env", target)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("az aks start ", self.log.read_text())
        result = self.invoke(ROOT / "scripts/ops/aks-ops.sh", "start", "--resource-group", "x", "--cluster", "y")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.log.read_text(), "")

    def test_tf_reads_require_existing_state_but_validation_stays_offline(self):
        for name in (GUARD, "scripts/lib/common.sh", "scripts/ops/tf.sh", "scripts/ci/tf-targets.sh"):
            dest = self.repo / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / name, dest)
        envs = self.repo / "infra/terraform/stacks/platform/envs"
        envs.mkdir(parents=True)
        (envs / "dev.tfvars").touch()
        (envs / "dev.backend.hcl").write_text(
            'storage_account_name = "fixture"\ncontainer_name = "fixture"\nkey = "fixture"\n')
        tf = self.repo / "scripts/ops/tf.sh"
        result = self.invoke(tf, "dev", "validate")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("-backend=false", self.log.read_text())
        self.assertNotIn("az ", self.log.read_text())
        for action in ("plan", "output"):
            for overrides in ({"EXISTS": "false"}, {"AZ_RC": "1"}, {"TF_WORKSPACE": "other"}):
                with self.subTest(action=action, overrides=overrides):
                    self.assertNotEqual(self.invoke(tf, "dev", action, **overrides).returncode, 0)
                    self.assertNotIn("terraform ", self.log.read_text())
            result = self.invoke(tf, "dev", action)
            self.assertEqual(result.returncode, 0, result.stderr)
            calls = self.log.read_text().splitlines()
            self.assertTrue(calls[0].startswith("az storage blob exists "))
            self.assertIn("-lockfile=readonly", calls[1])
            self.assertIn(" " + action, calls[-1])
            if action == "plan":
                self.assertIn("-lock=false", calls[-1])

    def test_workflow_barriers_are_before_privileged_steps(self):
        workflows = ROOT / ".github/workflows"
        for name, argument, after in (
            ("terraform-deploy", '"$ENV"', "uses: azure/login@"),
            ("_terraform-apply", '"$ENV"', "uses: actions/download-artifact@"),
            ("images", "dev", "python3 scripts/ci/release_integrity.py select"),
            ("promote", '"$TARGET"', "uses: actions/create-github-app-token@"),
            ("_build-service", "dev", "uses: azure/login@"),
        ):
            text = (workflows / f"{name}.yml").read_text()
            command = f"bash {GUARD} {argument}"
            self.assertLess(text.index(command), text.index(after), name)
            # Run the actual guard line in a checkout, with a main ref and no cloud credentials.
            result = subprocess.run(["bash", "-ec", command], cwd=ROOT, capture_output=True, text=True,
                                    env={"PATH": os.defpath, "ENV": "dev", "TARGET": "dev",
                                         "GITHUB_REF": "refs/heads/main"})
            self.assertNotEqual(result.returncode, 0, name)
            self.assertIn("retirement freeze", result.stderr)
        ci = (workflows / "ci.yml").read_text()
        self.assertIn("      push: false\n", ci.split("\n  build:\n")[1].split("\n  platform-validate:")[0])
        self.assertIn("if: ${{ false }}", ci.split("\n  promote-dev:\n")[1].split("\n  ci-gate:")[0])
        self.assertIn("needs: [changes, lint, build, platform-validate, promote-dev]", ci)
        self.assertIn("if: matrix.env != 'dev'\n        id: plan", (workflows / "terraform-drift.yml").read_text())


if __name__ == "__main__":
    unittest.main()
