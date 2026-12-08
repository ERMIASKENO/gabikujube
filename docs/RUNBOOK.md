# Runbook

All production changes go through Git. Commands below are for **observing**
and for the few **sanctioned imperative actions** (rollout abort/promote).
Anything else done with kubectl gets reverted by Argo CD self-heal. That's intended.

## Access

```bash
az login                                         # test tenant: az login --tenant <tenant>
scripts/ops/aks-ops.sh credentials --env dev     # kubeconfig + a first `kubectl get nodes`
scripts/ops/aks-ops.sh status --env dev          # power state, versions, node pools, add-ons
scripts/ops/aks-ops.sh api-access --env dev      # which addresses may use kubectl, and whether this shell is one of them; allow-my-address admits it
scripts/ops/pause-resume.sh status --env dev     # running, paused or partly-paused (cluster and PostgreSQL); pause / resume change it
scripts/ops/cluster-diagnose.sh                  # why is something not synced / not healthy? (read-only)
scripts/ops/refresh-secrets.sh                   # read every secret from Key Vault again now, not within the hour
scripts/ops/smoke-test.sh --base-url https://<host>   # the shop end to end through the gateway; add --insecure while the certificate is self-signed
scripts/ops/smoke-test.sh --base-url https://<host> --checkout   # the same, plus one real order: new account, sign-in, cart, checkout, order read back (uses one unit of sku-1001)
scripts/ops/smoke-test.sh --base-url https://<host> --sign-in-limit   # the same, plus: wrong sign-ins are refused with 429 after the limit (no account is touched); combines with --checkout
```

`cluster-diagnose.sh` is the first thing to run when an application is not Synced + Healthy:
it lists the applications with the message of their last sync and the resources that hold
them up, the pods that are not ready with the reason, the last log lines of containers that
crash, the gateway with its address, and the latest warning events.

`credentials` works for both sign-in models: clusters with local accounts hand out a
client-certificate kubeconfig, Entra-enabled clusters go through `kubelogin`. A private
API server is only reachable from inside the network (ops VM via Bastion).

### Argo CD (dev)

Argo CD is published through the shop gateway, under a path of the shop's name:
`https://shopsphere-dev-056836ea.westeurope.cloudapp.azure.com/argocd`. It uses the address, the port and the
certificate of the shop, so it opens for exactly the addresses that may open the shop
("Who can reach the dev shop" below) and for nobody else. Sign-in is Entra ID single
sign-on; administrators are listed by object ID in `gitops/bootstrap/argocd-values-dev.yaml`.

| Task | How |
|---|---|
| Open Argo CD when the gateway is down | `kubectl port-forward svc/argocd-server -n argocd 8080:80`, then `http://localhost:8080/argocd` (plain HTTP, on your own machine only; sign-in works there too) |
| Change a setting of Argo CD (path, sign-in, sizing) | edit `gitops/bootstrap/argocd-values-dev.yaml`, merge, then `scripts/bootstrap/bootstrap-cluster.sh --env dev --resource-group rg-shopsphere-dev --cluster aks-shopsphere-dev`: Argo CD is the one chart that is installed by hand, a merge alone changes nothing |
| Change the address Argo CD is opened at | the same file (`configs.cm.url`, `additionalUrls`, the route), then tell Entra ID: `scripts/bootstrap/argocd-sso.sh --redirect-uri <address>/auth/callback`, once per address. The list replaces the registered one, so name all of them |
| `/argocd` answers `404` | the route is not attached to the gateway: `kubectl get httproute argocd-server -n argocd -o jsonpath='{.status.parents[*].conditions}'` gives the reason. `NotAllowedByListeners`: the `https` listener of the dev overlay does not admit the `argocd` namespace (`gitops/cluster-config/overlays/dev/kustomization.yaml`) or that change is not synced yet. No route at all: `bootstrap-cluster.sh` has not run since the route was added |
| The sign-in ends at Microsoft with `AADSTS50011` (redirect URI mismatch) | the address is not registered: run `argocd-sso.sh` with both redirect URIs, see the comment at the top of the script |
| The page loads without styles, or keeps redirecting | `server.rootpath` and the path of the route differ, or `configs.cm.url` does not end in the same path |

Whoever is admitted to the shop reaches this sign-in page. Before `public_ingress.sources`
goes back to `["Internet"]`, decide whether Argo CD should stay published: remove
`server.httproute` from the values file and run `bootstrap-cluster.sh` to take it off the gateway.

