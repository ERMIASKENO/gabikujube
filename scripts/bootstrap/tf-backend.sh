#!/usr/bin/env bash
# One-time (idempotent) bootstrap of the Terraform remote state backend.
# Terraform can't create the storage it keeps its own state in, so this is
# the only infrastructure created by script - and it is safe to re-run.
#
#  * Storage account: TLS 1.2, no shared keys (Entra auth only), no public blob
#  * blob versioning + soft delete => recover a corrupted/deleted state file
#  * resource lock (CanNotDelete) on the resource group
#
# Usage: tf-backend.sh --subscription <id> [--location westeurope]
#                      [--resource-group rg-shopsphere-tfstate]
#                      [--storage-account stshopspheretf056836ea] [--sku Standard_ZRS]
#                      [--grant-me]
#
#   --storage-account  globally unique, 3-24 lowercase letters and digits. If the
#                      default is taken, pick another and put it into
#                      infra/terraform/stacks/platform/envs/*.backend.hcl.
#   --sku              Standard_LRS in regions without availability zones.
#   --grant-me         give the signed-in user Storage Blob Data Contributor on
#                      the state container (needed to run Terraform from a laptop).
#
# The state storage may live in a different subscription than the environments
# it serves: run this once per state location, not once per environment.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"
require_cmd az

SUBSCRIPTION="" LOCATION="westeurope" SKU="Standard_ZRS" GRANT_ME=false
RG="rg-shopsphere-tfstate"
SA="stshopspheretf056836ea"
CONTAINER="tfstate"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --subscription) SUBSCRIPTION="$2"; shift ;;
    --location) LOCATION="$2"; shift ;;
    --resource-group) RG="$2"; shift ;;
    --storage-account) SA="$2"; shift ;;
    --sku) SKU="$2"; shift ;;
    --grant-me) GRANT_ME=true ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
[[ -n "${SUBSCRIPTION}" ]] || die "--subscription is required"
[[ "${SA}" =~ ^[a-z0-9]{3,24}$ ]] || die "--storage-account must be 3-24 lowercase letters and digits"

run_cmd az account set --subscription "${SUBSCRIPTION}"

if [[ "$(az group exists --name "${RG}")" != "true" ]]; then
  run_cmd az group create --name "${RG}" --location "${LOCATION}" --tags managed_by=bootstrap app=shopsphere -o none
  log_info "created ${RG}"
fi

if ! az storage account show --name "${SA}" --resource-group "${RG}" -o none 2>/dev/null; then
  if [[ "$(az storage account check-name --name "${SA}" --query nameAvailable -o tsv)" != "true" ]]; then
    die "storage account name ${SA} is already taken by someone else: choose another with --storage-account"
  fi
  run_cmd az storage account create --name "${SA}" --resource-group "${RG}" --location "${LOCATION}" \
    --sku "${SKU}" --kind StorageV2 --min-tls-version TLS1_2 \
    --allow-blob-public-access false --allow-shared-key-access false \
    --https-only true -o none
  log_info "created storage account ${SA}"
fi

run_cmd az storage account blob-service-properties update --account-name "${SA}" --resource-group "${RG}" \
  --enable-versioning true --enable-delete-retention true --delete-retention-days 30 \
  --enable-container-delete-retention true --container-delete-retention-days 30 -o none

# The container is created through the management plane, so this script needs
# no data-plane role. Reading and writing state does: shared keys are off, so
# every identity that runs Terraform needs Storage Blob Data Contributor on the
# container (scripts/bootstrap/github-oidc.sh grants it to the pipeline).
if ! az storage container-rm show --storage-account "${SA}" --resource-group "${RG}" --name "${CONTAINER}" -o none 2>/dev/null; then
  run_cmd az storage container-rm create --storage-account "${SA}" --resource-group "${RG}" --name "${CONTAINER}" -o none
  log_info "created container ${CONTAINER}"
fi

if [[ "${GRANT_ME}" == "true" ]]; then
  account_id="$(az storage account show --name "${SA}" --resource-group "${RG}" --query id -o tsv)"
  state_scope="${account_id}/blobServices/default/containers/${CONTAINER}"
  me="$(az ad signed-in-user show --query id -o tsv)"
  if [[ "$(az role assignment list --assignee "${me}" --role "Storage Blob Data Contributor" --scope "${state_scope}" --query 'length(@)' -o tsv)" == "0" ]]; then
    run_cmd az role assignment create --assignee-object-id "${me}" --assignee-principal-type User \
      --role "Storage Blob Data Contributor" --scope "${state_scope}" -o none
    log_info "granted you Storage Blob Data Contributor on the state container (takes a minute or two to apply)"
  fi
fi

if ! az lock show --name tfstate-no-delete --resource-group "${RG}" -o none 2>/dev/null; then
  run_cmd az lock create --name tfstate-no-delete --resource-group "${RG}" --lock-type CanNotDelete \
    --notes "Terraform state - deleting this loses track of all infrastructure" -o none
fi

log_info "backend ready. infra/terraform/stacks/platform/envs/<env>.backend.hcl should read:"
cat <<EOF_BACKEND
resource_group_name  = "${RG}"
storage_account_name = "${SA}"
container_name       = "${CONTAINER}"
EOF_BACKEND
