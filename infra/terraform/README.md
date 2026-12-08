# Platform infrastructure (Terraform)

One root module, three environments, every building block behind a switch.

```
infra/terraform/
  modules/                      reusable building blocks
    aks/                        cluster, node pools, Container insights, Istio add-on (+ tests)
    acr/                        container registry, any pricing plan
    network/ keyvault/ data/ workload-identity/ jumpbox/ edge/
  stacks/platform/              the root module of an environment
    main.tf                     what gets built (one block per component)
    variables.tf                every input, with defaults
    locals.tf                   names, tags, values handed between components
    providers.tf  versions.tf   providers and backend
    outputs.tf                  what other layers read (GitOps values, scripts)
    checks.tf                   continuous validation (warnings on plan/apply)
    terraform.tfvars            values shared by all environments (loaded automatically)
    envs/dev.tfvars             what differs per environment
    envs/staging.tfvars
    envs/prod.tfvars
    envs/<env>.backend.hcl      where that environment's state lives
  stacks/github/                GitHub settings as code (optional)
```

## Components

`components = { ... }` in `envs/<env>.tfvars` decides what an environment consists
of. The deploy workflow and `scripts/ops/tf.sh` use the same names to limit one run
to part of it.

| Component | Builds | On by default |
|---|---|---|
| `foundation` | resource group | always |
| `network` | virtual network, subnets, NAT gateway, private DNS zones | yes |
| `monitoring` | Log Analytics workspace (or uses an existing one) | yes |
| `acr` | container registry | yes |
| `aks` | cluster, node pools, Container insights, Istio add-on, pull access to the registry | yes |
| `alerts` | action group, node CPU alert | yes |
| `budget` | monthly cost budget with notifications | yes |
| `keyvault` | Key Vault | no |
| `data` | PostgreSQL, Azure Managed Redis, Service Bus | no |
| `identities` | workload identities for the services (`workload_identity` in tfvars) | no |
| `jumpbox` | ops VM and Bastion | no |
| `edge` | Front Door and WAF (second phase, after the ingress gateway exists) | no |

The shop services need `keyvault`, `data` and `workload_identity` for Redis,
PostgreSQL and Service Bus: switch them on in `envs/<env>.tfvars` when you get there.
Key Vault, PostgreSQL and Service Bus are protected against deletion in code
(`prevent_destroy`), so an environment that contains them cannot be destroyed with
one click.

## The cluster baseline

Set in `variables.tf` as defaults and repeated in `envs/dev.tfvars` so it is visible:

| Setting | Value | Where |
|---|---|---|
| Pricing tier | Standard | `aks.sku_tier` |
| System pool | 2 x Standard_D8ds_v5 (dev: 2 x Standard_D4ds_v5 with a 128 GiB ephemeral OS disk, to save cost) | `aks.system_node_pool` |
| User pool | 2 x Standard_D2ls_v5, label `shopsphere.io/pool=apps` (dev: 64 GiB OS disk) | `aks.user_node_pools.user` |
| Network | Azure CNI Overlay, Cilium data plane and network policy | `modules/aks` (fixed), ranges in `aks.network` |
| Sign-in | local accounts with Kubernetes RBAC | `aks.authentication.mode` |
| Container insights | enabled, managed identity, data collection rule included | `monitoring` |
| Workspace | created as `log-<project>-<env>`, or `monitoring.existing_log_analytics_workspace_id` | `monitoring` |
| Service mesh | Istio add-on, revision `asm-1-31` | `service_mesh` in `terraform.tfvars` |
| Kubernetes | 1.36, patch upgrades automatic | `kubernetes_version` in `terraform.tfvars` |
| Registry | Standard plan | `acr.sku` |

AKS requires at least 4 vCPUs for a system pool, which is why Standard_D8ds_v5 is
the system pool and Standard_D2ls_v5 the user pool. Swap the two `vm_size` values if
you meant it the other way round and your region accepts it.

Changing `vm_size` or the OS disk of a pool on a live cluster is an update, not a
rebuild: the nodes are replaced through a temporary pool (`systemtmp`, `usertmp`).
The cluster must be running (`scripts/ops/pause-resume.sh resume` first), the region
needs vCPU quota for the old and the new nodes at the same time, and the pods of that
pool restart on the new nodes. Deploy component `aks` after the change.

OS disks: without `os_disk_type` and `os_disk_size_gb`, AKS picks a managed premium
disk sized by the vCPU count (128 GiB below 8 vCPUs, 256 GiB from 8), billed per node
while the node exists. `os_disk_type = "Ephemeral"` puts the OS disk on the local disk
of the VM instead, at no extra cost; the VM size needs a local disk (the `d` in
`Standard_D4ds_v5`) at least as large as `os_disk_size_gb`. A size without one, such
as Standard_D2ls_v5, keeps a managed disk, which can be made smaller.