## Releases

| Task | How |
|---|---|
| Watch a rollout | `kubectl argo rollouts get rollout cart -n shop --watch` |
| Abort a canary now | `kubectl argo rollouts abort cart -n shop` (traffic → stable immediately), then revert the digest PR |
| Promote payment (blue-green) | check `RolloutPreview` dashboard + smoke Job, then `kubectl argo rollouts promote payment -n shop` |
| Roll back after promotion | `kubectl argo rollouts undo payment -n shop` within the 10-min scale-down delay (blue still running), then revert in Git |
| Freeze deploys | Argo CD sync windows (Fri 16:00 → Mon 06:00 for `shop`); manual sync still allowed for hotfixes |

## Error budget burn

1. Grafana → *ShopSphere – Golden Signals* → pick the service, then compare `destination_version`.
   If only the new version errors, abort the rollout.
2. Tempo: open an exemplar trace from the error panel and find the failing hop.
3. Loki: `{namespace="shop", app="<svc>"} |= "error" | json`
4. Check dependencies: Service Bus / Redis / PostgreSQL metrics in Azure Monitor, and
   `kubectl get externalsecret -n shop` (secret sync failures).

## Common failures

| Symptom | Likely cause | Fix |
|---|---|---|
| A deploy of selected components stops with `Moved resource instances excluded by targeting` | the code gave a resource a new address (a `moved` block) and the selected components do not include it, so Terraform refuses to guess. Nothing was changed | deploy the component that owns the resource once (the message names it, e.g. `module.keyvault` is component `keyvault`), then repeat the deploy |
| Applications stay `OutOfSync`, one shows `being deleted` | an Application (or the root app) was deleted while it still had work to do; it never syncs again and whatever waits for it waits forever | run `scripts/bootstrap/bootstrap-cluster.sh` again: it ends the half-finished removal, keeps what is installed and recreates the Application from Git |
| A namespace stays `Terminating` | an object in it still carries a finalizer; `cluster-diagnose.sh` names it | `bootstrap-cluster.sh` clears finalizers left behind by Argo CD sync hooks; anything else belongs to its own controller |
| A job or pod logs `password authentication failed for user "shopadmin"` | the server and the Key Vault secret hold different passwords: the apply that created the server stopped before the secret was written (the password is generated anew in every run) | rotate: bump `secret_version` in `envs/<env>.tfvars`, `scripts/ops/tf.sh <env> apply data`, then `scripts/ops/refresh-secrets.sh` (`bootstrap-cluster.sh` runs it too and starts the failed sync again) |
| An application logs `read ECONNRESET` / `socket closed` for an Azure service right after connecting | the sidecar closes it: the port is registered as `TLS` in `istio/egress.yaml` and the client sends no server name (SNI), or the host/port is not registered at all (egress is `REGISTRY_ONLY`) | register the port as `TCP`, or make the client send SNI; add missing hosts and ports to `egress.yaml` and to the `allow-azure-paas` NetworkPolicy |
| The dev shop does not open: the browser waits and reports a timeout, or the smoke test says `no answer within 10s` at its first check | the address you come from is not admitted: `public_ingress.sources` in `envs/dev.tfvars` lists who may reach the shop, and your public address changed or you run from another place (Azure Cloud Shell has a different address in every session). Port 80 still answers (`404`), port 443 does not | see "Who can reach the dev shop" below: put the new address in `sources` or set it back to `["Internet"]`, merge, deploy `network` |
| `kubectl` (or a script that uses it) waits and ends with `Unable to connect to the server` and a timeout, while `az` works | the address you come from is not admitted to the Kubernetes API: `aks.api_authorized_ip_ranges` in `envs/<env>.tfvars` lists who may connect. Azure Cloud Shell has a different address in every session; your own address may have changed. `scripts/ops/aks-ops.sh api-access --env dev` shows the list and whether this shell is on it | see "Who can reach the cluster API" below: `scripts/ops/aks-ops.sh allow-my-address --env dev` for this session, or the new address in the list, merge, deploy `aks` |
| Browser says `Not secure` for the dev shop | opened by IP address (the certificate is for the name only), or Let's Encrypt has not issued yet: `kubectl get certificate,challenge -n istio-ingress` and `kubectl describe challenge -n istio-ingress` show why. It needs port 80 from the internet: `public_ingress.ports` in `envs/dev.tfvars`, the `http` listener and NetworkPolicy port in the dev overlay | open the shop by its name; fix the cause, then `kubectl delete certificate shop-tls -n istio-ingress` (Argo CD recreates it and cert-manager retries at once instead of after an hour; the old certificate stays in use meanwhile) |
| Checkout answers `/api/orders -> 403` (or the smoke test fails at `place the order`) | orders need the access token of the user service; the gateway refuses the request without one (`require-jwt-for-orders`) and answers `401` for a token it cannot verify. The shop page asks for a sign-in before it orders; a page that still shows the bare `403` is an old frontend image. | publish the frontend (`images` workflow, service `frontend`) and merge its pull request; for `401` compare `JWT_ISSUER` in `gitops/envs/<env>/apps/user.yaml` with the issuer of `shop-jwt` in the overlay, and see `istio/jwks-access.yaml` for how the gateway gets the keys. `smoke-test.sh --checkout` names the step and prints the answer |
| Orders are placed but nothing reaches `notification`; the `order` log shows `event not published` | the order service could not hand its `OrderPlaced` event to Service Bus. Checkout does not wait for that: the event is sent in the background, so the customer still gets the order. The log line gives the reason and the whole event. `Service Bus did not take it`: the bus refused it or did not answer (15 seconds per attempt, retried by its client). In dev Service Bus has no private endpoint (Standard tier) and is reached on its public address, port 5671, which the `allow-azure-paas` NetworkPolicy must admit (dev overlay); elsewhere check the private endpoint, its DNS zone and the `Azure Service Bus Data Sender` role of the order identity. `1000 events are already waiting for Service Bus`: it has been unreachable for a while. `the service stopped before its turn`: a pod ended with events still waiting (it keeps sending for 10 seconds). Numbers: `order_events_total{result="sent"\|"failed"\|"dropped"}` and `order_events_waiting` | fix the path. The orders themselves are complete (stored, paid, cart emptied); an event that was given up is not sent again by itself, the log line holds what it said. The subscription `notification` of topic `order-events` shows whether events arrive. `kubectl logs -n shop -l app.kubernetes.io/name=order -c app --tail=-1 \| grep "order events"` shows where a pod sends them |
| Sign-in or checkout answers `503` with `account store unavailable` / `order store unavailable`, or a `user` or `order` pod does not become ready | the service cannot use its database. Accounts are in database `users`, orders in `orders`, on the environment's PostgreSQL server; each service gets its `DATABASE_URL` from Key Vault (`user-database-url`, `order-database-url`) and creates its table when it starts. The reason is in its log: `kubectl logs -n shop -l app.kubernetes.io/name=user --all-containers --tail=30` shows `account store not ready` with the cause (the pod stays not ready and tries again); `order` logs `could not prepare the orders table` and restarts. Meanwhile the previous version keeps serving | `password authentication failed`: see the row above (rotate, then `refresh-secrets.sh`). `database "users" does not exist` or a missing secret: deploy component `data`. A timeout: PostgreSQL itself (Azure portal), or port 5432 in `allow-azure-paas` |
| Checkout answers `502` with `downstream: Service Unavailable` | a service that `order` calls (cart, catalog, shipping, inventory, payment) has no ready pod; `order` passes the answer on. `kubectl get pods -n shop` shows which one is not ready. For `inventory` after a password rotation: its pods still hold the old password; they keep working on the connections they have and are refused when these are renewed, up to an hour later (`/readyz` then fails, `/healthz` does not, so the pod is neither ready nor restarted) | `kubectl delete pod -n shop -l app.kubernetes.io/name=<service>`: the new pods read the current Secret. Reloader (in `kube-system`) is meant to do this by itself when the Secret changes; it restarts Rollouts only with `isArgoRollouts: true` in `gitops/platform/values/reloader.yaml` |
| Sign-in answers `429` (the shop page says `Too many attempts`) | a sign-in limit, see "Sign-in limits" below. `too many sign-in attempts for this account`: the address was tried 5 times within 15 minutes, with whatever password; the `user` log has one line `sign-in attempts limit reached for an account` per account and window (the address itself is not logged). `too many requests`: one caller address sent more than 120 requests a minute to `/api/users` | wait: the answer carries `Retry-After` in seconds, and the count ends by itself. Signing in is possible again after the window, and a successful sign-in clears the count. If a limit is too tight for an environment, change it under `env:` in `gitops/envs/<env>/apps/user.yaml` (no new image needed) |
| `smoke-test.sh --sign-in-limit` says `wrong sign-ins in a row were all answered with 401, none with 429` | the `user` image that runs has no sign-in limit (older than the limit, or the rollout is still under way and old pods answer), or `SIGN_IN_ATTEMPTS` is set above 30 | `kubectl logs -n shop -l app.kubernetes.io/name=user -c app --tail=-1 \| grep "sign-in limits"` shows the limits a pod started with; no such line means an old image: publish `user` (`images` workflow) and merge its pull request |
| `pause-resume.sh resume` ends with `not ready after N seconds` and a list of pods | the cluster runs, some workloads are not back. `Pending, not ready`: the pod waits for a node, an image or a volume. `Running, not ready`: it started and its readiness check fails, for the shop most often the database (is PostgreSQL `Ready` in `pause-resume.sh status`?) or a secret. `last reported ready at ..., before this start`: the cluster has not heard from that pod since the start; when all pods say so, the clock of the machine that runs the script is ahead | `scripts/ops/cluster-diagnose.sh` gives the reason per pod. Running `resume` again is safe: it starts nothing that runs and repeats the checks (a longer wait: `--timeout 1800`) |
| `pause-resume.sh pause` ends with `did not stop, so PostgreSQL was left running` | Azure refused to stop the cluster; its answer is printed above the message. `The managed cluster has the following webhooks, that might prevent stop/start cluster operations`: the admission webhook it names matches every API group and resource and fails closed, so it also applies to the cluster-wide resources that AKS changes during a stop (nodes, leases, cluster roles). Seen with `protect-generation-labels` of Kyverno 1.19.2 and later. `busy`: another operation on the cluster is under way | nothing was stopped, the environment still works. For a busy cluster wait and repeat. For the Kyverno webhook: `features.protectGenerationLabels.enabled: false` in `gitops/platform/values/kyverno.yaml` removes it (it is set; the webhook returns when that setting is dropped), and `kubectl get validatingwebhookconfiguration kyverno-resource-validating-webhook-cfg -o jsonpath='{.webhooks[*].name}'` shows whether it is gone. For another webhook: `kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations` lists them; narrow its rules, limit it to namespaced resources or set its `failurePolicy` to `Ignore`, then repeat ("Stop and start an AKS cluster" in the Azure documentation describes it) |
| The `plan (dev)` check of a pull request, or a plan or apply, ends with `ServerStoppedError: Server 'psql-...' is in 'Stopped' state` | the environment is paused: Terraform cannot read the databases of a stopped PostgreSQL server. While paused, a plan also shows the user node pools going from 0 nodes to their real count, because Azure reports a stopped pool as empty | nothing is wrong with the change. `scripts/ops/pause-resume.sh resume --env <env>`, then re-run the check or the plan. Node pool sizes and counts can only be changed on a running cluster anyway |
| `refresh-secrets.sh` stops with `cannot read the ExternalSecrets of the cluster` | the shell is not connected to the cluster: a new Cloud Shell session starts without a kubeconfig | `scripts/ops/aks-ops.sh credentials --env <env>` (add `--subscription <id>` when the environment is not in the default subscription of `az`), then run it again. Until then the pods keep the old values: after a password rotation their new database connections are refused, and External Secrets catches up by itself only within the hour |
| A `user` or `order` pod logs `DATABASE_URL is not set` | it runs without a database and keeps accounts or orders in memory: they are lost at restart, and two replicas do not see each other's data. Meant for tests and docker compose only | `secretEnv` and `externalSecret` in `gitops/apps/<svc>/values.yaml` must name `DATABASE_URL` |
| Gateway `Programmed=False`, `no instances found`, events `violates PodSecurity` in `istio-ingress` | the namespace enforces a Pod Security level the add-on's gateway pods do not meet | `istio-ingress` enforces `baseline` (`namespaces.yaml`); do not raise it to `restricted` |
| Rollout `Degraded`, `InvalidSpec ... runs indefinitely` | a blue-green pre- or post-promotion analysis uses a template without an end (`count: 0`) | use a bounded template (`success-rate-window`) |
| `503 UF/URX` at the gateway | all endpoints ejected by outlier detection, or pods not ready | `kubectl get endpoints <svc>-stable -n shop`; check readiness / DestinationRule |
| `403 RBAC: access denied` | caller not in the service's `allowedCallers` | add the caller's SA in `gitops/apps/<svc>/values.yaml` |
| `ImagePullBackOff` + Kyverno event | image unsigned, or not built by `_build-service.yml@main` | promote via the pipeline; never push by hand |
| `AADSTS700213 / 70021` in CI | OIDC subject mismatch (job without the expected `environment:`) | use the environment the federated credential expects |
| Terraform `state blob is already locked` | a cancelled run left a lease | confirm no apply is running, then `terraform force-unlock <id>` from the ops VM |
| Rollout stuck `Paused` with analysis `Inconclusive` | no traffic to the canary | send traffic (smoke test) or extend the pause |
| KEDA not scaling notification | KEDA identity missing Service Bus role / federation | `kubectl describe scaledobject notification -n shop` |

