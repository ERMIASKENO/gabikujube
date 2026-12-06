#!/usr/bin/env bash
# Makes sure the Terraform state storage of an environment exists and that the
# identity running the pipeline may read and write state in it. Safe to run on
# every pipeline run: when everything is in place it only does one read.
#
#   ensure-state-backend.sh <path to envs/<env>.backend.hcl> [location]
#
# Needs an az session (azure/login in CI, az login on a laptop).
#
#  * resource group, storage account and container named in the backend file
#    are created when missing (Entra sign-in only, no shared keys, versioning
#    and soft delete on)
#  * the signed-in identity gets "Storage Blob Data Contributor" on the state
#    container. Creating that role assignment needs the right to assign roles
#    ("Role Based Access Control Administrator", "User Access Administrator" or
#    "Owner"); with "Contributor" alone the script stops and prints the one
#    command an administrator has to run.
set -euo pipefail

fail() {
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    echo "::error::$*" >&2
  else
    echo "error: $*" >&2
  fi
  exit 1
}
info() { echo "state backend: $*" >&2; }

[[ $# -ge 1 && -f "$1" ]] || fail "usage: ensure-state-backend.sh <backend.hcl> [location]"
BACKEND_FILE="$1"
LOCATION="${2:-${STATE_LOCATION:-westeurope}}"
SKU="${STATE_SKU:-Standard_ZRS}"

# value_of <key> - the quoted value of a key in the backend file
value_of() {
  sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"([^\"]+)\".*/\1/p" "${BACKEND_FILE}" | head -n 1
}

RG="$(value_of resource_group_name)"
SA="$(value_of storage_account_name)"
CONTAINER="$(value_of container_name)"
STATE_SUBSCRIPTION="$(value_of subscription_id)"
[[ -n "${RG}" && -n "${SA}" && -n "${CONTAINER}" ]] ||
  fail "${BACKEND_FILE} must set resource_group_name, storage_account_name and container_name"

if [[ -n "${STATE_SUBSCRIPTION}" ]]; then
  az account set --subscription "${STATE_SUBSCRIPTION}"
fi
SUBSCRIPTION="$(az account show --query id -o tsv)"

can_read_state() {
  az storage blob list --auth-mode login --account-name "${SA}" --container-name "${CONTAINER}" \
    --num-results 1 -o none 2>/dev/null
}

if can_read_state; then
  info "${SA}/${CONTAINER} is ready"
  exit 0
fi

if [[ "$(az group exists --name "${RG}")" != "true" ]]; then
  az group create --name "${RG}" --location "${LOCATION}" --tags managed_by=bootstrap app=shopsphere -o none
  info "created resource group ${RG}"
fi

if ! az storage account show --name "${SA}" --resource-group "${RG}" -o none 2>/dev/null; then
  if [[ "$(az storage account check-name --name "${SA}" --query nameAvailable -o tsv)" != "true" ]]; then
    fail "The storage account name ${SA} is taken or invalid. Choose another one in ${BACKEND_FILE} (3-24 lowercase letters and digits, globally unique)."
  fi
  az storage account create --name "${SA}" --resource-group "${RG}" --location "${LOCATION}" \
    --sku "${SKU}" --kind StorageV2 --min-tls-version TLS1_2 \
    --allow-blob-public-access false --allow-shared-key-access false --https-only true \
    --tags managed_by=bootstrap app=shopsphere -o none
  az storage account blob-service-properties update --account-name "${SA}" --resource-group "${RG}" \
    --enable-versioning true --enable-delete-retention true --delete-retention-days 30 \
    --enable-container-delete-retention true --container-delete-retention-days 30 -o none
  info "created storage account ${SA}"
fi

if ! az storage container-rm show --storage-account "${SA}" --resource-group "${RG}" --name "${CONTAINER}" -o none 2>/dev/null; then
  az storage container-rm create --storage-account "${SA}" --resource-group "${RG}" --name "${CONTAINER}" -o none
  info "created container ${CONTAINER}"
fi

# Object id of whoever is signed in, read from the access token (works for a
# pipeline identity without any directory permission).
token="$(az account get-access-token --query accessToken -o tsv)"
payload="$(cut -d. -f2 <<<"${token}" | tr '_-' '/+')"
while (( ${#payload} % 4 )); do payload+="="; done
ME="$(base64 -d <<<"${payload}" 2>/dev/null | sed -nE 's/.*"oid":"([^"]+)".*/\1/p')"
[[ -n "${ME}" ]] || fail "could not read the object id of the signed-in identity"

SCOPE="/subscriptions/${SUBSCRIPTION}/resourceGroups/${RG}/providers/Microsoft.Storage/storageAccounts/${SA}/blobServices/default/containers/${CONTAINER}"
GRANT="az role assignment create --assignee-object-id ${ME} --assignee-principal-type ServicePrincipal --role \"Storage Blob Data Contributor\" --scope ${SCOPE}"

if ! error="$(az role assignment create --assignee-object-id "${ME}" --assignee-principal-type ServicePrincipal \
  --role "Storage Blob Data Contributor" --scope "${SCOPE}" -o none 2>&1)"; then
  # a user (laptop) is not a service principal: try once more as a user
  if ! error="$(az role assignment create --assignee-object-id "${ME}" --assignee-principal-type User \
    --role "Storage Blob Data Contributor" --scope "${SCOPE}" -o none 2>&1)"; then
    echo "${error}" >&2
    fail "The state storage exists, but this identity (${ME}) may not read or write state and is not allowed to grant itself that right. An administrator has to run once: ${GRANT}  - or give the identity the role 'Role Based Access Control Administrator' on the subscription, which the deployment needs anyway."
  fi
fi
info "granted Storage Blob Data Contributor on ${CONTAINER}; waiting for it to take effect"

for _ in $(seq 1 30); do
  if can_read_state; then
    info "${SA}/${CONTAINER} is ready"
    exit 0
  fi
  sleep 10
done
fail "The role assignment on ${SA}/${CONTAINER} did not take effect within 5 minutes. Run the workflow again."
