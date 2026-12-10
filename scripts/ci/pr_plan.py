"""Run the read-only PR plan. Never pass Terraform's diagnostic text to Actions."""

import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path


COUNTS = re.compile(rb'Plan: ([0-9]{1,9}) to add, ([0-9]{1,9}) to change, ([0-9]{1,9}) to destroy\.')
UNKNOWN = 'Unclassified error. Reproduce privately with the same read-only identity and inputs.'
# Match diagnostic signatures, not a bare HTTP status or an arbitrary occurrence of "stopped".
RULES = [
    (rb'\b(ServerIsStopped|ServerInStoppedState|ServerStopped)\b|\bserver is (?:currently )?(?:in (?:a |the )?[\x22\x27]?stopped[\x22\x27]? state|stopped)\b',
     'Stopped server: verify the database power state with its owner before retrying.'),
    (rb'\b(AuthorizationFailed|LinkedAuthorizationFailed|AuthorizationPermissionMismatch|ForbiddenByRbac)\b|does not have authorization to perform action',
     'Access denied: check the plan identity and its scoped read permissions.'),
    (rb'\b(MissingSubscriptionRegistration|NoRegisteredProviderFound)\b',
     'Provider registration: have the platform owner verify registration and API support outside the PR.'),
    (rb'^Error: (No value for required variable|Failed to read variables file|Value for undeclared variable)\b',
     'Plan inputs: check the selected profile, variable file and required root variables.'),
    (rb'^Error: (Failed to parse command-line flags|Too many command line arguments|Invalid command-line option|Invalid flag value|Invalid -(?:var|replace|target) option)\b|^flag provided but not defined:',
     'CLI arguments: check the plan flags against the pinned Terraform version.'),
    (rb'^Error: (Unsupported argument|Missing required argument|Invalid function argument|Invalid value for input variable|Reference to undeclared resource|Resource precondition failed)\b',
     'Configuration: validate the stack and its inputs; keep existing guardrails enabled.'),
    (rb'^Error: (Failed to load plugin schemas|Inconsistent dependency lock file|Required plugins are not installed)\b',
     'Provider setup: verify the pinned providers and lock file; do not upgrade them in the plan.'),
    (rb'^Error: (Error loading state|Failed to (?:read|load|refresh) state|Error refreshing state)\b',
     'State read: verify the existing backend and state read access; do not bootstrap or replace state.'),
]
RULES = [(re.compile(pattern, re.I), message) for pattern, message in RULES]


def diagnostic(capture):
    in_error = False
    for raw in capture:
        line = raw.removeprefix('│ '.encode()).rstrip(b'\r\n')
        if line.startswith(b'Error:'):
            in_error = True
        if in_error and line and not line[:1].isspace():
            for pattern, message in RULES:
                if pattern.search(line):
                    return message
    return UNKNOWN


def main(terraform=('terraform',)):
    os.umask(0o077)
    env = os.environ['ENV']
    # On Linux this is an anonymous/unlinked file; no raw plan artifact to clean up on cancellation.
    with tempfile.TemporaryFile(dir=os.environ['RUNNER_TEMP']) as capture:
        status = subprocess.run([*terraform, 'plan', '-no-color', '-input=false', '-lock=false',
                                 f'-var-file=envs/{env}.tfvars', '-var=register_resource_providers=false',
                                 '-detailed-exitcode'], stdout=capture, stderr=subprocess.STDOUT).returncode
        if status not in (0, 2):
            try:
                capture.seek(0)
                hint = diagnostic(capture)
            except OSError:
                hint = UNKNOWN
            print(f'::error::Terraform plan failed. {hint}', file=sys.stderr)
            return status if status > 0 else 128 - status
        result = 'No changes.'
        if status == 2:
            result = 'Changes detected; no resource counts reported.'
            capture.seek(0)
            for line in capture:
                counts = COUNTS.fullmatch(line.rstrip(b'\r\n'))
                if counts:
                    result = 'Plan: %d to add, %d to change, %d to destroy.' % tuple(map(int, counts.groups()))
                    break
    summary = f'## Terraform plan: {env}\n\n{result}\n'
    Path('summary.md').write_text(summary, encoding='utf-8')
    with open(os.environ['GITHUB_STEP_SUMMARY'], 'a', encoding='utf-8') as output:
        output.write(summary)
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError, KeyError):
        sys.exit('::error::Could not run or summarize the PR plan. Check the runner setup privately.')