## Sign-in limits

The user service limits sign-in itself (`apps/user/src/limits.js`); both limits answer
`429` with `Retry-After`:

* **Per account**: 5 attempts in 15 minutes for one e-mail address, right or wrong
  password, registered or not (the answer does not tell which). Counted in table
  `sign_in_attempts` of database `users`, so all replicas share the number and a restart
  does not clear it; a successful sign-in does. The table holds a hash of the address,
  never the address. When the count cannot be read or written, sign-in answers `503`
  rather than letting attempts through uncounted.
* **Per caller**: 120 requests a minute from one address to `/api/users`, counted in
  memory by each replica. It is a ceiling against floods, not an exact number: with
  two replicas a caller gets up to twice as many.
* The caller's address is the one the gateway reports (the last entry of
  `X-Forwarded-For`); what a caller writes into that header itself is ignored. The
  gateway Service runs with the add-on's default `externalTrafficPolicy: Cluster`, so
  the gateway can see the address of a cluster node instead of the visitor's: several
  visitors then share one per-caller count. The per-account limit does not depend on
  addresses. Behind Front Door there is one more proxy in front of the service: look
  at what the service receives before raising `TRUSTED_PROXY_HOPS`.
* Settings, as text under `env:` in `gitops/envs/<env>/apps/user.yaml`:
  `SIGN_IN_ATTEMPTS`, `SIGN_IN_WINDOW_MINUTES`, `CALLER_REQUESTS_PER_MINUTE`,
  `TRUSTED_PROXY_HOPS`. A value that is not a whole number stops the new pods at start;
  the rollout waits and the previous version keeps serving. Every pod logs the limits
  it runs with (`sign-in limits`).
