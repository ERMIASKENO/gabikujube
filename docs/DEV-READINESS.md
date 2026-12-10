# Accept a dev resume or promotion

**Decision:** hand the storefront back to testers only when the following command exits 0. A green build, four running VMs, or an Argo badge alone does not establish that the released catalogue is reachable. These checks do not start a stopped environment, sync Argo, sign in a customer, touch a cart, submit an order or call a payment endpoint.

## Run the read-only gate

1. A platform operator has already resumed **dev** through the usual `scripts/ops/pause-resume.sh` procedure. Wait for the intended `main` merge to reconcile, not the PR head or the image build SHA. Use a clean checkout of that **exact main commit** (including its catalogue fixture and this script).
2. Use Python 3.11+, Git, `kubectl` and an already authenticated dev kubeconfig. Run from an approved network with AKS API access, dev storefront DNS/HTTPS, a trusted TLS CA bundle and an accurate UTC clock. No Azure CLI, browser login, Grafana password or PagerDuty key is used by this check.
3. Read permissions: list nodes; get the named Argo `applications.argoproj.io` in `argocd`; get Service `kube-prometheus-stack-prometheus` and GET its `services/proxy` subresource in `monitoring` (Prometheus rules API). Do not grant admin, secret reads, pod exec, or broaden an IP allowlist for this check. Review service-proxy access with the cluster owner; an existing authorized operator can run the gate if the tester lacks it.

```sh
python3 scripts/ops/dev_readiness.py --context aks-shopsphere-dev --revision "$(git rev-parse HEAD)"
```

If your context has a different local alias, change **only** `--context`; node provider IDs must still belong to the HeiTest dev subscription and node resource group. The gate checks:

| Stage | Passing evidence | If it fails |
| --- | --- | --- |
| Cluster | All returned nodes Ready; ≥2 uncordoned system and ≥2 uncordoned user nodes | Verify the context, node group, pool recovery and scheduling events. Do not enlarge the pools as a first response. |
| Delivery | `root`, `cluster-config`, `frontend`, `inventory`, `product-catalog` and `kube-prometheus-stack` Healthy/Synced. Both app Git sources must match the full intended SHA; the monitoring chart compares its version separately from its Git values SHA. | Inspect the named Application's source, sync status, conditions and operation history. During reconciliation, wait and rerun. Don't accept an old catalogue promotion. |
| Monitoring | Existing Prometheus returns all three dev rules, evaluated successfully within 3 minutes, inactive (not even pending). | In Prometheus inspect the rule group `shopsphere.dev.readiness`, `kube_pod_status_ready` and `certmanager_certificate_expiration_timestamp_seconds`. Missing series deliberately fail. Inspect Rollouts/pods and cert-manager's `istio-ingress/shop-tls` Certificate as appropriate. A 403/timeout is missing read access or connectivity, not a pass. |
| Customer path | TLS-verified GET of the department storefront and exact catalogue fixture, then matching Women / casual shoes / suede, Men / casual clothing, and Children / toys results. No redirects, POSTs or checkout. | Check DNS, TLS, gateway and catalogue image/revision; a 200 HTML login or an old six-item catalogue fails. This is not a browser interaction or stock/checkout test. |

Each step is bounded and fails closed. Exit 1 means acceptance failed; invalid CLI usage exits 2. Record expected SHA, UTC time, duration and the first failing stage. Cancel planned tests while dev is intentionally stopped; neither Prometheus nor Alertmanager inside a stopped cluster can report an outage.

**Dev SLO proposal, not measured availability:** ≥95% of planned staffed resume windows in a rolling 30 days pass this gate within 15 minutes of the authorized resume completing. Numerator: windows passing by that deadline; denominator: all planned windows actually resumed, including missing/late results as failures. Count a window only once; keep dated results in the team's release log because the dev metrics store retains only three days. Grading no windows = no data. This is not a production or checkout SLO.

## Optional paging: disabled until an owner proves delivery

