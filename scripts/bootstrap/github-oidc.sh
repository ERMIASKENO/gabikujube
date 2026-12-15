#!/usr/bin/env bash
# Creates the Azure identities GitHub Actions uses via OIDC - no client
# secrets anywhere. One user-assigned managed identity per purpose, each
# federated ONLY to a specific GitHub environment:
#
#   id-gh-ci-publish     environment:ci-publish   AcrPush on dev ACR
#   id-gh-<env>-plan     environment:<env>-plan   Reader + tfstate blob access + AKS cluster user
#   id-gh-<env>          environment:<env>        Contributor + constrained RBAC admin
#
# The federated credential subject pins repo AND environment, so a workflow on
# a feature branch (or in a fork) can never obtain the prod identity, and the
# environment's protection rules (reviewers, branch policy) gate every token.
#
# It also registers the resource providers the platform uses (the read-only
# plan identity cannot do that itself).
#
# Usage: github-oidc.sh --repo ERMIASKENO/gabikujube --env prod --subscription <id>
#                       [--location westeurope] [--configure-github]
#                       [--state-storage-account stshopspheretf056836ea] [--state-subscription <id>]
#
#   --configure-github  also create the GitHub environments (<env>-plan, <env>,
#                       and ci-publish for dev) and set the variables the
#                       workflows read: AZURE_CLIENT_ID and AZURE_SUBSCRIPTION_ID
#                       per environment, AZURE_TENANT_ID for the repository.
#                       Needs the gh CLI, signed in with admin rights on the repo.
#
# Moving an environment to another subscription: change subscription_id in
# infra/terraform/stacks/platform/envs/<env>.tfvars, then re-run this script
# with the new --subscription and --configure-github. Run it once per
# environment; it is safe to repeat.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"

REPO="" ENV_NAME="" SUBSCRIPTION="" LOCATION="westeurope" CONFIGURE_GITHUB=false
RG="rg-shopsphere-identity"
TFSTATE_SCOPE_SA="stshopspheretf056836ea"
STATE_SUBSCRIPTION=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO="$2"; shift ;;
    --env) ENV_NAME="$2"; shift ;;
    --subscription) SUBSCRIPTION="$2"; shift ;;
    --location) LOCATION="$2"; shift ;;
    --state-storage-account) TFSTATE_SCOPE_SA="$2"; shift ;;
    --state-subscription) STATE_SUBSCRIPTION="$2"; shift ;;
    --configure-github) CONFIGURE_GITHUB=true ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
[[ -n "${REPO}" && -n "${ENV_NAME}" && -n "${SUBSCRIPTION}" ]] || die "--repo, --env and --subscription are required"
bash "${ROOT}/scripts/ops/require-writable-env.sh" "$ENV_NAME"
require_cmd az jq
STATE_SUBSCRIPTION="${STATE_SUBSCRIPTION:-${SUBSCRIPTION}}"
if [[ "${CONFIGURE_GITHUB}" == "true" ]]; then
  require_cmd gh
fi

az account set --subscription "${SUBSCRIPTION}"
az group create --name "${RG}" --location "${LOCATION}" -o none

# Registration is asynchronous and can take a few minutes; Terraform's deploy
# identity would do it too, but the read-only plan identity cannot.
providers="Microsoft.ContainerService Microsoft.ContainerRegistry Microsoft.KeyVault Microsoft.DBforPostgreSQL Microsoft.Cache Microsoft.ServiceBus Microsoft.Cdn Microsoft.Network Microsoft.OperationalInsights Microsoft.Insights Microsoft.ManagedIdentity Microsoft.Compute Microsoft.Consumption Microsoft.PolicyInsights"
for namespace in ${providers}; do
  if [[ "$(az provider show --namespace "${namespace}" --query registrationState -o tsv)" != "Registered" ]]; then
    az provider register --namespace "${namespace}" -o none
    log_info "registering resource provider ${namespace}"
  fi
done

# ensure_identity <name> <github-environment> -> prints principalId
ensure_identity() {
  local name="$1" gh_env="$2" id
  az identity show -g "${RG}" -n "${name}" -o none 2>/dev/null || \
    az identity create -g "${RG}" -n "${name}" -l "${LOCATION}" -o none
  if ! az identity federated-credential show -g "${RG}" --identity-name "${name}" --name "github-${gh_env}" -o none 2>/dev/null; then
    az identity federated-credential create -g "${RG}" --identity-name "${name}" --name "github-${gh_env}" \
      --issuer https://token.actions.githubusercontent.com \
      --subject "repo:${REPO}:environment:${gh_env}" \
      --audiences api://AzureADTokenExchange -o none
    log_info "federated ${name} <- repo:${REPO}:environment:${gh_env}"
  fi
  id="$(az identity show -g "${RG}" -n "${name}" --query principalId -o tsv)"
  echo "${id}"
}

assign() { # principal role scope [condition]
  local existing
  existing="$(az role assignment list --assignee "$1" --role "$2" --scope "$3" --query 'length(@)' -o tsv)"
  [[ "${existing}" != "0" ]] && return 0
  if [[ -n "${4:-}" ]]; then
    az role assignment create --assignee-object-id "$1" --assignee-principal-type ServicePrincipal \
      --role "$2" --scope "$3" --condition "$4" --condition-version 2.0 -o none
  else
    az role assignment create --assignee-object-id "$1" --assignee-principal-type ServicePrincipal \
      --role "$2" --scope "$3" -o none
  fi
  log_info "granted $2 on ${3##*/}"
}