* Check: `scripts/ops/smoke-test.sh --base-url https://<host> --sign-in-limit`.
  `user_logins_total{result="limited"}` counts refused attempts.
* Someone who knows an address can keep its owner out by failing five times every
  fifteen minutes. That is the price of counting per account; nothing is lost and the
  count ends by itself.

## Who can reach the dev shop

dev publishes the shop on a public address. Who may open it is one line in
`infra/terraform/stacks/platform/envs/dev.tfvars`:

```hcl
public_ingress = {
  ports          = [80, 443]
  sources        = ["Internet"]          # everyone
  internet_ports = [80]
}
```

| Task | How |
|---|---|
| Limit the shop to your own address | `sources = ["203.0.113.7/32"]` (your public IPv4 address; several entries are allowed), merge, then Actions → `terraform-deploy` → `dev`, `apply`, components `network` (or `scripts/ops/tf.sh dev apply network`) |
| Open it to everyone again | `sources = ["Internet"]`, merge, deploy `network` the same way |
| Your address changed and the shop no longer opens | put the new address in `sources`, merge, deploy `network`; none of this needs the shop to be reachable |
| The shop opens only some of the time, or not at all although your address is listed | the network you are on has more than one internet line, so the shop may see another address than a "what is my IP" page shows. Ask the gateway, which answers everyone on port 80: from that machine run `curl -s -o /dev/null http://<host>/whoami` six times (`curl.exe -s -o NUL ...` in Windows PowerShell), then `kubectl logs -n istio-ingress -l gateway.networking.k8s.io/gateway-name=shop-gateway --tail=500 \| grep whoami`. The `x_forwarded_for` values that do not start with `10.` are your address as the shop sees it (the others are cluster nodes that passed the request on). Put each of them in `sources`, merge, deploy `network` |
| See what is in force | `az network nsg rule list --subscription <subscription id> -g rg-shopsphere-dev --nsg-name nsg-aks-nodes-shopsphere-dev -o table`: `allow-public-ingress` shows the admitted source |

