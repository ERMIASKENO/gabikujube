"""Offline regression tests. Native HCL cases run when terraform is on PATH."""

import contextlib
import json
import shutil
import subprocess
import sys
import unittest
import uuid
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools'))
from production_preflight import DEV_STATE, HEITEST, STACK, check_binding, policy_plan  # noqa: E402


@contextlib.contextmanager
def workdir():
    path = ROOT / ('.test-production-' + uuid.uuid4().hex)
    path.mkdir(mode=0o700)
    try:
        yield path
    finally:
        shutil.rmtree(path)


class Boundary(unittest.TestCase):
    def setUp(self):
        self.pin = str(uuid.uuid4())
        self.review = dict(subscription_id=self.pin, state_storage_account='saprivatetest', private_runner_label='runner-private',
                           review_reference='offline-test', estimated_monthly_cost=10)
        self.backend = ('resource_group_name = "rg-policytest"\nstorage_account_name = "saprivatetest"\n'
                        'container_name = "tfstate"\nkey = "platform/prod.tfstate"\nuse_azuread_auth = true\n')

    def check(self, review=None, backend=None, pin=None, runner='runner-private'):
        return check_binding(review or self.review, backend or self.backend, pin or self.pin, runner)

    def test_explicit_bindings_pass(self):
        self.check()

    def test_empty_review_is_unarmed(self):
        with self.assertRaises(ValueError):
            self.check(review={'subscription_id': None})

    def test_heitest_placeholders_or_wrong_login_denied(self):
        for pin in [HEITEST, '3' * 8 + '-3333-3333-3333-' + '3' * 12, 'not-a-guid']:
            with self.subTest(pin=pin), self.assertRaises(ValueError):
                self.check(dict(self.review, subscription_id=pin), pin=pin)
        with self.assertRaises(ValueError):
            self.check(pin=str(uuid.uuid4()))

    def test_backend_isolation_and_entra_required(self):
        for before, after in [('saprivatetest', DEV_STATE), ('prod.tfstate', 'dev.tfstate'), ('= true', '= false')]:
            with self.subTest(after=after), self.assertRaises(ValueError):
                self.check(backend=self.backend.replace(before, after))
        for extra in ['access_key = "notallowed"', 'key = "platform/prod.tfstate"', f'subscription_id = "{HEITEST}"']:
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                self.check(backend=self.backend + '\n' + extra)

    def test_no_default_or_hosted_runner(self):
        for runner in ['', 'ubuntu-24.04', 'macos-latest', 'windows-latest', 'unknown-runner']:
            with self.subTest(runner=runner), self.assertRaises(ValueError):
                label = runner if runner != 'unknown-runner' else 'runner-private'
                self.check(dict(self.review, private_runner_label=label), runner=runner)

    def test_missing_cost_and_review_denied(self):
        for estimate, ref in [(0, 'review'), (-1, 'review'), (None, 'review'), (True, 'review'), (10, ' ')]:
            with self.subTest(estimate=estimate, ref=ref), self.assertRaises(ValueError):
                self.check(dict(self.review, estimated_monthly_cost=estimate, review_reference=ref))


@unittest.skipUnless(shutil.which('terraform'), 'Terraform CLI not installed')
class NativeHcl(unittest.TestCase):
    def setUp(self):
        self.dir = self.enterContext(workdir())
        (self.dir / 'envs').mkdir()
        for name in ['variables.tf', 'production.tf', 'terraform.tfvars', 'envs/prod.tfvars', 'envs/dev.tfvars']:
            shutil.copyfile(STACK / name, self.dir / name)
        pin = str(uuid.uuid4())
        (self.dir / 'envs/production-review.json').write_text(json.dumps({'subscription_id': pin, 'estimated_monthly_cost': 10, 'review_reference': 'offline-case', 'state_storage_account': 'saprivatetest', 'private_runner_label': 'offline-private'}))
        self.overrides = {'subscription_id': pin, 'admin_group_object_ids': [str(uuid.uuid4())],
                          'secret_writer_principal_ids': {'test': str(uuid.uuid4())}, 'alert_emails': ['ops@example.invalid']}

    def run_prod(self, overrides=None):
        path = self.dir / 'reviewed-overrides.tfvars.json'
        path.write_text(json.dumps(self.overrides | (overrides or {})))
        policy_plan(self.dir, 'prod', ['-var-file=' + str(path)])

    def test_dev_actual_profile(self):
        policy_plan(self.dir, 'dev')

    def test_private_approved_baseline(self):
        self.run_prod()

    def test_invalid_profiles_rejected(self):
        for override in [{'env': 'dev'}, {'subscription_id': HEITEST}, {'monthly_budget': 5}, {'zones': ['1']},
                         {'aks': {'private_cluster_enabled': False}}, {'acr': {'sku': 'Standard'}},
                         {'components': {'data': False}}, {'keyvault': {'public_network_access_enabled': True}},
                         {'data': {'postgres_ha': False}}, {'public_ingress': {'ports': [443]}},
                         {'admin_group_object_ids': []}, {'secret_writer_principal_ids': {}}]:
            with self.subTest(override=override), self.assertRaises(subprocess.CalledProcessError):
                self.run_prod(override)

    def test_shared_and_automatic_layering(self):
        # The environment profile does not set zones; a later-loaded shared input that
        # downgrades zones must fail even if prod.tfvars itself looks safe.
        (self.dir / 'z-last.auto.tfvars.json').write_text('{"zones":["1"]}')
        with self.assertRaises(subprocess.CalledProcessError):
            self.run_prod()
