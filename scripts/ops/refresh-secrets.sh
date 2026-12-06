#!/usr/bin/env bash
# Makes External Secrets read every secret from Key Vault again now, instead of
# at its next refresh (up to an hour later), and waits until that has happened.
# Run it after a secret changed in Key Vault: a rotated database password
# (secret_version in envs/<env>.tfvars), a new signing key, a value set by hand.
# Reloader then restarts the pods whose Secret changed.
#
# Works on the cluster of the current kubectl context and stops with an error
# when that cluster cannot be reached (a new shell has no kubeconfig yet). It
# only asks for a refresh; it does not create, change or delete a secret itself.
#
# Usage: refresh-secrets.sh [--namespace shop] [--timeout 120]
#   --namespace  only the ExternalSecrets of this namespace (default: all)
#   --timeout    seconds to wait for the refresh (default 120)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"
require_cmd kubectl jq

NAMESPACE="" TIMEOUT=120
while [[ $# -gt 0 ]]; do
  case "$1" in
    --namespace) NAMESPACE="${2:-}"; shift ;;
    --timeout) TIMEOUT="${2:-}"; shift ;;
    *) die "unknown argument $1 (usage: refresh-secrets.sh [--namespace NAME] [--timeout SECONDS])" ;;
  esac
  shift
done
[[ "${TIMEOUT}" =~ ^[0-9]+$ ]] || die "--timeout takes a number of seconds"

scope=(-A)
if [[ -n "${NAMESPACE}" ]]; then
  scope=(-n "${NAMESPACE}")
fi

list_secrets() {
  kubectl get externalsecrets.external-secrets.io "${scope[@]}" -o json
}

# A shell that is not connected to the cluster must not pass for a cluster
# without External Secrets: after a rotation the pods would keep the old
# password and nobody would have been told.
if ! problem="$(list_secrets 2>&1 >/dev/null)"; then
  if [[ "${problem}" == *"doesn't have a resource type"* ]]; then
    log_info "External Secrets is not installed here yet: nothing to refresh"
    exit 0
  fi
  log_error "cannot read the ExternalSecrets of the cluster (kubectl context: $(kubectl config current-context 2>/dev/null || echo "none"))"
  log_error "  ${problem%%$'\n'*}"
  die "nothing was refreshed. Connect this shell to the cluster first (scripts/ops/aks-ops.sh credentials --env <env> [--subscription ID]) and run this again"
fi

# namespace, name, time of the last refresh, Ready condition and its message
read_secrets() {
  list_secrets 2>/dev/null | jq -r '
    .items[]
    | [.metadata.namespace, .metadata.name, (.status.refreshTime // "never")]
      + ((.status.conditions // []) | map(select(.type == "Ready")) | (first // {})
         | [(.status // "Unknown"), ((.reason // "-") + " " + (.message // ""))])
    | @tsv'
}

before="$(read_secrets || true)"
if [[ -z "${before}" ]]; then
  log_info "no ExternalSecrets here yet: nothing to refresh"
  exit 0
fi

declare -A last_refresh=()
stamp="$(date +%s)"
while IFS=$'\t' read -r ns name refreshed _; do
  last_refresh["${ns}/${name}"]="${refreshed}"
  kubectl annotate externalsecrets.external-secrets.io "${name}" -n "${ns}" "force-sync=${stamp}" --overwrite >/dev/null ||
    log_warn "could not ask for a refresh of ${ns}/${name}"
done <<<"${before}"
log_info "asked External Secrets to read ${#last_refresh[@]} secrets from Key Vault again"

# refreshed = the time of the last refresh moved on
pending=""
for (( waited = 0; waited <= TIMEOUT; waited += 5 )); do
  pending=""
  now="$(read_secrets || true)"
  while IFS=$'\t' read -r ns name refreshed _; do
    [[ -n "${name}" ]] || continue
    if [[ "${refreshed}" == "${last_refresh["${ns}/${name}"]:-}" ]]; then
      pending+=" ${ns}/${name}"
    fi
  done <<<"${now}"
  [[ -n "${pending}" ]] || break
  sleep 5
done

failed=0
while IFS=$'\t' read -r ns name _ ready reason; do
  [[ -n "${name}" && "${ready}" != "True" ]] || continue
  log_warn "${ns}/${name} is not ready: ${reason}"
  failed=1
done <<<"${now}"

if [[ -n "${pending}" ]]; then
  log_warn "not refreshed within ${TIMEOUT} seconds:${pending}"
  log_warn "is the external-secrets operator running?  kubectl get pods -n external-secrets"
  exit 1
fi
if (( failed )); then
  exit 1
fi
log_info "all secrets are refreshed from Key Vault"