sub_scope="/subscriptions/${SUBSCRIPTION}"
state_scope="$(az storage account show -n "${TFSTATE_SCOPE_SA}" --subscription "${STATE_SUBSCRIPTION}" --query id -o tsv)/blobServices/default/containers/tfstate"

# read-only plan identity
plan_id="$(ensure_identity "id-gh-${ENV_NAME}-plan" "${ENV_NAME}-plan")"
assign "${plan_id}" "Reader" "${sub_scope}"
assign "${plan_id}" "Storage Blob Data Contributor" "${state_scope}"   # state lock (blob lease)
assign "${plan_id}" "Key Vault Secrets User" "${sub_scope}"            # refresh secret metadata
# Terraform reads the cluster's user kubeconfig on every refresh. On a cluster
# with local accounts that kubeconfig is an admin credential, so treat the plan
# identity accordingly (or use an Entra authentication mode).
assign "${plan_id}" "Azure Kubernetes Service Cluster User Role" "${sub_scope}"

# deploy identity
deploy_id="$(ensure_identity "id-gh-${ENV_NAME}" "${ENV_NAME}")"
assign "${deploy_id}" "Contributor" "${sub_scope}"
assign "${deploy_id}" "Storage Blob Data Contributor" "${state_scope}"
assign "${deploy_id}" "Key Vault Secrets Officer" "${sub_scope}"
# Terraform creates role assignments (AcrPull, workload identities...). Instead
# of Owner, use RBAC Administrator with an ABAC condition: it may only assign
# this short list of roles, never Owner / User Access Administrator.
roles=(
  7f951dda-4ed3-4680-a7ca-43fe172d538d  # AcrPull
  8311e382-0749-4cb8-b61a-304f252e45ec  # AcrPush
  4633458b-17de-408a-b874-0445c86b69e6  # Key Vault Secrets User
  b86a8fe4-44ce-4948-aee5-eccb2c155cd7  # Key Vault Secrets Officer
  69a216fc-b8fb-44d8-bc22-1f3c2cd27a39  # Azure Service Bus Data Sender
  4f6d3b9b-027b-4f4c-9142-0e5a2a2247e0  # Azure Service Bus Data Receiver
  090c5cfd-751d-490a-894a-3ce6f1109419  # Azure Service Bus Data Owner
  befefa01-2a29-4197-83a8-272ff33ce314  # DNS Zone Contributor
  4d97b98b-1d4f-4787-a291-c67834d212e7  # Network Contributor
  1c0163c0-47e6-4577-8991-ea5c82e286e4  # Virtual Machine Administrator Login
)
allowed_roles="$(IFS=,; echo "${roles[*]}")"
condition="((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {${allowed_roles}}))"
assign "${deploy_id}" "Role Based Access Control Administrator" "${sub_scope}" "${condition}"

publish_id=""
if [[ "${ENV_NAME}" == "dev" ]]; then
  publish_id="$(ensure_identity "id-gh-ci-publish" "ci-publish")"
  log_info "to let CI push images, set ci_principal_id = \"${publish_id}\" in envs/dev.tfvars and apply the acr component"
fi

client_id() {
  az identity show -g "${RG}" -n "$1" --query clientId -o tsv
}
plan_client_id="$(client_id "id-gh-${ENV_NAME}-plan")"
deploy_client_id="$(client_id "id-gh-${ENV_NAME}")"

# configure_github <github-environment> <client-id>
configure_github() {
  # create the environment only if it is missing: a bare PUT on an existing one
  # would reset its protection rules (reviewers, wait timer)
  if ! gh api "repos/${REPO}/environments/$1" --silent 2>/dev/null; then
    gh api --method PUT "repos/${REPO}/environments/$1" --silent
    log_info "created GitHub environment $1"
  fi
  gh variable set AZURE_CLIENT_ID --repo "${REPO}" --env "$1" --body "$2"
  gh variable set AZURE_SUBSCRIPTION_ID --repo "${REPO}" --env "$1" --body "${SUBSCRIPTION}"
  log_info "GitHub environment $1: AZURE_CLIENT_ID and AZURE_SUBSCRIPTION_ID set"
}

if [[ "${CONFIGURE_GITHUB}" == "true" ]]; then
  gh variable set AZURE_TENANT_ID --repo "${REPO}" --body "$(az account show --query tenantId -o tsv)"
  configure_github "${ENV_NAME}-plan" "${plan_client_id}"
  configure_github "${ENV_NAME}" "${deploy_client_id}"
  if [[ -n "${publish_id}" ]]; then
    configure_github "ci-publish" "$(client_id "id-gh-ci-publish")"
  fi
  log_info "add required reviewers to the GitHub environment ${ENV_NAME} to gate applies (Settings > Environments)"
fi

jq -n --arg env "${ENV_NAME}" \
  --arg subscription "${SUBSCRIPTION}" \
  --arg plan "${plan_client_id}" \
  --arg deploy "${deploy_client_id}" \
  --arg publish "${publish_id}" \
  '{env:$env, subscription_id:$subscription, plan_client_id:$plan, deploy_client_id:$deploy}
   + (if $publish == "" then {} else {ci_principal_id:$publish} end)'
