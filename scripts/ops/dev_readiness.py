"""Read-only acceptance gate after an authorized dev resume or GitOps promotion."""

import argparse
import http.client
import json
import re
import subprocess
import sys
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import urlencode

HOST = 'shopsphere-dev-056836ea.westeurope.cloudapp.azure.com'
NODE_GROUP = '/subscriptions/056836ea-5432-4f01-8fb0-dac190fd9759/resourcegroups/rg-shopsphere-dev-nodes/'
REPO = 'https://github.com/ERMIASKENO/gabikujube.git'
STACK = 'kube-prometheus-stack'
APPS = ('root', 'cluster-config', STACK, 'frontend', 'product-catalog', 'inventory')
ALERTS = {'DevFrontendUnavailable', 'DevCatalogueUnavailable', 'DevGatewayCertificateAtRisk'}
CATALOG = Path(__file__).resolve().parents[2] / 'apps/product-catalog/catalog.json'


def require(ok, message):
    if not ok:
        raise ValueError(message)


def cluster(nodes):
    counts = Counter()
    for node in nodes:
        require(NODE_GROUP in node['spec']['providerID'].lower(), 'unexpected AKS node resource group/subscription')
        name = node['metadata']['name']
        require(any(c['type'] == 'Ready' and c['status'] == 'True' for c in node['status']['conditions']), f'{name}: not Ready')
        if not node['spec'].get('unschedulable'):
            counts[node['metadata']['labels']['kubernetes.azure.com/mode'].lower()] += 1
    require(counts['system'] >= 2 and counts['user'] >= 2, f'expected two schedulable nodes per dev pool role, found {dict(counts)}')


def gitops(items, revision):
    apps = {app['metadata']['name']: app for app in items}
    for name in APPS:
        require(name in apps, f'{name}: missing Argo Application')
        app = apps[name]
        spec, status = app['spec'], app['status']
        sync = status['sync']
        require(status['health']['status'] == 'Healthy' and sync['status'] == 'Synced', f'{name}: not Healthy/Synced')
        require(spec['destination']['server'] == 'https://kubernetes.default.svc', f'{name}: unexpected destination')
        if name in ('root', 'cluster-config'):
            path = 'gitops/clusters/dev' if name == 'root' else 'gitops/cluster-config/overlays/dev'
            require(spec['source']['path'] == path, f'{name}: not a dev source')
            sources, revisions = [spec['source']], [sync.get('revision')]
        else:
            require(app['metadata']['labels']['env'] == 'dev', f'{name}: not a dev application')
            sources, revisions = spec['sources'], sync.get('revisions') or []
            require(len(sources) == len(revisions) == 2, f'{name}: expected both resolved source revisions')
            expected_values = (f'$values/gitops/envs/dev/platform/{name}.yaml' if name == STACK
                               else f'$values/gitops/envs/dev/apps/{name}.yaml')
            require(expected_values in sources[0]['helm']['valueFiles'] and sources[1].get('ref') == 'values',
                    f'{name}: not using the intended dev values')
        for index, (source, observed) in enumerate(zip(sources, revisions)):
            if name == STACK and index == 0:
                require(source.get('chart') == STACK and source['repoURL'] == 'https://prometheus-community.github.io/helm-charts'
                        and observed == source['targetRevision'], f'{name}: wrong chart or chart version')
            else:
                require(source['repoURL'] == REPO and source['targetRevision'] == 'main' and observed == revision,
                        f'{name}: expected main at {revision}, observed {observed}')


def rules(response, now):
    require(response['status'] == 'success', 'Prometheus rules API unsuccessful')
    groups = [g for g in response['data']['groups'] if g['name'] == 'shopsphere.dev.readiness']
    require(len(groups) == 1, 'Prometheus has not loaded exactly one dev readiness group')
    records = {r['name']: r for r in groups[0]['rules']}
    for name in sorted(ALERTS):
        require(name in records, f'{name}: missing from loaded rules')
        rule = records[name]
        require(rule['health'] == 'ok' and rule['state'] == 'inactive', f'{name}: {rule.get("health")} / {rule.get("state")}')
        age = (now - datetime.fromisoformat(rule['lastEvaluation'].replace('Z', '+00:00'))).total_seconds()
        require(-30 <= age <= 180, f'{name}: stale evaluation ({age:.0f}s)')