Node pools are a map: add an entry to `aks.user_node_pools` to add a pool, use
`auto_scaling = { min_count = 2, max_count = 5 }` instead of `node_count` to hand a
pool to the cluster autoscaler, `priority = "Spot"` for a spot pool.

## First deployment

1. Fill in what is still a placeholder: `location` in `terraform.tfvars` (currently
   `westeurope`), and `unique_suffix` in `envs/dev.tfvars` if `acrshopspheredev` is
   already taken by someone else.
2. Check the subscription and region - access, resource providers, VM sizes, vCPU
   quota, Kubernetes version, mesh revision:
   `scripts/ops/aks-preflight.sh --env dev`
3. State storage (once): `scripts/bootstrap/tf-backend.sh --subscription <id> --grant-me`.
   If it tells you the storage account name is taken, pass `--storage-account` and
   put the name into `envs/*.backend.hcl`.
4. Pipeline identities and GitHub variables (once per environment):
   `scripts/bootstrap/github-oidc.sh --repo <owner>/<repo> --env dev --subscription <id> --configure-github`
5. GitHub → Actions → **terraform-deploy** → environment `dev`, action `plan`,
   components `all`. Read the plan, then run it again with action `apply`.

From a laptop instead of the pipeline: `az login --tenant <tenant>`, then
`scripts/ops/tf.sh dev plan` and `scripts/ops/tf.sh dev apply`.

### Who may write secrets

Terraform stores the generated secrets (database addresses, the Redis key) in the
Key Vault, so every identity that runs Terraform for an environment needs the role
Key Vault Secrets Officer on it. `secret_writer_principal_ids` in `envs/<env>.tfvars`
lists them by object id:

| Environment | List |
|---|---|
| dev | the account it was built with and the pipeline identity, because both run Terraform |
| staging, prod | the pipeline identity only; people change secrets through a pull request, or get the role for a limited time when something has to be repaired by hand |

Left empty, the role goes to whoever runs Terraform. That is enough for a first
deployment by one person, but as soon as a second identity runs a plan it wants to
move the role to itself: the plan is never clean, and an apply would lock the first
one out. A plan warns while the list is empty (`secret_writers_are_listed`).

A change to the list is a role assignment, so it has to be applied by an identity
that may assign roles (`scripts/ops/tf.sh <env> apply keyvault` as User Access
Administrator or Owner). The pipeline identity is Contributor and cannot.

## Deploying only what you choose

Workflow **terraform-deploy** (manual only) or `scripts/ops/tf.sh <env> <action> <components>`:

| Input | Values |
|---|---|
| environment | `dev`, `staging`, `prod` |
| action | `plan` (preview), `apply`, `destroy` (needs the environment name in `confirm`) |
| components | `all`, or a list such as `aks,acr` |

A component brings along what it cannot exist without: `aks` brings the network, the
workspace and the registry it pulls from; `acr` on its own is just the registry and
the resource group. `plan` shows exactly what a run would touch before anything
changes, and `apply` executes that same saved plan.

Selecting components limits one run. Switching a component off in `envs/<env>.tfvars`
removes it from the environment on the next `all` run.

The other workflows: `terraform.yml` validates every pull request (format, validate,
lint, module tests, plan as a PR comment) and deploys nothing; `terraform-drift.yml`
plans nightly and opens an issue when Azure no longer matches the code. Both cover
the environments listed in the repository variable `TF_ENVIRONMENTS` (default
`["dev"]`): add `staging` and `prod` there once they are bootstrapped. Environments
whose API server or registry is private need a runner inside the network; name it
in the repository variable `TF_RUNNERS`, e.g. `{"prod":"infra-prod"}`.

## Changing the subscription or the region

Nothing is hard-coded: the subscription is `subscription_id` in `envs/<env>.tfvars`,
the region is `location` in `terraform.tfvars` (or in one `envs/<env>.tfvars`).

Moving an environment that is **not deployed yet**:

1. Change `subscription_id` (and `location` if needed).
2. `scripts/ops/aks-preflight.sh --env <env>`
3. `scripts/bootstrap/github-oidc.sh ... --subscription <new id> --configure-github`
   (new identities and role assignments in the new subscription, GitHub variables updated).
4. Deploy.

The deploy workflow refuses to run when the tfvars and the GitHub environment point
at different subscriptions.

Moving an environment that **is deployed** means building it again in the new place:
Terraform cannot move resources between subscriptions or regions. Destroy it (or keep
it until the new one is up by pointing `key` in the backend file at a new state file),
then follow the steps above.

