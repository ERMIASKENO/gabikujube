"""Offline acceptance and configuration tests; no kubeconfig or network access."""

import contextlib
import io
import json
from datetime import datetime, timedelta, timezone
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

import yaml

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts/ops'))
import dev_readiness as gate

SHA = 'a' * 40


def nodes():
    return [dict(metadata={'name': f'{role}-{i}', 'labels': {'kubernetes.azure.com/mode': role}},
                 spec={'providerID': 'azure://' + gate.NODE_GROUP + 'providers/Microsoft.Compute/vm/x'},
                 status={'conditions': [{'type': 'Ready', 'status': 'True'}]})
            for i in range(2) for role in ('system', 'user')]


def apps():
    out = []
    for name in gate.APPS:
        git = {'repoURL': gate.REPO, 'targetRevision': 'main'}
        spec = {'destination': {'server': 'https://kubernetes.default.svc'}}
        sync = {'status': 'Synced'}
        if name in ('root', 'cluster-config'):
            spec['source'] = dict(git, path='gitops/clusters/dev' if name == 'root' else 'gitops/cluster-config/overlays/dev')
            sync['revision'] = SHA
        else:
            chart = name == gate.STACK
            source = ({'repoURL': 'https://prometheus-community.github.io/helm-charts', 'targetRevision': '94.1.0', 'chart': name}
                      if chart else dict(git))
            source['helm'] = {'valueFiles': [f'$values/gitops/envs/dev/{"platform" if chart else "apps"}/{name}.yaml']}
            spec['sources'] = [source, dict(git, ref='values')]
            sync['revisions'] = [source['targetRevision'] if chart else SHA, SHA]
        out.append({'metadata': {'name': name, 'labels': {'env': 'dev'}}, 'spec': spec,
                    'status': {'sync': sync, 'health': {'status': 'Healthy'}}})
    return out


def evaluated(now):
    return {'status': 'success', 'data': {'groups': [{'name': 'shopsphere.dev.readiness', 'rules': [
        {'name': n, 'health': 'ok', 'state': 'inactive', 'lastEvaluation': now.isoformat()} for n in sorted(gate.ALERTS)]}]}}