* It is a rule on the node subnet (`allow-public-ingress`), applied by Terraform within
  about a minute. Nothing in the cluster changes and no pod restarts.
* An address that is not admitted gets no answer at all: the browser waits and then
  reports a timeout, not an error page.
* Port 80 stays open to everyone (`internet_ports`, rule `allow-public-ingress-internet`):
  Let's Encrypt checks the name there before it renews the certificate, and the gateway
  answers nothing else on that port. Without it the certificate would run out after
  three months.
* What stops working from outside while the shop is limited: everything that opens
  `https://<host>/` from an address that is not listed. That includes
  `smoke-test.sh` from Azure Cloud Shell (its address is different in every session):
  run it from a listed address, or open the shop for the time of the test.
* What is not limited by this: the cluster API, which has a list of its own (next
  section), and the services inside the cluster, which never go through this rule.
* The file is in the repository: an address written into it can be read by everyone
  who can read the repository.

## Who can reach the cluster API

`kubectl`, `helm` and every script that uses them talk to the Kubernetes API of the
cluster. Which addresses may connect is one line in
`infra/terraform/stacks/platform/envs/<env>.tfvars`:

```hcl
aks = {
  api_authorized_ip_ranges = ["203.0.113.7/32"]   # [] = any address
}
```

dev lists the same addresses that may open the shop. The address the cluster's own
nodes come from (the NAT gateway of the environment) is added by Terraform: without
it the nodes could not reach their own API server.