## Adding a resource later

1. Put it in a module under `modules/` (or directly in `stacks/platform/main.tf` if
   it is a single resource).
2. Add a switch to `variable "components"` and call the module with
   `count = local.enabled.<name> ? 1 : 0`. Take inputs from `local.*` and from other
   modules' outputs; expose what others need in `outputs.tf` with `one(module.<name>[*].x)`.
3. Add its settings as an object variable with per-attribute defaults, and its values
   to `envs/*.tfvars`.
4. Add one line to `addresses_for()` and the name to `COMPONENTS` in
   `scripts/ci/tf-targets.sh`. The deploy workflow picks it up from there; nothing
   in the workflow file changes.

`modules/aks` and its test file `modules/aks/tests/aks.tftest.hcl` are the pattern
to copy: typed inputs with validation, no hard-coded choices, tests that run without
Azure access.

## Operations scripts

| Script | Use |
|---|---|
| `scripts/ops/aks-preflight.sh` | before a first deploy or a move: access, providers, sizes, quota, versions |
| `scripts/ops/tf.sh` | plan / apply / destroy / output for an environment from a laptop |
| `scripts/ops/aks-ops.sh` | status, credentials, upgrades, node-image-upgrade, stop, start, rotate-certs |
| `scripts/ops/pause-resume.sh` | pause an environment to save cost (cluster, then PostgreSQL) and bring it back (PostgreSQL, then cluster), with a check after every step; `status` shows where it stands |
| `scripts/ops/istio-revision.sh` | Istio add-on revisions: what a region offers, status, canary upgrade |
| `scripts/ops/acr-cleanup.sh` | delete old and untagged images (the Standard plan has no retention policy) |
| `scripts/bootstrap/tf-backend.sh` | state storage |
| `scripts/bootstrap/github-oidc.sh` | pipeline identities, resource providers, GitHub environments and variables |
| `scripts/bootstrap/bootstrap-cluster.sh` | hand a new cluster to Argo CD |
| `scripts/ci/tf-targets.sh` | component names to Terraform targets (`--list` shows them) |

All of them print their usage in the header, log to stderr, and honour `DRY_RUN=true`
where they change something.

## Sign-in model: what local accounts mean