class Acceptance(unittest.TestCase):
    def setUp(self):
        self.catalog = json.loads(gate.CATALOG.read_bytes())
        self.pages = {'/': b'<title>ShopSphere</title><nav id="departments">', '/api/products': json.dumps(self.catalog).encode()}
        for query, ids in (
            ('department=women&category=casual-shoes&q=suede', ('sku-1009',)),
            ('department=men&category=casual-clothing', ('sku-1012', 'sku-1013', 'sku-1014')),
            ('department=children&category=toys', ('sku-1037', 'sku-1038', 'sku-1039')),
        ):
            self.pages['/api/products?' + query] = json.dumps([p for p in self.catalog if p['id'] in ids]).encode()

    def test_end_to_end_mock_enforces_gets_context_and_paths(self):
        answers = [{'items': nodes()}, {'items': apps()}, {'spec': {'ports': [{'name': 'web', 'port': 9090}]}},
                   evaluated(datetime.now(timezone.utc))]
        outputs = [Mock(stdout=json.dumps(o).encode()) for o in answers]
        with patch.object(gate.subprocess, 'run', side_effect=outputs) as kubectl, \
             patch.object(gate, 'get_public', side_effect=lambda path, _: self.pages[path]) as http, \
             contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(gate.main(['--context', 'my-dev', '--revision', SHA]), 0)
        cmds = [call.args[0] for call in kubectl.call_args_list]
        self.assertTrue(all(c[:5] == ['kubectl', '--context', 'my-dev', '--request-timeout=12s', 'get'] for c in cmds))
        self.assertEqual([c[5] for c in cmds], ['nodes', 'applications.argoproj.io', 'service', '--raw'])
        self.assertIn('/services/http:kube-prometheus-stack-prometheus:web/proxy/api/v1/rules?', cmds[-1][-1])
        self.assertEqual([c.args[0] for c in http.call_args_list], list(self.pages))

    def test_wrong_cluster_stops_before_https_or_followup_queries(self):
        data = nodes()
        data[0]['spec']['providerID'] = 'azure:///subscriptions/not-dev/nodes/x'
        with patch.object(gate.subprocess, 'run', return_value=Mock(stdout=json.dumps({'items': data}))) as kubectl, \
             patch.object(gate, 'get_public') as http, contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(gate.main(['--context', 'wrong', '--revision', SHA]), 1)
        kubectl.assert_called_once()
        http.assert_not_called()

    def test_missing_pool_or_unready_node(self):
        data = nodes()
        with self.assertRaisesRegex(ValueError, 'pool role'):
            gate.cluster(data[:-1])
        data[0]['status']['conditions'][0]['status'] = 'False'
        with self.assertRaisesRegex(ValueError, 'not Ready'):
            gate.cluster(data)

    def test_missing_or_stale_argo_sources(self):
        for change in ('missing', 'values behind', 'wrong chart', 'prod root', 'unhealthy', 'short revisions'):
            data = apps()
            by_name = {app['metadata']['name']: app for app in data}
            if change == 'missing':
                data.pop()
            elif change == 'values behind':
                by_name['frontend']['status']['sync']['revisions'][1] = 'b' * 40
            elif change == 'wrong chart':
                by_name[gate.STACK]['status']['sync']['revisions'][0] = '0.0.0'
            elif change == 'prod root':
                by_name['root']['spec']['source']['path'] = 'gitops/clusters/prod'
            elif change == 'unhealthy':
                by_name['inventory']['status']['health']['status'] = 'Degraded'
            else:
                by_name['product-catalog']['status']['sync']['revisions'].pop()
            with self.subTest(change=change), self.assertRaises(ValueError):
                gate.gitops(data, SHA)

    def test_prometheus_absent_stale_pending_or_failed(self):
        now = datetime.now(timezone.utc)
        for change in ('missing group', 'missing rule', 'stale', 'pending', 'error'):
            data = evaluated(now)
            groups = data['data']['groups']
            rule = groups[0]['rules'][0]
            if change == 'missing group':
                groups.clear()
            elif change == 'missing rule':
                groups[0]['rules'].pop()
            elif change == 'stale':
                rule['lastEvaluation'] = (now - timedelta(minutes=10)).isoformat()
            elif change == 'pending':
                rule['state'] = 'pending'
            else:
                rule['health'] = 'err'
            with self.subTest(change=change), self.assertRaises(ValueError):
                gate.rules(data, now)

    def test_rejects_old_catalogue_or_ignored_department(self):
        for change in ('old', 'ignored', 'duplicate', 'wrong HTML'):
            data = dict(self.pages)
            if change == 'old':
                data['/api/products'] = json.dumps(self.catalog[:6])
            elif change == 'ignored':
                data['/api/products?department=children&category=toys'] = data['/api/products']
            elif change == 'duplicate':
                data['/api/products'] = json.dumps(self.catalog + self.catalog[:1])
            else:
                data['/'] = b'Gateway sign-in'
            with self.subTest(change=change), self.assertRaises(ValueError):
                gate.browse(lambda p, _: data[p], self.catalog)

    def test_public_redirect_not_followed(self):
        with patch.object(gate.http.client, 'HTTPSConnection') as conn:
            response = conn.return_value.getresponse.return_value
            response.status = 302
            with self.assertRaisesRegex(ValueError, '302'):
                gate.get_public('/', 'text/html')
            conn.return_value.request.assert_called_once_with('GET', '/', headers={'Accept': 'text/html'})

    def test_default_and_opt_in_paging_contract(self):
        dev = ROOT / 'gitops/envs/dev'
        values = yaml.safe_load((dev / 'platform/kube-prometheus-stack.yaml').read_text())
        default = values['alertmanager']
        self.assertNotIn('secrets', default['alertmanagerSpec'])
        self.assertEqual(default['config']['route'], {'receiver': 'null', 'routes': []})
        self.assertEqual(default['config']['receivers'], [{'name': 'null'}])
        rules = values['additionalPrometheusRulesMap']['dev-readiness']['groups'][0]['rules']
        self.assertEqual({r['alert'] for r in rules}, gate.ALERTS)
        self.assertTrue(all(r['labels']['environment'] == 'dev' and 'or vector(0)' in r['expr'] for r in rules))
        enabled = yaml.safe_load((dev / 'optional/pagerduty.values.yaml').read_text())['alertmanager']
        self.assertEqual(enabled['alertmanagerSpec']['secrets'], ['pagerduty'])
        self.assertEqual(enabled['config']['route']['routes'][0]['matchers'], ['environment="dev"', 'severity="page"'])
        receiver = enabled['config']['receivers'][1]
        self.assertEqual(enabled['config']['route']['routes'][0]['receiver'], receiver['name'])
        self.assertEqual(receiver['pagerduty_configs'], [{'routing_key_file': '/etc/alertmanager/secrets/pagerduty/routing-key', 'send_resolved': True}])


if __name__ == '__main__':
    unittest.main()
