"""Offline source contracts; RENDER=1 also requires Helm and Kustomize."""
import ast
import os
import re
import shutil
import subprocess
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
CONFIG = ROOT / 'gitops/cluster-config'
COMPONENT = '../../components/release-images'
NAME = 'shop-release-image'
ENVS = {'staging': 2, 'prod': 3}


def load(path):
    return yaml.safe_load(path.read_text())


def one(docs, kind, name):
    found = [d for d in docs if d and d['kind'] == kind and d['metadata']['name'] == name]
    if len(found) != 1:
        raise AssertionError(f'expected one {kind}/{name}, got {len(found)}')
    return found[0]


def overlay(env):
    return load(CONFIG / 'overlays' / env / 'kustomization.yaml')


def helm_inputs(env, service):
    spec = load(ROOT / f'gitops/clusters/{env}/apps.yaml')['spec']['template']['spec']
    source = spec['sources'][0]
    paths = [ROOT / s.removeprefix('$values/').replace('{{.path.basename}}', service)
             for s in source['helm']['valueFiles']]
    return ROOT / source['path'], spec['destination']['namespace'], paths


class SourceContracts(unittest.TestCase):
    def test_scoped_report_only(self):
        component = CONFIG / 'components/release-images'
        self.assertEqual(load(component / 'kustomization.yaml')['resources'], ['policy.yaml'])
        docs = list(yaml.safe_load_all((component / 'policy.yaml').read_text()))
        policy = one(docs, 'ValidatingAdmissionPolicy', NAME)['spec']
        binding = one(docs, 'ValidatingAdmissionPolicyBinding', NAME)['spec']
        self.assertEqual(binding, {'policyName': NAME, 'validationActions': ['Warn', 'Audit']})
        match = policy['matchConstraints']
        self.assertEqual(match['namespaceSelector']['matchLabels'], {'kubernetes.io/metadata.name': 'shop'})
        self.assertEqual([(r['apiGroups'], r['apiVersions'], r['resources'], r['operations'])
                          for r in match['resourceRules']], [(['apps'], ['v1'], ['deployments'], ['CREATE', 'UPDATE']),
                                                          (['argoproj.io'], ['v1alpha1'], ['rollouts'], ['CREATE', 'UPDATE'])])
        self.assertNotIn(COMPONENT, overlay('dev').get('components', []))
        for env in ENVS:
            with self.subTest(env=env):
                app = load(ROOT / f'gitops/clusters/{env}/cluster-config.yaml')
                self.assertEqual(app['spec']['source']['path'], f'gitops/cluster-config/overlays/{env}')
                self.assertEqual(overlay(env)['components'].count(COMPONENT), 1)

    def test_reference_cases(self):
        # Exercise the actual manifest regex and environment patch. This is a
        # format/precedence test, not a stand-in for API-server CEL type checking.
        comp = CONFIG / 'components/release-images/policy.yaml'
        spec = one(yaml.safe_load_all(comp.read_text()), 'ValidatingAdmissionPolicy', NAME)['spec']
        variables = {v['name']: v['expression'] for v in spec['variables']}
        self.assertEqual(spec['variables'][0]['name'], 'registry')
        self.assertIn('initContainers', variables['declaredContainers'])
        check = spec['validations'][0]['expression']
        zero_pattern = re.search(r"!c.image.matches\('([^']+)'\)", check).group(1)
        pattern = ast.literal_eval(variables['imageFormat'])
        for env in ENVS:
            patches = [p for p in overlay(env)['patches'] if p.get('target', {}).get('name') == NAME]
            self.assertEqual(len(patches), 1)
            patch, = yaml.safe_load(patches[0]['patch'])
            self.assertEqual((patch['op'], patch['path']), ('replace', '/spec/variables/0/expression'))
            registry = ast.literal_eval(patch['value'])
            self.assertEqual(registry, f'acrshopsphere{env}.azurecr.io')
            repo = registry + '/shopsphere/payment'
            digest = '@sha256:' + 'd' * 64
            cases = [(repo + digest, True), (repo + ':abc-2' + digest, True),
                     (repo + ':release', False), (repo + '@sha256:' + '0' * 64, False),
                     (repo + digest[:-1], False), (repo + digest.upper(), False),
                     (repo + '-other' + digest, False), ('other.azurecr.io/shopsphere/payment' + digest, False),
                     (repo + ':bad:tag' + digest, False), (repo + '/sub' + digest, False)]
            for image, expected in cases:
                with self.subTest(env=env, image=image):
                    self.assertEqual(bool(image.startswith((repo + '@', repo + ':')) and
                                          re.fullmatch(pattern, image) and not re.search(zero_pattern, image)), expected)

    def test_availability_inputs(self):
        for env, minimum in ENVS.items():
            chart, namespace, files = helm_inputs(env, 'notification')
            self.assertEqual(namespace, 'shop')
            self.assertEqual([p.relative_to(ROOT).as_posix() for p in files], [
                'gitops/apps/notification/values.yaml', f'gitops/envs/{env}/values.yaml',
                f'gitops/envs/{env}/apps/notification.yaml'])
            self.assertTrue(load(files[0])['autoscaling']['keda']['enabled'])
            worker = load(files[-1])
            self.assertEqual(worker['autoscaling']['keda']['minReplicas'], minimum)
            self.assertEqual(worker['pdb'], {'enabled': True, 'maxUnavailable': 1})
            self.assertIn('minReplicaCount: {{ .Values.autoscaling.keda.minReplicas }}',
                          (chart / 'templates/autoscaling.yaml').read_text())
        prod = load(ROOT / 'gitops/envs/prod/values.yaml')
        self.assertEqual(prod['rollout']['blueGreen']['previewReplicaCount'], prod['autoscaling']['hpa']['minReplicas'])


