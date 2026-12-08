#!/usr/bin/env bash
# Entra ID single sign-on for Argo CD: creates (or reuses) the app registration,
# issues a client secret and stores both in the Kubernetes Secret "argocd-sso"
# that gitops/bootstrap/argocd-values-<env>.yaml refers to. Nothing secret is
# printed or written to Git.
#
# Run it signed in to the tenant the cluster belongs to, with the kubeconfig
# of the cluster, BEFORE scripts/bootstrap/bootstrap-cluster.sh. Running it
# again keeps the app registration and its secret; --rotate issues a new one.
#
# --redirect-uri is where Entra ID sends the browser back after the sign-in:
# the address Argo CD is opened at, followed by /auth/callback. Give it once
# per address (the published one and the port-forward one); the list replaces
# what the app registration had. For dev, published under /argocd of the shop
# gateway (gitops/bootstrap/argocd-values-dev.yaml):
#   --redirect-uri https://<shop host>/argocd/auth/callback
#   --redirect-uri http://localhost:8080/argocd/auth/callback
#
# Usage: argocd-sso.sh [--name argocd-shopsphere-dev]
#                      [--redirect-uri https://localhost:8080/auth/callback]...
#                      [--rotate]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"
require_cmd az kubectl

APP_NAME="argocd-shopsphere-dev"
DEFAULT_REDIRECT_URI="https://localhost:8080/auth/callback"
REDIRECT_URIS=()
CLI_REDIRECT_URI="http://localhost:8085/auth/callback"    # argocd login --sso
NAMESPACE="argocd"
SECRET_NAME="argocd-sso"
ROTATE=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) APP_NAME="$2"; shift ;;
    --redirect-uri) REDIRECT_URIS+=("$2"); shift ;;
    --rotate) ROTATE=true ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
[[ ${#REDIRECT_URIS[@]} -gt 0 ]] || REDIRECT_URIS=("${DEFAULT_REDIRECT_URI}")
for uri in "${REDIRECT_URIS[@]}"; do
  # Entra ID accepts plain http only for localhost
  [[ "${uri}" =~ ^https://[^[:space:]]+/auth/callback$ || "${uri}" =~ ^http://localhost(:[0-9]+)?(/[^[:space:]]*)?/auth/callback$ ]] ||
    die "--redirect-uri ${uri}: expected https://<address>/auth/callback (http only for localhost)"
done

tenant_id="$(az account show --query tenantId -o tsv)"
log_info "tenant ${tenant_id}, cluster $(kubectl config current-context)"

app_id="$(az ad app list --display-name "${APP_NAME}" --query '[0].appId' -o tsv)"
if [[ -z "${app_id}" ]]; then
  log_info "creating app registration ${APP_NAME}"
  app_id="$(az ad app create --display-name "${APP_NAME}" \
    --sign-in-audience AzureADMyOrg \
    --web-redirect-uris "${REDIRECT_URIS[@]}" \
    --public-client-redirect-uris "${CLI_REDIRECT_URI}" \
    --query appId -o tsv)"
else
  log_info "reusing app registration ${APP_NAME} (${app_id})"
  az ad app update --id "${app_id}" \
    --web-redirect-uris "${REDIRECT_URIS[@]}" \
    --public-client-redirect-uris "${CLI_REDIRECT_URI}" >/dev/null
fi

# group object IDs in the token, so Argo CD roles can be given to groups
az ad app update --id "${app_id}" --set groupMembershipClaims=SecurityGroup >/dev/null

# the enterprise application (service principal) users sign in to
if ! az ad sp show --id "${app_id}" >/dev/null 2>&1; then
  az ad sp create --id "${app_id}" >/dev/null
fi

kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

if [[ "${ROTATE}" == "false" ]] && kubectl get secret "${SECRET_NAME}" -n "${NAMESPACE}" >/dev/null 2>&1; then
  log_info "secret ${SECRET_NAME} already exists; use --rotate to issue a new client secret"
else
  log_info "issuing a client secret (valid one year) and storing it in ${NAMESPACE}/${SECRET_NAME}"
  # replaces earlier secrets of the app registration; never echoed
  client_secret="$(az ad app credential reset --id "${app_id}" \
    --display-name argocd-oidc --years 1 --query password -o tsv 2>/dev/null)"
  [[ -n "${client_secret}" ]] || die "could not issue a client secret for ${APP_NAME}"
  # Argo CD reads "$argocd-sso:<key>" references only from secrets with this label
  kubectl create secret generic "${SECRET_NAME}" -n "${NAMESPACE}" \
    --from-literal=oidc.azure.clientID="${app_id}" \
    --from-literal=oidc.azure.clientSecret="${client_secret}" \
    --dry-run=client -o yaml |
    kubectl label --local -f - app.kubernetes.io/part-of=argocd -o yaml |
    kubectl apply -f - >/dev/null
  unset client_secret
  if kubectl get deployment argocd-server -n "${NAMESPACE}" >/dev/null 2>&1; then
    kubectl rollout restart deployment/argocd-server -n "${NAMESPACE}" >/dev/null
  fi
fi

log_info "app registration: ${APP_NAME}  client ID: ${app_id}"
for uri in "${REDIRECT_URIS[@]}"; do
  log_info "redirect URI:     ${uri}"
done
log_info "the client secret expires in one year: run this script with --rotate before then"
