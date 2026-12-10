"""Exercise the CI entry point against a fake executable, not Azure or Terraform."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).resolve().parents[3] / 'scripts/ci/pr_plan.py'
# Synthetic private-looking data, including an Actions command, on both output streams.
NOISE = '/subscriptions/example/resourceGroups/private\n::warning::SENTINEL\npassword=SENTINEL\n'
STUB = '''
import os, signal, stat, sys
from pathlib import Path
assert sys.argv[1:] == ['plan', '-no-color', '-input=false', '-lock=false', '-var-file=envs/dev.tfvars',
                        '-var=register_resource_providers=false', '-detailed-exitcode']
out = os.fstat(1)
assert stat.S_ISREG(out.st_mode)
if os.environ['GITHUB_ACTIONS'] == 'true':
    assert not out.st_mode & 0o077 and out.st_nlink == 0
assert os.path.samestat(out, os.fstat(2))
assert Path('/proc/self/fd/1').readlink().parent == Path(os.environ['RUNNER_TEMP'])
print(os.environ['NOISE'], flush=True)
sys.stderr.buffer.write(os.environ['DIAGNOSTIC'].encode() + b'\\n\\xff\\n')
sys.stderr.flush()
status = int(os.environ['STATUS'])
if status < 0:
    os.kill(os.getpid(), signal.SIGTERM)
sys.exit(status)
'''


class Plan(unittest.TestCase):
    def run_plan(self, status, diagnostic):
        work = Path(self.enterContext(tempfile.TemporaryDirectory(dir=Path.cwd())))
        runner = work / 'runner'
        runner.mkdir()
        job = work / 'job-summary'
        job.write_text('Earlier step\n')
        env = dict(PATH=str(work), ENV='dev', RUNNER_TEMP=str(runner), GITHUB_STEP_SUMMARY=str(job),
                   STATUS=str(status), NOISE=NOISE, DIAGNOSTIC=diagnostic, GITHUB_ACTIONS=os.getenv('GITHUB_ACTIONS', ''))
        driver = "import runpy,sys; sys.exit(runpy.run_path(sys.argv[1])['main']((sys.executable, '-c', sys.argv[2])))"
        proc = subprocess.run([sys.executable, '-c', driver, SCRIPT, STUB], env=env, cwd=work, capture_output=True, text=True)
        self.assertEqual(list(runner.iterdir()), [])
        self.assertFalse((work / '.pr-plan.txt').exists())
        summary = work / 'summary.md'
        return proc, summary.read_text() if summary.exists() else None, job.read_text()

    def test_allowed_success_summaries_only(self):
        for status, text, expected in [
            (0, NOISE, 'No changes.'),
            (2, NOISE + 'Plan: 2 to add, 1 to change, 0 to destroy.', 'Plan: 2 to add, 1 to change, 0 to destroy.'),
            (2, 'Plan: 2 to add, 1 to change, 0 to destroy. ' + NOISE, 'Changes detected; no resource counts reported.'),
        ]:
            with self.subTest(status=status, expected=expected):
                proc, summary, job = self.run_plan(status, text)
                self.assertEqual((proc.returncode, proc.stdout, proc.stderr), (0, '', ''))
                self.assertEqual(summary, f'## Terraform plan: dev\n\n{expected}\n')
                self.assertEqual(job, 'Earlier step\n' + summary)

    def test_fixed_failure_annotations_and_real_status(self):
        cases = [
            ('Error: reading db\n409 Conflict: ServerIsStopped: ' + NOISE, 'Stopped server: verify the database power state with its owner before retrying.'),
            ('Error: reading cluster\nCode="AuthorizationFailed"', 'Access denied: check the plan identity and its scoped read permissions.'),
            ('Error: MissingSubscriptionRegistration', 'Provider registration: have the platform owner verify registration and API support outside the PR.'),
            ('Error: No value for required variable', 'Plan inputs: check the selected profile, variable file and required root variables.'),
            ('Error: Failed to parse command-line flags\nflag provided but not defined: -example', 'CLI arguments: check the plan flags against the pinned Terraform version.'),
            ('Error: Unsupported argument', 'Configuration: validate the stack and its inputs; keep existing guardrails enabled.'),
            ('Error: Failed to load plugin schemas', 'Provider setup: verify the pinned providers and lock file; do not upgrade them in the plan.'),
            ('Error: Error loading state', 'State read: verify the existing backend and state read access; do not bootstrap or replace state.'),
            ('  + value = "AuthorizationFailed"\nError: something else\n  4: password = "ServerIsStopped"', 'Unclassified error. Reproduce privately with the same read-only identity and inputs.'),
        ]
        for index, (text, expected) in enumerate(cases):
            status = 1 if index == 0 else 37
            with self.subTest(category=expected.split(':')[0]):
                proc, summary, job = self.run_plan(status, text + '\n' + NOISE)
                self.assertEqual((proc.returncode, proc.stdout), (status, ''))
                self.assertEqual(proc.stderr, f'::error::Terraform plan failed. {expected}\n')
                self.assertIsNone(summary)
                self.assertEqual(job, 'Earlier step\n')

    def test_terminated_terraform_is_a_failure(self):
        proc, summary, job = self.run_plan(-1, NOISE)
        self.assertEqual(proc.returncode, 143)
        self.assertNotIn('SENTINEL', proc.stdout + proc.stderr)
        self.assertIsNone(summary)
        self.assertEqual(job, 'Earlier step\n')