@unittest.skipUnless(os.environ.get('RENDER') == '1', 'set RENDER=1 for binary render contracts')
class RenderContracts(unittest.TestCase):
    def test_cluster_render(self):
        cmd = ['kustomize', 'build'] if shutil.which('kustomize') else ['kubectl', 'kustomize']
        for env in ENVS:
            data = subprocess.check_output(cmd + [str(CONFIG / 'overlays' / env)], text=True)
            docs = list(yaml.safe_load_all(data))
            policy = one(docs, 'ValidatingAdmissionPolicy', NAME)['spec']
            self.assertEqual(ast.literal_eval(policy['variables'][0]['expression']), f'acrshopsphere{env}.azurecr.io')
            self.assertEqual(one(docs, 'ValidatingAdmissionPolicyBinding', NAME)['spec']['validationActions'], ['Warn', 'Audit'])
            sig = one(docs, 'ImageValidatingPolicy', 'verify-shopsphere-images')['spec']
            self.assertEqual((sig['validationActions'], sig['failurePolicy']), (['Deny'], 'Fail'))

    def test_chart_render(self):
        for env, floor in ENVS.items():
            for name in ('notification', 'payment'):
                chart, ns, files = helm_inputs(env, name)
                cmd = ['helm', 'template', name, str(chart), '--namespace', ns]
                for p in files:
                    cmd.extend(['-f', str(p)])
                docs = list(yaml.safe_load_all(subprocess.check_output(cmd, text=True)))
                pdb = one(docs, 'PodDisruptionBudget', name)['spec']
                self.assertEqual(pdb['maxUnavailable'], 1)
                workload = one(docs, 'Deployment' if name == 'notification' else 'Rollout', name)['spec']
                self.assertEqual(pdb['selector'], workload['selector'])
                if name == 'notification':
                    so = one(docs, 'ScaledObject', name)['spec']
                    self.assertEqual((so['minReplicaCount'], so['scaleTargetRef']['name']), (floor, name))
                    self.assertFalse(any(d and d['kind'] == 'HorizontalPodAutoscaler' for d in docs))
                elif env == 'prod':
                    self.assertEqual(workload['strategy']['blueGreen']['previewReplicaCount'], 3)
                    self.assertEqual(one(docs, 'HorizontalPodAutoscaler', name)['spec']['minReplicas'], 3)


if __name__ == '__main__':
    unittest.main()