def get_public(path, media_type):
    connection = http.client.HTTPSConnection(HOST, timeout=10)  # default CA + hostname verification; no redirects
    try:
        connection.request('GET', path, headers={'Accept': media_type})
        res = connection.getresponse()
        require(res.status == 200 and res.headers.get_content_type() == media_type, f'GET {path}: HTTP {res.status}, {res.headers.get_content_type()}')
        body = res.read(1024 * 1024 + 1)
        require(len(body) <= 1024 * 1024, f'GET {path}: response over 1 MiB')
        return body
    finally:
        connection.close()


def products(rows):
    require(isinstance(rows, list) and rows, 'expected a nonempty catalogue array')
    result = {p['id']: p for p in rows}
    require(len(result) == len(rows), 'duplicate catalogue SKU')
    return result


def browse(fetch, fixture):
    html = fetch('/', 'text/html')
    require(b'<title>ShopSphere</title>' in html and b'id="departments"' in html, 'missing ShopSphere department storefront')
    expected = products(fixture)
    all_products = products(json.loads(fetch('/api/products', 'application/json')))
    require(all_products == expected, f'catalogue differs from release fixture (expected {len(expected)}, saw {len(all_products)})')
    for department, category, query, exemplar in (
        ('women', 'casual-shoes', 'suede', 'Sienna Suede Ankle Boots'),
        ('men', 'casual-clothing', '', 'Port Oxford Shirt'),
        ('children', 'toys', '', 'Bramble Teddy Bear'),
    ):
        subset = {k: p for k, p in expected.items() if department in p['departments'] and p['category'] == category
                  and query in (p['name'] + ' ' + p['description']).lower()}
        params = {'department': department, 'category': category}
        if query:
            params['q'] = query
        actual = products(json.loads(fetch('/api/products?' + urlencode(params), 'application/json')))
        require(actual == subset and exemplar in {p['name'] for p in actual.values()}, f'{department}: filter or {exemplar} missing')
    return len(expected)


def run(context, revision):
    require(re.fullmatch('[0-9a-f]{40}', revision), 'use the full expected main commit SHA')

    def kube(*args):
        cmd = ['kubectl', '--context', context, '--request-timeout=12s', 'get', *args]
        result = subprocess.run(cmd, check=True, stdout=subprocess.PIPE, timeout=25)
        return json.loads(result.stdout)

    cluster(kube('nodes', '-o', 'json')['items'])
    print('PASS: dev nodes Ready and schedulable capacity present')
    gitops(kube('applications.argoproj.io', *APPS, '-n', 'argocd', '-o', 'json')['items'], revision)
    print(f'PASS: {len(APPS)} named Argo applications healthy at expected sources ({revision})')
    svc = f'{STACK}-prometheus'
    service = kube('service', svc, '-n', 'monitoring', '-o', 'json')
    ports = [p['name'] for p in service['spec']['ports'] if p['port'] == 9090]
    require(len(ports) == 1, f'{svc}: missing Prometheus port 9090')
    prefix = f'/api/v1/namespaces/monitoring/services/http:{svc}:{ports[0]}/proxy'
    result = kube('--raw', prefix + '/api/v1/rules?type=alert&rule_group%5B%5D=shopsphere.dev.readiness')
    rules(result, datetime.now(timezone.utc))
    print('PASS: dev pod and gateway certificate rules loaded, recently evaluated, inactive')
    count = browse(get_public, json.loads(CATALOG.read_bytes()))
    print(f'PASS: trusted HTTPS, storefront, {count} catalogue items and Women/Men/Children filters')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--context', required=True, help='explicit kubeconfig context for the dev AKS cluster')
    parser.add_argument('--revision', required=True, help='full Git commit expected in Argo and checked out locally')
    args = parser.parse_args(argv)
    try:
        run(args.context, args.revision)
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError, http.client.HTTPException) as exc:
        print(f'FAIL: {exc}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
