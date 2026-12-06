#!/usr/bin/env bash
# Makes External Secrets read every secret from Key Vault again now, instead of
# at its next refresh (up to an hour later), and waits until that has happened.
# Run it after a secret changed in Key Vault: a rotated database password
# (secret_version in envs/<env>.tfvars), a new signing key, a value set by hand.
# Reloader then restarts the pods whose Secret changed.
#
# Works on the cluster of the current kubectl context. It only asks for a
# refresh; it does not create, change or delete a secret itself.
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

# namespace, name, time of the last refresh, Ready condition and its message
read_secrets() {
  kubectl get externalsecrets.external-secrets.io "${scope[@]}" -o json 2>/dev/null | jq -r '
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
