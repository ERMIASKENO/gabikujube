import io
import subprocess
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from itertools import product
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts/ops"))
import verify_dev_retirement as check

PIN = "11111111-2222-3333-4444-555555555555"
HEADER = f'# offline fixture\nenv = "dev"\nsubscription_id = "{PIN}"\n'


class GroupVerification(unittest.TestCase):
    def run_check(self, replies, tfvars=HEADER):
        def fake_cli(cmd, **kwargs):
            self.assertTrue(kwargs["check"])
            self.assertEqual(kwargs["stderr"], subprocess.DEVNULL)
            reply = next(responses)
            if isinstance(reply, Exception):
                raise reply
            return subprocess.CompletedProcess(cmd, 0, stdout=reply)

        responses = iter(replies)
        out = io.StringIO()
        with patch.object(Path, "read_text", return_value=tfvars), \
             patch.object(subprocess, "run", side_effect=fake_cli) as cli, \
             redirect_stdout(out), redirect_stderr(out):
            status = check.main()
        return status, out.getvalue(), [c.args[0] for c in cli.call_args_list]

    def test_group_matrix_and_pinned_read_only_commands(self):
        for shared, platform, nodes in product((False, True), repeat=3):
            with self.subTest(shared=shared, platform=platform, nodes=nodes):
                answers = [b"true\n" if x else b"false\n" for x in (shared, platform, nodes)]
                status, output, commands = self.run_check([PIN.encode(), *answers])
                expected = 2 if not shared else int(platform or nodes)
                self.assertEqual(status, expected)
                self.assertIn(("GROUP CHECK COMPLETE", "OUTSTANDING", "UNVERIFIED")[expected], output)
                self.assertEqual("GROUP CHECK COMPLETE" in output, expected == 0)
                self.assertEqual(commands, [
                    ["az", "account", "show", "--query", "id", "--output", "tsv", "--only-show-errors"],
                    *[["az", "group", "exists", "--subscription", PIN, "--name", group,
                       "--output", "json", "--only-show-errors"]
                      for group in ("rg-shopsphere-tfstate", "rg-shopsphere-dev", "rg-shopsphere-dev-nodes")],
                ])

    def test_untrusted_or_unavailable_context(self):
        for config in ("", HEADER.replace('"dev"', '"prod"'), HEADER.replace(PIN, "bad"),
                       HEADER + f'subscription_id = "{PIN}"\n', "/*\n" + HEADER + "*/"):
            status, _, calls = self.run_check([], config)
            self.assertEqual((status, calls), (2, []))
        for response in (b"", b"00000000-0000-0000-0000-000000000000", FileNotFoundError()):
            status, _, calls = self.run_check([response])
            self.assertEqual((status, len(calls)), (2, 1))

    def test_azure_read_failures_are_not_absence_and_never_echo_diagnostics(self):
        for bad in (b"", b'"false"', b"null", b"false\nprivate-marker",
                    subprocess.CalledProcessError(1, ["private-marker"], output=b"false"),
                    subprocess.TimeoutExpired(["private-marker"], 30)):
            for idx in range(3):
                with self.subTest(reply=type(bad).__name__, group=idx):
                    prior = [b"true", b"false"][:idx]
                    status, output, _ = self.run_check([PIN.encode(), *prior, bad])
                    self.assertEqual(status, 2)
                    self.assertIn("UNVERIFIED", output)
                    self.assertNotIn("GROUP CHECK COMPLETE", output)
                    self.assertNotIn("private-marker", output)


if __name__ == "__main__":
    unittest.main()
