#!/usr/bin/env bash
# Hands a freshly created AKS cluster over to GitOps. After this script the
# cluster is managed exclusively from Git:
#   1. kubeconfig for the cluster (client certificate when the cluster uses
#      local accounts, Entra ID sign-in through kubelogin otherwise)
#   2. check that the cluster runs the Istio add-on revision gitops/ expects
#      and has the managed Gateway API CRDs
#   3. install Argo CD with our values (the only Helm install done by hand);
#      single sign-on needs scripts/bootstrap/argocd-sso.sh to have run first
#   4. apply the root app-of-apps for this environment
#   5. wait until every Application is Synced + Healthy, reporting what is
#      still pending and which of its resources hold it up; when nothing moves
#      for STALL_MIN minutes (default 6) and again at the timeout, print what
#      scripts/ops/cluster-diagnose.sh finds (pods, logs, events, gateway)
#
# Safe to run again at any time. Before it creates anything it repairs what an
# interrupted teardown leaves behind (Applications and namespaces that are
# stuck half-deleted). It has External Secrets read Key Vault again
# (scripts/ops/refresh-secrets.sh), has Argo CD look at Git now rather than at
# its next poll, and starts syncs again that gave up after their retries: once
# at the start and once more each time the rollout comes to a standstill.
#
# The cluster is looked up in the subscription that
# infra/terraform/stacks/platform/envs/<env>.tfvars pins, not in whatever
# subscription the az session happens to have selected; --subscription overrides.
#
# Usage: bootstrap-cluster.sh --env dev --resource-group rg-shopsphere-dev --cluster aks-shopsphere-dev
#                             [--subscription <id>]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"

ENV_NAME="" RG="" CLUSTER="" SUBSCRIPTION=""
ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-10.20.0}"
TIMEOUT_MIN="${TIMEOUT_MIN:-30}"
STALL_MIN="${STALL_MIN:-6}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="$2"; shift ;;
    --resource-group) RG="$2"; shift ;;
    --cluster) CLUSTER="$2"; shift ;;
    --subscription) SUBSCRIPTION="$2"; shift ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
[[ "${ENV_NAME}" =~ ^(dev|staging|prod)$ && -n "${RG}" && -n "${CLUSTER}" ]] || die "usage: --env dev|staging|prod --resource-group RG --cluster NAME"
bash "${ROOT}/scripts/ops/require-writable-env.sh" "$ENV_NAME" "$RG" "$CLUSTER"
require_cmd az kubectl helm jq

if [[ -z "${SUBSCRIPTION}" ]]; then
  SUBSCRIPTION="$(sed -nE 's/^subscription_id[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' \
    "${ROOT}/infra/terraform/stacks/platform/envs/${ENV_NAME}.tfvars" | head -n 1)"
fi
# empty = the subscription currently selected in the az session
az_subscription=()
if [[ -n "${SUBSCRIPTION}" ]]; then
  az_subscription=(--subscription "${SUBSCRIPTION}")
fi

log_info "fetching kubeconfig for ${CLUSTER} (subscription ${SUBSCRIPTION:-selected in the az session})"
az aks get-credentials "${az_subscription[@]}" --resource-group "${RG}" --name "${CLUSTER}" --overwrite-existing
# Entra-enabled clusters hand out a kubeconfig that signs in through kubelogin;
# clusters with local accounts hand out a client certificate and need nothing more.
if kubectl config view --minify -o jsonpath='{.users[0].user.exec.command}' | grep -q kubelogin; then
  require_cmd kubelogin
  kubelogin convert-kubeconfig -l azurecli      # non-interactive: reuse the az login session
fi

# The GitOps layer is written for the AKS-managed Istio add-on. Stop here, before
# anything is installed, if the cluster does not offer what it expects.
log_info "checking the service mesh add-on and the Gateway API"
mesh_mode="$(az aks show "${az_subscription[@]}" --resource-group "${RG}" --name "${CLUSTER}" --query 'serviceMeshProfile.mode' -o tsv)"
[[ "${mesh_mode}" == "Istio" ]] || die "the Istio add-on is not enabled on ${CLUSTER} (service_mesh in infra/terraform)"
mesh_revisions="$(az aks show "${az_subscription[@]}" --resource-group "${RG}" --name "${CLUSTER}" --query 'serviceMeshProfile.istio.revisions[]' -o tsv)"
wanted_revision="$(grep -o 'istio.io/rev: *asm-[0-9][0-9]*-[0-9][0-9]*' "${ROOT}/gitops/cluster-config/base/namespaces.yaml" | grep -o 'asm-[0-9][0-9]*-[0-9][0-9]*' | sort -u | head -n 1 || true)"
[[ -n "${wanted_revision}" ]] || die "no istio.io/rev label found in gitops/cluster-config/base/namespaces.yaml"
grep -qxF "${wanted_revision}" <<<"${mesh_revisions}" ||
  die "gitops/ expects mesh revision ${wanted_revision}, the cluster runs: $(tr '\n' ' ' <<<"${mesh_revisions}")"
