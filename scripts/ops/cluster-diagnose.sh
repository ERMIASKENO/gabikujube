#!/usr/bin/env bash
# Shows, in one read-only pass, why a cluster is not (yet) fully reconciled:
#   - every Argo CD Application with its sync and health state; for the ones
#     that are not Synced + Healthy the message of the last sync, the resources
#     that hold them up and the resources the last sync failed on
#   - namespaces that are being deleted and what keeps them
#   - nodes and how much of them is requested
#   - pods that are not running or not ready, with the reason the kubelet or
#     the scheduler gives, and the last log lines of containers that crash
#   - the shop's rollouts, the secrets synced from Key Vault, the edge gateway
#     with its address, routes and certificate, the admission policies
#   - the latest warning events
#
# Changes nothing. Works on the current kubectl context:
#   scripts/ops/aks-ops.sh credentials --env dev
# scripts/bootstrap/bootstrap-cluster.sh runs it when its wait stalls.
#
# Usage: cluster-diagnose.sh [--logs N]    log lines per crashing container (default 20)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"
require_cmd kubectl jq

LOG_LINES=20
while [[ $# -gt 0 ]]; do
  case "$1" in
    --logs) LOG_LINES="$2"; shift ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
[[ "${LOG_LINES}" =~ ^[0-9]+$ ]] || die "--logs takes a number"

section() { printf '\n=== %s\n' "$*"; }

# prints its input, or "none" when there is no input
or_none() {
  local out
  out="$(cat)"
  if [[ -n "${out}" ]]; then
    printf '%s\n' "${out}"
  else
    printf 'none\n'
  fi
}

# Every read below may fail (a kind that is not installed yet, a dropped
# connection) without ending the pass: the next section may still answer.

section "context"
kubectl config current-context 2>&1 || true

section "applications"
kubectl get applications.argoproj.io -n argocd \
  -o custom-columns='NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,LAST_SYNC:.status.operationState.phase,DELETING_SINCE:.metadata.deletionTimestamp' 2>&1 || true

section "applications that are not synced and healthy"
apps="$(kubectl get applications.argoproj.io -n argocd -o json 2>/dev/null || true)"
[[ -n "${apps}" ]] || apps='{"items":[]}'
jq -r '
  .items[]
  | select(.status.sync.status != "Synced" or .status.health.status != "Healthy")
  | "\(.metadata.name): \(.status.sync.status // "no status yet")/\(.status.health.status // "-")"
    + (if .status.operationState.message
       then "\n  last sync (\(.status.operationState.phase // "-")): " + (.status.operationState.message[0:1500]) else "" end)
    + ([ (.status.conditions // [])[] | "\n  \(.type): " + ((.message // "")[0:400]) ] | join(""))
    + ([ (.status.resources // [])
         | (map(select((.health.status // "Healthy") != "Healthy"))
            + map(select(.status == "OutOfSync" and (.health.status // "Healthy") == "Healthy")))[]
         | "\n  \(.kind)/\(.name)" + (if .namespace then " in \(.namespace)" else "" end)
           + ": \(.status // "-")/\(.health.status // "-")"
           + (if .health.message then " " + (.health.message[0:300]) else "" end)
       ][0:25] | join(""))
    + ([ (.status.operationState.syncResult.resources // [])[]
         | select(.status == "SyncFailed" or .hookPhase == "Failed" or .hookPhase == "Error")
         | "\n  failed in the last sync: \(.kind)/\(.name): " + ((.message // "")[0:400])
       ][0:10] | join(""))
  ' <<<"${apps}" 2>&1 | or_none || true

section "namespaces that are being deleted"
kubectl get namespaces -o json 2>/dev/null | jq -r '
  .items[]
  | select(.status.phase == "Terminating")
  | .metadata.name
    + ([ (.status.conditions // [])[] | select(.status == "True") | "\n    \(.type): \(.message)" ] | join(""))
  ' 2>&1 | or_none || true

section "nodes (requested share of each node under its name)"
kubectl get nodes -L agentpool -L shopsphere.io/pool 2>&1 || true
kubectl describe nodes 2>/dev/null | grep -E '^Name:|^  (cpu|memory) ' || true

section "pods that are not running or not ready"
pods="$(kubectl get pods -A -o json 2>/dev/null || true)"
[[ -n "${pods}" ]] || pods='{"items":[]}'
jq -r '
  .items[]
  | select(.status.phase != "Succeeded")
  | select(.status.phase != "Running"
           or ([ (.status.containerStatuses // [])[] | select(.ready | not) ] | length) > 0)
  | "\(.metadata.namespace)/\(.metadata.name): \(.status.phase)"
    + (if .metadata.deletionTimestamp then " (being deleted)" else "" end)
    + (if .status.reason then " \(.status.reason)" else "" end)
    + ([ ((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[]
         | select(.ready | not)
         | select(.state.terminated.reason != "Completed")
         | "\n    \(.name): " + (.state.waiting.reason // .state.terminated.reason // "running, not ready")
           + (if (.restartCount // 0) > 0 then ", \(.restartCount) restarts" else "" end)
           + (if .state.waiting.message then " - " + (.state.waiting.message[0:300]) else "" end)
           + (if .lastState.terminated.reason
              then " (last exit: \(.lastState.terminated.reason), code \(.lastState.terminated.exitCode))" else "" end)
       ] | join(""))
    + ([ (.status.conditions // [])[]
         | select(.type == "PodScheduled" and .status == "False")
         | "\n    not scheduled: " + ((.message // "")[0:400])
       ] | join(""))
  ' <<<"${pods}" 2>&1 | or_none || true

section "last log lines of containers that crash"
crashing=()
mapfile -t crashing < <(jq -r '
  .items[]
  | {ns: .metadata.namespace, pod: .metadata.name,
     c: ((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[]}
  | select((.c.ready | not) and ((.c.restartCount // 0) > 0 or (.c.state.terminated.exitCode // 0) != 0))
  | "\(.ns) \(.pod) \(.c.name)"
  ' <<<"${pods}" 2>/dev/null | head -n 12)
if (( ${#crashing[@]} == 0 )); then
  printf 'none\n'
fi
for entry in "${crashing[@]}"; do
  read -r ns pod container <<<"${entry}"
  printf -- '--- %s/%s [%s]\n' "${ns}" "${pod}" "${container}"
  kubectl logs -n "${ns}" "${pod}" -c "${container}" --previous --tail="${LOG_LINES}" 2>/dev/null ||
    kubectl logs -n "${ns}" "${pod}" -c "${container}" --tail="${LOG_LINES}" 2>&1 || true
done

section "shop: rollouts, jobs, autoscalers"
kubectl get rollouts.argoproj.io -n shop 2>&1 || true
kubectl get rollouts.argoproj.io -n shop -o json 2>/dev/null | jq -r '
  .items[]
  | select(.status.phase != "Healthy")
  | "  \(.metadata.name): \(.status.phase // "-") \(.status.message // "")"
  ' 2>&1 || true
kubectl get jobs,horizontalpodautoscalers -n shop 2>&1 || true
kubectl get resourcequotas -n shop 2>&1 || true

section "secrets from Key Vault that are not ready"
kubectl get externalsecrets.external-secrets.io -A -o json 2>/dev/null | jq -r '
  .items[]
  | select(([ (.status.conditions // [])[] | select(.type == "Ready" and .status == "True") ] | length) == 0)
  | "\(.metadata.namespace)/\(.metadata.name): "
    + ([ (.status.conditions // [])[] | "\(.reason // "-"): \(.message // "")" ] | join("; "))
  ' 2>&1 | or_none || true
kubectl get clustersecretstores.external-secrets.io 2>&1 || true

section "edge gateway, routes, certificate"
kubectl get gateways.gateway.networking.k8s.io -A 2>&1 || true
kubectl get gateways.gateway.networking.k8s.io -A -o json 2>/dev/null | jq -r '
  .items[]
  | "  \(.metadata.namespace)/\(.metadata.name)"
    + ([ (.status.conditions // [])[]
         | "\n    \(.type)=\(.status) \(.reason // ""): " + ((.message // "")[0:300]) ] | join(""))
    + ([ (.status.listeners // [])[]
         | "\n    listener \(.name): \(.attachedRoutes // 0) routes attached"
           + ([ (.conditions // [])[] | select(.status == "False")
                | ", \(.type)=False \(.reason // ""): " + ((.message // "")[0:200]) ] | join(""))
       ] | join(""))
  ' 2>&1 || true
kubectl get services,pods -n istio-ingress -o wide 2>&1 || true
kubectl get httproutes.gateway.networking.k8s.io -A 2>&1 || true
kubectl get certificates.cert-manager.io -A 2>&1 || true

section "admission policies"
kubectl get validatingpolicies.policies.kyverno.io 2>&1 || true
kubectl get imagevalidatingpolicies.policies.kyverno.io 2>&1 || true

section "latest warning events"
kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp \
  -o custom-columns='LAST:.lastTimestamp,NAMESPACE:.metadata.namespace,OBJECT:.involvedObject.kind,NAME:.involvedObject.name,REASON:.reason,MESSAGE:.message' 2>&1 |
  tail -n 40 || true
