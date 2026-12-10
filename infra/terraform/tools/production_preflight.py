#!/usr/bin/env python3
"""Check production targeting, then plan the real platform policy without Azure."""

import argparse
import json
import math
import os
import re
import shutil
import subprocess
import sys
import uuid
from pathlib import Path


STACK = Path(__file__).resolve().parents[1] / 'stacks/platform'
HEITEST = '056836ea-5432-4f01-8fb0-dac190fd9759'
DEV_STATE = 'stshopspheretf056836ea'


def check_binding(review, backend, subscription, runner):
    pin = review.get('subscription_id')
    if (not isinstance(pin, str) or not re.fullmatch(r'[\da-fA-F]{8}(?:-[\da-fA-F]{4}){3}-[\da-fA-F]{12}', pin)
            or len(set(pin.lower().replace('-', ''))) < 2 or pin.lower() == HEITEST
            or pin.lower() != subscription.lower()):
        raise ValueError('Pin the real production subscription in the review and GitHub environment; HeiTest is dev only.')
    estimate = review.get('estimated_monthly_cost')
    if (type(estimate) not in (int, float) or not math.isfinite(estimate) or estimate <= 0
            or not isinstance(review.get('review_reference'), str) or not review['review_reference'].strip()):
        raise ValueError('Record a positive monthly estimate and capacity/cost review reference.')
    account = review.get('state_storage_account')
    if not isinstance(account, str) or not re.fullmatch('[a-z0-9]{3,24}', account) or account == DEV_STATE:
        raise ValueError('A dedicated, pre-provisioned production state storage account is required.')
    if (not runner or runner != review.get('private_runner_label') or runner.lower().startswith(('ubuntu-', 'windows-', 'macos-'))):
        raise ValueError('Configure TF_RUNNERS.prod with the reviewed private-network runner label.')
    # Backend has its own parser and credentials, independent of input variables.
    # Accept only this narrow literal contract, not duplicate keys or overrides.
    fields = {}
    for line in backend.splitlines():
        line = line.partition('#')[0].strip()
        if not line:
            continue
        match = re.fullmatch(r'(\w+)\s*=\s*(?:"([a-zA-Z0-9._/-]+)"|(true|false))', line)
        if not match or match[1] in fields:
            raise ValueError('Invalid or ambiguous production backend literal.')
        fields[match[1]] = match[2] if match[2] is not None else match[3] == 'true'
    expected = {'resource_group_name', 'storage_account_name', 'container_name', 'key', 'use_azuread_auth'}
    if (set(fields) - {'subscription_id'} != expected or fields['storage_account_name'] != account
            or fields['key'] != 'platform/prod.tfstate' or fields['use_azuread_auth'] is not True
            or fields.get('subscription_id', pin).lower() != pin.lower()):
        raise ValueError('Backend must use the reviewed production account/subscription, Entra ID and platform/prod.tfstate.')


def policy_plan(stack, profile, extra_vars=()):
    # The guard consumes exactly the root variable schema, shared/automatic
    # inputs and explicit environment file, in Terraform's own precedence order.
    dest = stack / ('.policy-check-' + uuid.uuid4().hex)
    dest.mkdir(mode=0o700)
    try:
        (dest / 'envs').mkdir()
        shutil.copy(stack / 'envs/production-review.json', dest / 'envs')
        for name in ['variables.tf', 'production.tf', 'terraform.tfvars', 'terraform.tfvars.json']:
            if (stack / name).is_file():
                shutil.copy(stack / name, dest)
        for pattern in ['*.auto.tfvars', '*.auto.tfvars.json']:
            for path in stack.glob(pattern):
                shutil.copy(path, dest)
        (dest / 'gate.tf').write_text('''
variable "expected_environment" { type = string }
output "profile_accepted" {
  value = true
  precondition {
    condition     = var.env == var.expected_environment && (var.env != "prod" || length(local.production_violations) == 0)
    error_message = "Environment mismatch or production controls failed: ${join("; ", local.production_violations)}."
  }
}
''')
        # Never inherit a remote backend, module path, workspace or extra CLI args.
        env = {k: v for k, v in os.environ.items() if not k.startswith(('ARM_', 'TF_CLI_ARGS', 'TF_DATA_DIR', 'TF_WORKSPACE'))}
        cmd = ['terraform', '-chdir=' + str(dest)]
        subprocess.run(cmd + ['init', '-backend=false', '-input=false', '-no-color'], check=True, env=env, stdout=subprocess.DEVNULL)
        subprocess.run(cmd + ['plan', '-input=false', '-no-color', '-refresh=false', '-lock=false',
                              '-var-file=' + str(stack / 'envs' / (profile + '.tfvars')), *extra_vars,
                              '-var=expected_environment=' + profile], check=True, env=env)
    finally:
        shutil.rmtree(dest)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--runner', required=True)
    args = parser.parse_args()
    if any(k.startswith('TF_CLI_ARGS') and v for k, v in os.environ.items()) or os.getenv('TF_WORKSPACE', 'default') != 'default':
        raise ValueError('Production deploys do not accept ambient Terraform CLI arguments or a non-default workspace.')
    check_binding(json.loads((STACK / 'envs/production-review.json').read_text()),
                  (STACK / 'envs/prod.backend.hcl').read_text(), os.getenv('ARM_SUBSCRIPTION_ID', ''), args.runner)
    policy_plan(STACK, 'prod')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f'Production preflight refused: {error}')
