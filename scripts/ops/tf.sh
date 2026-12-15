#!/usr/bin/env bash
# Runs Terraform for one environment from a laptop the same way the pipeline
# does: same stack, same variable files, same component selection.
#
# Usage:
#   tf.sh <env> validate
#   tf.sh <env> plan    [components]
#   tf.sh <env> apply   [components]
#   tf.sh <env> destroy [components]
#   tf.sh <env> output  [name]
#
#   env         dev | staging | prod
#   components  "all" (default) or a list such as aks,acr
#               (names: scripts/ci/tf-targets.sh --list)
#
# Needs: terraform, and `az login` with an account that may use the
# subscription and the state storage (Storage Blob Data Contributor).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"

STACK="${ROOT}/infra/terraform/stacks/platform"
ENV_NAME="${1:-}"
ACTION="${2:-}"
SELECTION="${3:-all}"

usage="usage: tf.sh dev|staging|prod validate|plan|apply|destroy|output [components|output-name]"
[[ "${ENV_NAME}" =~ ^(dev|staging|prod)$ ]] || die "${usage}"
case "$ACTION" in
  validate|output|plan) ;;
  apply|destroy) bash "${ROOT}/scripts/ops/require-writable-env.sh" "$ENV_NAME" ;;
  *) die "${usage}" ;;
esac
require_cmd terraform

VAR_FILE="envs/${ENV_NAME}.tfvars"
BACKEND="envs/${ENV_NAME}.backend.hcl"
[[ -f "${STACK}/${VAR_FILE}" ]] || die "missing ${STACK}/${VAR_FILE}"

# The environment file pins its subscription: use the same one for the state
# backend unless the caller already chose (ARM_SUBSCRIPTION_ID).
if [[ -z "${ARM_SUBSCRIPTION_ID:-}" ]]; then
  pinned="$(sed -nE 's/^subscription_id[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "${STACK}/${VAR_FILE}")"
  if [[ -n "${pinned}" ]]; then
    export ARM_SUBSCRIPTION_ID="${pinned}"
  fi
fi

tf() {
  terraform -chdir="${STACK}" "$@"
}

init_backend() {
  log_info "terraform init (${BACKEND})"
  if [[ $ENV_NAME == dev ]]; then
    # Only open existing state. Do not initialize a missing state during retirement.
    [[ ${TF_WORKSPACE:-default} == default ]] || die "dev reads require the reviewed default workspace"
    export TF_WORKSPACE=default
    local account container key exists
    account="$(backend_field storage_account_name)"
    container="$(backend_field container_name)"
    key="$(backend_field key)"
    [[ -n $account && -n $container && -n $key ]] || die "dev backend is incomplete"
    exists="$(az storage blob exists --auth-mode login --account-name "$account" \
      --container-name "$container" --name "$key" --query exists -o tsv --only-show-errors 2>/dev/null)" ||
      die "dev state could not be verified; refusing init"
    [[ $exists == true ]] || die "dev state is absent or unreadable; refusing init"
    tf init -input=false -reconfigure -lockfile=readonly -backend-config="${BACKEND}" >/dev/null
    return
  fi
  tf init -input=false -reconfigure -backend-config="${BACKEND}" >/dev/null
}

backend_field() {
  sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"([^\"]+)\"[[:space:]]*$/\1/p" "${STACK}/${BACKEND}"
}

case "${ACTION}" in
  validate)
    terraform fmt -check -recursive -diff "${ROOT}/infra/terraform"
    tf init -input=false -backend=false >/dev/null
    tf validate
    ;;
  plan | apply | destroy)
    targets="$(bash "${ROOT}/scripts/ci/tf-targets.sh" "${SELECTION}")"
    args=("${ACTION}" "-var-file=${VAR_FILE}" "-lock-timeout=5m")
    if [[ $ENV_NAME == dev ]]; then
      args+=(-lock=false)
    fi
    # one -target=... argument per word; nothing is added for "all"
    for target in ${targets}; do
      args+=("${target}")
    done
    if [[ "${ACTION}" == "destroy" ]]; then
      log_warn "destroy ${ENV_NAME} (${SELECTION}) in subscription ${ARM_SUBSCRIPTION_ID:-<current az account>}"
    fi
    init_backend
    # apply and destroy show the plan and ask for confirmation
    tf "${args[@]}"
    ;;
  output)
    init_backend
    if [[ $# -ge 3 ]]; then
      tf output "$3"
    else
      tf output
    fi
    ;;
  *)
    die "${usage}"
    ;;
esac