With `local_kubernetes_rbac`, `az aks get-credentials` returns a client certificate
with cluster-admin rights to anyone holding the *Azure Kubernetes Service Cluster
User Role* on the cluster. Terraform itself reads that kubeconfig on every refresh,
so the pipeline's read-only plan identity holds this role too, and the Terraform
state contains the credential. Keep the state storage private (it is: Entra-only,
no public access) and restrict `aks.api_authorized_ip_ranges` (dev does; the stack
adds the egress address of the cluster's nodes to the list by itself, see "Who can
reach the cluster API" in `docs/RUNBOOK.md`). Switching to
`entra_azure_rbac` later is a one-line change plus `admin_group_object_ids`.

## Istio add-on and the GitOps layer

The cluster runs the **AKS-managed Istio add-on** and `gitops/` is written for it.
A self-installed Istio must never run next to the add-on, so `gitops/` installs no
Istio charts and no Gateway API CRDs. What lives where:

| Concern | Where |
| --- | --- |
| Control plane (istiod, Istio CNI), revision | Terraform `service_mesh` (namespace `aks-istio-system`) |
| Gateway API CRDs | Terraform `aks.gateway_api_enabled` (AKS managed Gateway API) |
| Mesh settings (access logs, tracing provider, `REGISTRY_ONLY` egress) | `gitops/cluster-config/base/istio/mesh-config.yaml`, ConfigMap `istio-shared-configmap-<revision>` |
| Mesh-wide mTLS, telemetry, external hosts | `gitops/cluster-config/base/istio/`, namespace `aks-istio-system` |
| Sidecar injection | namespace label `istio.io/rev: <revision>` in `gitops/cluster-config/base/namespaces.yaml` |
| Edge gateway | `Gateway` `shop-gateway` (class `istio`); the add-on deploys and owns its Deployment, Service, HPA and PodDisruptionBudget, sized through the ConfigMap `shop-gateway-options` |
| JWT check at the edge | istiod fetches the user service's public keys: `gitops/cluster-config/base/istio/jwks-access.yaml` |

Differences from a self-installed Istio that are easy to trip over:

- `istio-injection: enabled` is ignored; only `istio.io/rev` works.
- Only the MeshConfig fields the add-on allows are accepted, and istiod itself
  cannot be configured. Sidecar resource defaults are the add-on's.
- The gateway cannot run with fewer than two replicas.
- The revision is written in three places that must agree: `service_mesh.revisions`
  (Terraform), the namespace label and the mesh ConfigMap name.
  `scripts/ci/validate-k8s.sh` fails the pull request when they differ.

Order for a new cluster:

1. `scripts/ops/tf.sh <env> apply aks` with `aks.gateway_api_enabled = true`
   (or `az aks update -g <rg> -n <cluster> --enable-gateway-api`), then wait a few
   minutes until `kubectl get gatewayclass istio` answers.
2. `scripts/bootstrap/argocd-sso.sh` when the environment has a
   `gitops/bootstrap/argocd-values-<env>.yaml` that uses single sign-on (dev does).
3. `scripts/bootstrap/bootstrap-cluster.sh --env <env> --resource-group <rg> --cluster <name>`.
   It checks the add-on revision and the Gateway API before installing anything.

### How dev is published

dev has no DNS zone and no Front Door, so it differs from staging and prod:

| | dev | staging, prod |
| --- | --- | --- |
| Gateway address | public Azure load balancer, name `shopsphere-dev-056836ea.westeurope.cloudapp.azure.com` (DNS label annotation in `gitops/cluster-config/overlays/dev`) | internal load balancer behind Front Door (the `edge` component) |
| Certificate | Let's Encrypt, proven over port 80 of the gateway (`ClusterIssuer` `letsencrypt-http01`, dev overlay); trusted for the name, not for the bare IP address. Fallback: `selfsigned` | Let's Encrypt through the public DNS zone |
| Node subnet | `public_ingress = { ports = [80, 443] }` in `envs/dev.tfvars` adds the inbound rule `allow-public-ingress` (80 only for the certificate check of Let's Encrypt) | no inbound rule |
| Argo CD | published through the shop gateway under `/argocd` of the same name (route and settings in `gitops/bootstrap/argocd-values-dev.yaml`), so it is reachable by whoever `public_ingress.sources` admits; fallback `kubectl port-forward svc/argocd-server -n argocd 8080:80`, then `http://localhost:8080/argocd` | internal host name |
| Argo CD sign-in | Entra ID single sign-on; app registration and secret from `scripts/bootstrap/argocd-sso.sh`, administrators listed by object ID in `gitops/bootstrap/argocd-values-dev.yaml` | Entra ID single sign-on, values still to be filled in |

To limit who can reach the dev shop, set `public_ingress.sources` in `envs/dev.tfvars`
to your own addresses instead of `["Internet"]` and apply the `network` component;
the same way back opens it again. `internet_ports = [80]` keeps port 80 open to
everyone meanwhile (a second rule, `allow-public-ingress-internet`), so Let's Encrypt
can still renew the certificate; the gateway serves nothing but that check there.
Steps and what stops working from outside: "Who can reach the dev shop" in
`docs/RUNBOOK.md`.

dev also runs a smaller set of add-ons: `exclude.dev` in
`gitops/platform/components.yaml` leaves out Loki (pod logs are in Container
insights) and the GitHub runner controller, and `gitops/envs/dev/platform/` sizes the
rest down. Grafana is reached with a port-forward and the admin password from the
Secret `monitoring/grafana-admin`.

### Order for dev, from an empty registry to a running shop

1. Publish the images: Actions > `images` > Run workflow (`services` = `all`), then
   open and merge the pull request it links (new tags and digests in
   `gitops/envs/dev/apps`).
2. Signing key of the user service:
   `bash scripts/ops/rotate-jwt-key.sh --vault kv-shopspheredev`
3. `bash scripts/bootstrap/argocd-sso.sh`
4. `bash scripts/bootstrap/bootstrap-cluster.sh --env dev --resource-group rg-shopsphere-dev --cluster aks-shopsphere-dev`

Minor upgrade of the mesh (canary), in this order: add the ConfigMap for the new
revision in `mesh-config.yaml`; add the new revision to `service_mesh.revisions` and
apply; change the namespace label and restart the workloads; remove the old revision
from Terraform and the old ConfigMap. `scripts/ops/istio-revision.sh` shows what a
region offers and what each namespace runs.

To run a self-installed Istio instead, set `service_mesh = { enabled = false }` and
restore the Istio charts in `gitops/platform/components.yaml` from the Git history.

## Verified here, and not

Checked without Azure access: formatting rules, every reference between the stack
and its modules, variable files against declared variables, workflow YAML, shell
syntax, and the behaviour of `scripts/ci/tf-targets.sh`.

Not run: `terraform validate`, `terraform plan`, `terraform test`, `tflint`,
`actionlint` and `shellcheck` - no Terraform binary or Azure sign-in was available
where this was written. The pull-request workflow runs all of them; expect the first
run to surface small things to fix, and read the first `plan` before applying.