The active dev Helm values keep a single Prometheus/Alertmanager/Grafana replica and a **null receiver**. Three inexpensive rules reuse existing kube-state-metrics and cert-manager scrapes: no observed Ready frontend/catalogue for 10 minutes, or TLS lifetime under 7 days / missing expiry metric for 15 minutes. A missing scrape is also actionable; the alerts do not distinguish it from a deleted component. There is no always-on external probe. No new pods, disks, egress rules, Terraform resources or changes to pause/resume are required. The €200 dev resource-group budget is an alert, not a spending cap or complete subscription coverage.

1. Identify a consenting dev on-call owner, approved test window and **non-production** PagerDuty Events v2 integration. Confirm approved egress from Alertmanager to its events endpoint before enabling. Do not loosen a firewall or log the integration key. Use the organization's existing approved secret handoff to provision `monitoring/pagerduty` with key `routing-key`; the existing base receiver already uses the corresponding Alertmanager secret-file convention. Verify the key's presence with the secret custodian without printing it. The current `azure-keyvault` ClusterSecretStore permits `shop` only; do **not** assume ESO can mirror to `monitoring`, broaden the store, or commit a Secret or sealed placeholder here. If no approved provisioning path is available, **leave paging off**.
2. Only after the Secret exists, merge the keys in [`gitops/envs/dev/optional/pagerduty.values.yaml`](../gitops/envs/dev/optional/pagerduty.values.yaml) into the active [`gitops/envs/dev/platform/kube-prometheus-stack.yaml`](../gitops/envs/dev/platform/kube-prometheus-stack.yaml) in a reviewed change: preserve the existing keys/replica count and replace the `routes` and `receivers` arrays. The optional fragment is outside the ApplicationSet's value-file paths and does nothing by itself. Only `environment=dev,severity=page` alerts route to the dev integration. No ticket, Watchdog or inherited catch-all receiver should page.
3. **Prove real delivery without breaking the shop.** In a separate, approved, reversible dev GitOps change add `DevPagingDrill` to this rule group with `expr: vector(1)`, `for: 1m`, labels `{environment: dev, severity: page, service: drill}` and a drill summary. Observe it firing in Prometheus and Alertmanager; verify the intended person actually receives and acknowledges the **test** incident. Record UTC times, receiver and incident reference (not the key). Change the drill expression to `vector(0) > 0` so it returns **no series**; verify resolved delivery on the same incident, then remove the drill rule. Do not induce a real service outage. A visible alert is not proof of paging: if no notification arrives, inspect routing, silences, notification errors, provider status and approved egress with the owner. Never mark paging tested until receipt and resolution are confirmed.
4. **Roll back:** revert only the receiver opt-in; wait for healthy monitoring/valid configuration before the custodian removes or rotates the now-unused secret. Revert the dev readiness rule change independently if necessary. No new database or image migrations. For a storefront regression freeze promotion, follow [the storefront rollback order](STOREFRONT-CATALOG.md), and retest against the new rollback merge SHA and its intended catalogue contents. Reverting to pre-department images is a degraded recovery, not a pass of this gate. No production guarantee follows from any dev check.

## Validate changes offline

From the repository root with Python 3.11+ and PyYAML (test dependency only):

```sh
python3 -m unittest discover -s scripts/tests -p 'test_dev_readiness.py' -v
```

These mocks cover wrong cluster/pool, old/missing Git revisions, wrong chart or environment, missing/stale/failing rule evaluation, catalogue/filter regressions, redirects and silent-by-default routing. For an operator's pre-merge chart check, run `helm template kube-prometheus-stack prometheus-community/kube-prometheus-stack --version 94.1.0 -n monitoring -f gitops/platform/values/kube-prometheus-stack.yaml -f gitops/envs/dev/platform/kube-prometheus-stack.yaml` with the approved upstream Helm repo configured; add the optional fragment last to preview opt-in differences. Rendering alone does not prove a running scrape, TLS or paging.