| Task | How |
|---|---|
| See the list in force, and whether this shell is on it | `scripts/ops/aks-ops.sh api-access --env dev` (add `--subscription <id>` when the environment is not in the default subscription of `az`) |
| Use `kubectl` for a while from an address that is not listed (Azure Cloud Shell, a hotel) | `scripts/ops/aks-ops.sh allow-my-address --env dev`, wait two minutes, then `scripts/ops/aks-ops.sh credentials --env dev`. It adds the address to what is in force; the next deploy of `aks` puts the list of Git back |
| Change the list for good | edit `aks.api_authorized_ip_ranges`, merge, deploy component `aks` (the cluster must be running). In force within two minutes |
| Open the API to every address again | `api_authorized_ip_ranges = []`, merge, deploy `aks` |
| Run one command without being admitted | `az aks command invoke --subscription <id> -g rg-shopsphere-dev -n aks-shopsphere-dev --command "kubectl get pods -A"`: Azure runs it inside the cluster and returns the output |

* An address that is not admitted gets no answer: `kubectl` waits and reports a timeout.
  Credentials are still needed on top; the list only decides who gets to present them.
* Not affected, because they do not use this API: `az`, Terraform, the `terraform-deploy`
  workflow and the plan check, `pause-resume.sh pause` and `status`. Argo CD runs inside
  the cluster, and the shop does not go through it either.
* Affected from an address that is not listed: `kubectl`, `aks-ops.sh credentials`,
  `bootstrap-cluster.sh`, `cluster-diagnose.sh`, `refresh-secrets.sh`, and the checks at the
  end of `pause-resume.sh resume` (`--skip-workload-check` leaves them out; the Azure side
  is started and checked all the same).
* None of the ways back needs `kubectl`: the list is changed through Azure, so a changed
  address never locks you out for good.
* `allow-my-address` asks a public service (`api.ipify.org`) which address this shell
  has. On a network with more than one internet line the API may see another one: list
  each line in Git (dev does), or name the address with `--address`.

## Secrets

* Rotate DB password: bump `secret_version` in `envs/<env>.tfvars` → PR → apply component
  `data` (`scripts/ops/tf.sh <env> apply data`). ESO refreshes within 1 h, or at once with
  `scripts/ops/refresh-secrets.sh`; Reloader then restarts the pods. Run it right after the
  apply, from a shell that is connected to the cluster: between the two, services that
  open a new database connection are refused. Check afterwards that the pods are new
  (`kubectl get pods -n shop`, column AGE): a pod that is older than the rotation still
  holds the old password.
* Give a service its own database: add a database and a `<svc>-database-url` secret to
  `modules/data/main.tf` (like `users` and `orders`), bump `secret_version`, apply `data`,
  `refresh-secrets.sh`, then name the secret in `gitops/apps/<svc>/values.yaml`. A new
  connection secret can only be written together with a new password, so this is
  always a rotation.
* Rotate JWT signing key: `scripts/ops/rotate-jwt-key.sh --vault kv-shopsphereprod`.

## Infrastructure