if kubectl get namespace istio-system >/dev/null 2>&1; then
  die "namespace istio-system exists: a self-installed Istio must not run next to the add-on"
fi
kubectl get crd gateways.gateway.networking.k8s.io httproutes.gateway.networking.k8s.io >/dev/null 2>&1 ||
  die "Gateway API CRDs are missing: set aks.gateway_api_enabled = true and apply the aks component (or: az aks update -g ${RG} -n ${CLUSTER} --enable-gateway-api)"
kubectl get gatewayclass istio >/dev/null 2>&1 ||
  die "GatewayClass istio is missing: the add-on creates it a few minutes after the Gateway API CRDs are installed; try again shortly"

# Nothing can start while the environment still names the placeholder images.
if grep -lq 'sha256:0\{64\}' "${ROOT}"/gitops/envs/"${ENV_NAME}"/apps/*.yaml; then
  die "gitops/envs/${ENV_NAME}/apps still holds placeholder image digests: run the images workflow (Actions > images) and merge the pull request it prepares"
fi

# ---------------------------------------------------------------------------
# Repair what an interrupted teardown leaves behind, before anything is created.
#
# An Application that is being deleted never syncs again and, through its
# finalizer, keeps removing what it manages; applying it a second time does not
# bring it back, and whatever waits for it waits forever. Dropping the
# finalizer ends the removal where it is: what is still installed stays, and
# the root app applied further down creates the Application anew.
# ---------------------------------------------------------------------------
recovered=false
terminating=()
if kubectl get crd applications.argoproj.io applicationsets.argoproj.io >/dev/null 2>&1; then
  mapfile -t terminating < <(kubectl get applications.argoproj.io,applicationsets.argoproj.io -n argocd -o json |
    jq -r '.items[] | select(.metadata.deletionTimestamp != null) | "\(.kind | ascii_downcase)s.argoproj.io/\(.metadata.name)"')
fi
if (( ${#terminating[@]} > 0 )); then
  recovered=true
  log_warn "half-deleted and holding up the rollout: ${terminating[*]}"
  log_warn "ending their removal (what is still installed stays in place); they are recreated from Git below"
  for obj in "${terminating[@]}"; do
    kubectl patch "${obj}" -n argocd --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null
  done
  for obj in "${terminating[@]}"; do
    kubectl wait --for=delete "${obj}" -n argocd --timeout=120s >/dev/null 2>&1 ||
      log_warn "  ${obj} is still there after two minutes; carrying on"
  done
fi

# A namespace that is being deleted accepts nothing new until it is gone, and
# it is never gone while an object in it carries a finalizer that nobody
# clears. Sync hooks carry one from Argo CD, which is left behind when their
# Application went away first; those are cleared here. Every other finalizer
# is left to the controller it belongs to.
ending=()
mapfile -t ending < <(kubectl get namespaces -o json |
  jq -r '.items[] | select(.status.phase == "Terminating") | .metadata.name')
for ns in "${ending[@]}"; do
  log_warn "namespace ${ns} is being deleted: waiting up to two minutes for it to go"
  if kubectl wait --for=delete "namespace/${ns}" --timeout=120s >/dev/null 2>&1; then
    continue
  fi
  log_warn "namespace ${ns} is held up by:"
  kubectl get namespace "${ns}" -o json |
    jq -r '.status.conditions[]? | select(.status == "True") | "      \(.type): \(.message)"' >&2 || true
  held_kinds=()
  mapfile -t held_kinds < <(kubectl get namespace "${ns}" -o json |
    jq -r '.status.conditions[]? | select(.type == "NamespaceContentRemaining") | .message' |
    grep -oE '[a-z0-9.-]+ has [0-9]+ resource' | awk '{print $1}' | sed 's/\.$//')
  for kind in "${held_kinds[@]}"; do
    held=()
    mapfile -t held < <(kubectl get "${kind}" -n "${ns}" -o json |
      jq -r '.items[] | select((.metadata.finalizers // []) | any(startswith("argocd.argoproj.io/"))) | .metadata.name')
    for name in "${held[@]}"; do
      log_warn "  releasing ${kind}/${name} (sync hook left behind by Argo CD)"
      kubectl patch "${kind}" "${name}" -n "${ns}" --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null ||
        log_warn "  could not release ${kind}/${name}"
    done
  done
  kubectl wait --for=delete "namespace/${ns}" --timeout=180s >/dev/null 2>&1 ||
    log_warn "namespace ${ns} is still being deleted: what Git puts into it fails until it is gone"
done

kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -

# Grafana takes its admin account from this Secret (kube-prometheus-stack values).
# Created once with a random password that is never printed:
#   kubectl get secret grafana-admin -n monitoring -o jsonpath='{.data.admin-password}' | base64 -d
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
if ! kubectl get secret grafana-admin -n monitoring >/dev/null 2>&1; then
  log_info "creating the Grafana admin secret"
  head -c 24 /dev/urandom | base64 | tr -d '\n' |
    kubectl create secret generic grafana-admin -n monitoring \
      --from-literal=admin-user=admin --from-file=admin-password=/dev/stdin
fi

# argocd-values.yaml is the baseline; argocd-values-<env>.yaml, when present,
# overrides it for one environment (sizing, sign-in).
values_args=(--values "${ROOT}/gitops/bootstrap/argocd-values.yaml")
env_values="${ROOT}/gitops/bootstrap/argocd-values-${ENV_NAME}.yaml"
if [[ -f "${env_values}" ]]; then
  values_args+=(--values "${env_values}")
  # single sign-on reads its client ID and secret from a Secret created by argocd-sso.sh
  if grep -qF 'argocd-sso:oidc.azure.clientSecret' "${env_values}"; then
    kubectl get secret argocd-sso -n argocd >/dev/null 2>&1 ||
      die "secret argocd/argocd-sso is missing: run scripts/bootstrap/argocd-sso.sh first"
  fi
fi

log_info "installing Argo CD chart ${ARGOCD_CHART_VERSION}"
helm repo add argo https://argoproj.github.io/argo-helm --force-update >/dev/null
helm upgrade --install argocd argo/argo-cd --namespace argocd \
  --version "${ARGOCD_CHART_VERSION}" \
  "${values_args[@]}" \
  --wait --timeout 10m

# A secret that changed in Key Vault (a rotated database password, a new signing
# key) reaches the cluster only at the next refresh, up to an hour later. Fetch
# the current values now, so that the syncs started below work with them.
bash "${ROOT}/scripts/ops/refresh-secrets.sh" ||
  log_warn "not every secret could be refreshed from Key Vault (see above); carrying on"

# After such a repair the root app is started afresh: its running sync waits for
# an Application that no longer exists. The root app carries no finalizer, so
# deleting it removes the root app and nothing else.
if [[ "${recovered}" == true ]] && kubectl get applications.argoproj.io root -n argocd >/dev/null 2>&1; then
  log_warn "starting the root application afresh (nothing it manages is removed)"
  kubectl patch applications.argoproj.io root -n argocd --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null
  [[ -z "$(kubectl get applications.argoproj.io root -n argocd -o jsonpath='{.metadata.finalizers}')" ]] ||
    die "the root application still carries a finalizer: not deleting it"
  kubectl delete applications.argoproj.io root -n argocd --wait=true --timeout=120s >/dev/null
fi

log_info "applying root app-of-apps for ${ENV_NAME}"
kubectl apply -f "${ROOT}/gitops/bootstrap/root-${ENV_NAME}.yaml"

# Argo CD polls Git every few minutes; ask it to compare with Git now, so that
# what was merged a moment ago is applied without waiting for the next poll.
kubectl annotate applications.argoproj.io --all -n argocd argocd.argoproj.io/refresh=normal --overwrite >/dev/null 2>&1 || true

# An automated sync that used up its retries is not attempted again until Git
# changes. Start those again, with the options each Application asks for.
restart_failed_syncs() {
  local failed_apps name patch
  failed_apps="$(kubectl get applications.argoproj.io -n argocd -o json)" || return 0
  while IFS=$'\t' read -r name patch; do
    [[ -n "${name}" ]] || continue
    log_info "starting the failed sync of ${name} again"
    kubectl patch applications.argoproj.io "${name}" -n argocd --type merge -p "${patch}" >/dev/null ||
      log_warn "could not start a sync of ${name}"
  done < <(jq -r '
    .items[]
    | select(.metadata.deletionTimestamp == null and .operation == null)
    | select(.status.operationState.phase == "Failed" or .status.operationState.phase == "Error")
    | .metadata.name + "\t"
      + ({operation: {initiatedBy: {username: "bootstrap-cluster.sh"},
                      retry: (.spec.syncPolicy.retry // {limit: 3}),
                      sync: {prune: true, syncOptions: (.spec.syncPolicy.syncOptions // [])}}} | tojson)
    ' <<<"${failed_apps}")
}
restart_failed_syncs

diagnose() {
  log_warn "$1"
  bash "${ROOT}/scripts/ops/cluster-diagnose.sh" >&2 || log_warn "the diagnosis did not run through"
}

deadline=$(( $(date +%s) + TIMEOUT_MIN * 60 ))
read_failures=0
last_report=""
last_state=""
last_change="$(date +%s)"
diagnosed=false
while true; do
  # A dropped connection or a rejected request must not end a long wait: the
  # reconciliation runs in the cluster and carries on without this script.
  if ! apps="$(kubectl get applications.argoproj.io -n argocd -o json)"; then
    read_failures=$(( read_failures + 1 ))
    if (( read_failures >= 15 )); then
      die "the cluster refused ${read_failures} status reads in a row; run this script again (it fetches new credentials and carries on where the cluster is)"
    fi
    log_warn "could not read the applications (${read_failures}/15), trying again"
    sleep 20
    continue
  fi
  read_failures=0
  total="$(jq '.items | length' <<<"${apps}")"
  ready="$(jq '[.items[] | select(.status.sync.status=="Synced" and .status.health.status=="Healthy")] | length' <<<"${apps}")"
  log_info "applications healthy: ${ready}/${total}"
  # say what is still pending, and why, whenever that changes: the message of
  # the running or failed sync, the first warning, and under each application
  # the resources that hold it up (not healthy first, then out of sync)
  report="$(jq -r '
    .items[]
    | select(.status.sync.status != "Synced" or .status.health.status != "Healthy")
    | "  \(.metadata.name): \(.status.sync.status // "no status yet")/\(.status.health.status // "-")"
      + (if .metadata.deletionTimestamp != null then " | being deleted" else "" end)
      + (if .status.operationState.phase == "Running" or .status.operationState.phase == "Failed" or .status.operationState.phase == "Error"
         then " | " + ((.status.operationState.message // "")[0:600]) else "" end)
      + (if ((.status.conditions // []) | length) > 0
         then " | " + ((.status.conditions[0].message // "")[0:200]) else "" end)
      + ([ (.status.resources // [])
           | (map(select((.health.status // "Healthy") != "Healthy"))
              + map(select(.status == "OutOfSync" and (.health.status // "Healthy") == "Healthy")))[]
           | "\n      \(.kind)/\(.name): \(.status // "-")/\(.health.status // "-")"
             + (if .health.message then " " + (.health.message[0:200]) else "" end)
         ][0:8] | join(""))
    ' <<<"${apps}" || true)"
  if [[ -n "${report}" && "${report}" != "${last_report}" ]]; then
    printf '%s\n' "${report}" >&2
    last_report="${report}"
  fi
  if (( total > 1 && ready == total )); then
    break
  fi
  # "nothing moves" looks at the states only: the messages change with every retry
  state="$(jq -r '[.items[] | "\(.metadata.name)=\(.status.sync.status)/\(.status.health.status)"] | join(" ")' <<<"${apps}")"
  now="$(date +%s)"
  if [[ "${state}" != "${last_state}" ]]; then
    last_state="${state}"
    last_change="${now}"
    diagnosed=false
  fi
  if (( now > deadline )); then
    if [[ "${diagnosed}" != true ]]; then
      diagnose "not everything is healthy after ${TIMEOUT_MIN} minutes: this is what the cluster shows"
    fi
    die "timed out waiting for applications (${ready}/${total} healthy); the reconciliation carries on in the cluster, run this script again to keep watching"
  fi
  if [[ "${diagnosed}" != true ]] && (( now - last_change >= STALL_MIN * 60 )); then
    diagnosed=true
    diagnose "nothing has moved for ${STALL_MIN} minutes: this is what the cluster shows"
    # a sync that ran out of retries while this script was waiting gets one more go
    restart_failed_syncs
  fi
  sleep 20
done
log_info "cluster ${CLUSTER} is fully reconciled from Git"
address="$(kubectl get gateways.gateway.networking.k8s.io shop-gateway -n istio-ingress -o jsonpath='{.status.addresses[0].value}' 2>/dev/null || true)"
if [[ -n "${address}" ]]; then
  log_info "the shop answers on https://${address}/"
fi
