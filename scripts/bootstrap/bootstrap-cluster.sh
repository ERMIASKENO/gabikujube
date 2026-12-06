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
#      still pending and which of its resources hold it up; safe to run again
#      at any time, also after the root app was deleted by hand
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
require_cmd az kubectl helm jq

ENV_NAME="" RG="" CLUSTER="" SUBSCRIPTION=""
ARGOCD_CHART_VERSION="${ARGOCD_CHART_VERSION:-10.20.0}"
TIMEOUT_MIN="${TIMEOUT_MIN:-30}"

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

# A root app that is being deleted cannot be brought back by applying it again:
# its finalizer keeps removing what it manages (the ApplicationSets, through
# them the Applications, and through those what they installed) until nothing
# is left. Stop that teardown where it is, so that the root app applied below
# takes over whatever is still in the cluster instead of losing it.
if [[ -n "$(kubectl get applications.argoproj.io root -n argocd -o jsonpath='{.metadata.deletionTimestamp}' 2>/dev/null || true)" ]]; then
  log_warn "the root application is being deleted: stopping the teardown (what is still installed stays in place)"
  mapfile -t terminating < <(kubectl get applications.argoproj.io,applicationsets.argoproj.io -n argocd -o json |
    jq -r '.items[] | select(.metadata.deletionTimestamp != null) | "\(.kind | ascii_downcase)s.argoproj.io/\(.metadata.name)"')
  for obj in "${terminating[@]}"; do
    log_warn "  releasing ${obj}"
    kubectl patch "${obj}" -n argocd --type merge -p '{"metadata":{"finalizers":null}}' >/dev/null
  done
  for obj in "${terminating[@]}"; do
    kubectl wait --for=delete "${obj}" -n argocd --timeout=120s >/dev/null 2>&1 ||
      log_warn "  ${obj} is still there after two minutes; carrying on"
  done
fi

log_info "applying root app-of-apps for ${ENV_NAME}"
kubectl apply -f "${ROOT}/gitops/bootstrap/root-${ENV_NAME}.yaml"

deadline=$(( $(date +%s) + TIMEOUT_MIN * 60 ))
read_failures=0
last_report=""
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
  # the resources that are out of sync or not healthy
  report="$(jq -r '
    .items[]
    | select(.status.sync.status != "Synced" or .status.health.status != "Healthy")
    | "  \(.metadata.name): \(.status.sync.status // "no status yet")/\(.status.health.status // "-")"
      + (if .metadata.deletionTimestamp != null then " | being deleted" else "" end)
      + (if .status.operationState.phase == "Running" or .status.operationState.phase == "Failed" or .status.operationState.phase == "Error"
         then " | " + ((.status.operationState.message // "")[0:600]) else "" end)
      + (if ((.status.conditions // []) | length) > 0
         then " | " + ((.status.conditions[0].message // "")[0:200]) else "" end)
      + ([ (.status.resources // [])[]
           | select(.status == "OutOfSync" or ((.health.status // "Healthy") != "Healthy"))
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
  if (( $(date +%s) > deadline )); then
    jq -r '.items[] | select(.status.health.status!="Healthy") | "\(.metadata.name): \(.status.sync.status)/\(.status.health.status) \(.status.health.message // "")"' <<<"${apps}" >&2
    die "timed out waiting for applications"
  fi
  sleep 20
done
log_info "cluster ${CLUSTER} is fully reconciled from Git"