Layout, components and the deploy workflow are described in
[`infra/terraform/README.md`](../infra/terraform/README.md).

| Task | How |
|---|---|
| Deploy or change something | Actions → `terraform-deploy` → environment, `plan` first, then `apply`, components `all` or e.g. `aks,acr` |
| Same from a laptop | `scripts/ops/tf.sh dev plan aks,acr` |
| Check a subscription/region before deploying | `scripts/ops/aks-preflight.sh --env dev` |
| Change node count, VM size or OS disk | edit `envs/<env>.tfvars`, deploy component `aks` (never `az aks scale`: the next apply reverts it). A new VM size or OS disk (`os_disk_type`, `os_disk_size_gb`) replaces the nodes of that pool through a temporary pool: the cluster must be running and the region needs quota for both sets of nodes for a few minutes |
| Add a node pool | add an entry to `aks.user_node_pools` in `envs/<env>.tfvars`, deploy `aks` |
| Roll nodes to the latest image now | `scripts/ops/aks-ops.sh node-image-upgrade --env dev` |
| Pause an environment to save cost, and bring it back | `scripts/ops/pause-resume.sh pause --env dev` / `resume --env dev` (add `--subscription <id>` when the environment is not in the default subscription of `az`). `pause` stops the cluster, then PostgreSQL; `resume` starts PostgreSQL, then the cluster, fetches a kubeconfig, waits until nodes, pods and gateway are back and removes the dead copies of pods that the stop and the start left behind (pods of a ReplicaSet that ended with an error and were replaced; a failed job is left alone); both check every step and can be repeated. `status` shows where the environment stands. Leave 15 to 30 minutes between a pause and a resume. Azure starts a stopped PostgreSQL server again after 7 days (`status` then says `partly-paused`, `pause` stops it again). Everything else in the resource group keeps its price: Azure Managed Redis cannot be stopped. The cluster alone: `scripts/ops/aks-ops.sh stop --env dev` / `start` |
| Let another identity run Terraform for an environment (a colleague, a pipeline) | add its object id to `secret_writer_principal_ids` in `envs/<env>.tfvars`, then `scripts/ops/tf.sh <env> apply keyvault` from an account that may assign roles (the pipeline cannot). Without it that identity cannot write the generated secrets |
| Change the monthly budget or who is notified | edit `monthly_budget` / `alert_emails` in `envs/<env>.tfvars`, deploy components `budget` and `alerts` (the budget only notifies: nothing is stopped when the amount is passed; the same addresses get the node CPU alert, and Azure tells each new address by e-mail that it was added) |
| Istio add-on minor upgrade | `scripts/ops/istio-revision.sh` (the header lists the five steps) |
| Clean old images (Basic/Standard registry) | `scripts/ops/acr-cleanup.sh --registry <name>` (`DRY_RUN=true` first) |
| Move an environment to another subscription | `infra/terraform/README.md`, "Changing the subscription or the region" |

* Drift issue opened by `terraform-drift.yml`: codify the change (see
  `infra/terraform/examples/import-clickops`) or re-apply to revert it.
* Node image / patch upgrades are automatic in the maintenance windows. Minor version
  upgrades: bump `kubernetes_version` in `terraform.tfvars` (shared by all environments;
  set it in one `envs/<env>.tfvars` to move a single environment first) and deploy
  component `aks`, dev → staging → prod. `scripts/ops/aks-ops.sh upgrades --env dev`
  shows what the cluster can move to.
* Front Door can't reach the origin after a Front Door change: run
  `scripts/ops/approve-frontdoor-pls.sh --node-resource-group rg-shopsphere-prod-nodes`.

## Monitoring disks

Prometheus and Tempo keep their data on Azure disks, which cost the same whether the
environment runs or is paused. The sizes are per environment:
`gitops/envs/<env>/platform/kube-prometheus-stack.yaml` (`storageSpec`, `retentionSize`)
and `gitops/envs/<env>/platform/tempo.yaml` (`persistence.size`); without them the
baseline of `gitops/platform/values/` applies (50 GiB premium SSD, 20 GiB).

A volume never shrinks, and Kubernetes does not let the size in a StatefulSet change
afterwards. A smaller size in Git therefore only applies to a volume that is created
anew: the old one is deleted by hand, with what it holds (the metrics and traces of
the last days, nothing the shop needs). After the change is merged, on a running cluster:

```bash
# Prometheus: the operator rebuilds the StatefulSet by itself; go on once this prints the new size
kubectl get statefulset prometheus-kube-prometheus-stack-prometheus -n monitoring -o jsonpath='{.spec.volumeClaimTemplates[0].spec.resources.requests.storage}{"\n"}'
kubectl delete pvc prometheus-kube-prometheus-stack-prometheus-db-prometheus-kube-prometheus-stack-prometheus-0 -n monitoring --wait=false
kubectl delete pod prometheus-kube-prometheus-stack-prometheus-0 -n monitoring

# Tempo: Argo CD cannot change the StatefulSet (its sync fails with "updates to statefulset spec ... are forbidden") and creates it anew once it is gone
kubectl delete pvc storage-tempo-0 -n monitoring --wait=false
kubectl delete statefulset tempo -n monitoring

kubectl get pvc -n monitoring        # both claims are back, Bound, with the new sizes
```

* The claim is deleted first and without waiting: it stays until its pod is gone, and
  the new pod then gets a new claim instead of the old one.
* Tempo does not come back within a few minutes: Argo CD gave up on its sync before the
  StatefulSet was removed. Start the sync of application `tempo` in Argo CD, or run
  `scripts/bootstrap/bootstrap-cluster.sh`, which starts given-up syncs again.
* A claim comes back with the old size: the new size had not reached the cluster yet
  (first command above; for Tempo, the application `tempo` in Argo CD must show the merged
  commit). Repeat the two deletes.
* The Azure disks of the old claims are removed with them:
  `az disk list -g rg-<project>-<env>-nodes -o table` shows what is left. The 8 GiB disk
  of `cost-analysis-agent` belongs to the AKS cost analysis add-on and is not ours to size.

## CPU reserved on the system nodes

A pod is placed by what it reserves (its CPU request), not by what it uses.
The two `Standard_D4ds_v5` system nodes of dev offer 3860m each. Per node:

```bash
kubectl describe nodes | grep -E '^Name:|^  cpu '   # reserved, and the share of the node
kubectl top nodes                                    # really used
```

Measured in dev on 8 December 2026, both system nodes together (about 5750m
of 7720m reserved; the list held pods in every state, so a figure can be one
pod too high):

| Reserved by | CPU | Can it be less |
|---|---|---|
| Mesh control plane (`istiod`, two pods of 500m) | 1000m | no: the AKS add-on does not go below two replicas |
| Kyverno | 800m | dev runs one admission and one background controller (`gitops/envs/dev/platform/kyverno.yaml`): 400m |
| Agents on every node (Cilium, CNS, CSI drivers, mesh CNI and others) | 820m | no |
| Container insights (`ama-logs`) | 510m | only by switching it off |
| KEDA add-on | 420m | only by switching it off: the shop chart scales with it |
| Vertical pod autoscaler add-on | 400m | off in dev (`aks.addons` in `envs/dev.tfvars`): 0 |
| `metrics-server`, CoreDNS, workload identity webhook | 730m | no |
| Azure Policy add-on (`gatekeeper-system`, `azure-policy`) | 360m | only by switching it off: policies assigned above the subscription use it |
| Argo CD | 250m | `gitops/bootstrap/argocd-values-dev.yaml` |

* cert-manager, External Secrets, Argo Rollouts, Reloader and the monitoring
  stack reserve next to nothing (no CPU request), so fewer replicas of them
  free nothing here.
* After a resume the pods are not spread evenly: one system node can show 99%
  while the other shows 50%. That is no fault as long as the other node has
  room, a new pod goes there. `Pending` pods with `Insufficient cpu` in
  `kubectl describe pod` mean that no node has room left.
* An add-on is switched per environment with `aks.addons` in
  `envs/<env>.tfvars` (component `aks`); a replica count with a file in
  `gitops/envs/<env>/platform/` (Argo CD applies it by itself).

## Disaster recovery

* PostgreSQL: point-in-time restore (35 days in prod) to a new server, then switch the
  DSN in Key Vault. Logical dumps via `scripts/linux/backup-postgres.sh` for long-term retention.
* Deleting the `root` or `cluster-config` Application is not a way to start over: neither
  carries a finalizer, so nothing they manage is removed. Run `bootstrap-cluster.sh` again
  instead. An environment is removed by removing its cluster with Terraform.
* Cluster loss: `terraform apply` + `scripts/bootstrap/bootstrap-cluster.sh`. Argo CD
  rebuilds everything from Git (target: < 1 h). Stateless by design. State lives in PaaS.
