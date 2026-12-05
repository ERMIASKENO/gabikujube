#!/usr/bin/env bash
# Checks a subscription and region BEFORE the first deploy (or after moving an
# environment to another subscription or region): access, resource providers,
# VM sizes, vCPU quota, Kubernetes version and Istio add-on revision.
# Read-only: it changes nothing in Azure.
#
# Usage:
#   aks-preflight.sh --env dev
#       reads subscription, region, VM sizes, Kubernetes version and mesh
#       revision from infra/terraform/stacks/platform (terraform.tfvars + envs/dev.tfvars)
#   aks-preflight.sh --subscription <id> --location <region> \
#       [--vm-size Standard_D8ds_v5:3 --vm-size Standard_D2ls_v5:3] \
#       [--kubernetes-version 1.36] [--mesh-revision asm-1-31]
#
#   --vm-size SIZE:NODES   nodes to budget for that size; include one extra per
#                          pool for surge upgrades. With --env every size found
#                          in the environment file is budgeted with --nodes (default 3).
#
# Exit code 1 if a check fails, 0 otherwise (warnings do not fail).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"
require_cmd az jq

STACK="${ROOT}/infra/terraform/stacks/platform"
ENV_NAME="" SUBSCRIPTION="" LOCATION="" K8S_VERSION="" MESH_REVISION="" NODES=3
VM_SIZES=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="$2"; shift ;;
    --subscription) SUBSCRIPTION="$2"; shift ;;
    --location) LOCATION="$2"; shift ;;
    --vm-size) VM_SIZES+=("$2"); shift ;;
    --nodes) NODES="$2"; shift ;;
    --kubernetes-version) K8S_VERSION="$2"; shift ;;
    --mesh-revision) MESH_REVISION="$2"; shift ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done

# tfvar <file> <key> - first quoted value assigned to <key>, empty if absent
tfvar() {
  sed -nE "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*\"([^\"]+)\".*/\1/p" "$1" | head -n 1
}

if [[ -n "${ENV_NAME}" ]]; then
  env_file="${STACK}/envs/${ENV_NAME}.tfvars"
  shared_file="${STACK}/terraform.tfvars"
  [[ -f "${env_file}" ]] || die "missing ${env_file}"
  SUBSCRIPTION="${SUBSCRIPTION:-$(tfvar "${env_file}" subscription_id)}"
  LOCATION="${LOCATION:-$(tfvar "${env_file}" location)}"
  LOCATION="${LOCATION:-$(tfvar "${shared_file}" location)}"
  K8S_VERSION="${K8S_VERSION:-$(tfvar "${shared_file}" kubernetes_version)}"
  if [[ -z "${MESH_REVISION}" ]]; then
    MESH_REVISION="$(grep -oE 'asm-[0-9]+-[0-9]+' "${shared_file}" | head -n 1 || true)"
  fi
  if [[ ${#VM_SIZES[@]} -eq 0 ]]; then
    while read -r size; do
      VM_SIZES+=("${size}:${NODES}")
    done < <(grep -oE 'vm_size[[:space:]]*=[[:space:]]*"[^"]+"' "${env_file}" | cut -d'"' -f2 | sort -u)
  fi
fi
[[ -n "${SUBSCRIPTION}" && -n "${LOCATION}" ]] || die "usage: aks-preflight.sh --env dev | --subscription <id> --location <region> [options]"

failures=0
warnings=0
pass() { log_info "PASS  $*"; }
warn() {
  log_warn "WARN  $*"
  warnings=$((warnings + 1))
}
fail() {
  log_error "FAIL  $*"
  failures=$((failures + 1))
}

# ------------------------------------------------------------------ access
if account="$(az account show --subscription "${SUBSCRIPTION}" -o json 2>/dev/null)"; then
  pass "subscription $(jq -r '.name' <<<"${account}") (${SUBSCRIPTION}), tenant $(jq -r '.tenantId' <<<"${account}"), state $(jq -r '.state' <<<"${account}")"
else
  die "cannot read subscription ${SUBSCRIPTION}: run 'az login --tenant <tenant>' with an account that has access"
fi

if [[ "$(az account list-locations --subscription "${SUBSCRIPTION}" --query "[?name=='${LOCATION}'] | length(@)" -o tsv)" == "1" ]]; then
  pass "region ${LOCATION} is available to the subscription"
else
  fail "region ${LOCATION} is not available to the subscription (az account list-locations -o table)"
fi

# ------------------------------------------------------ resource providers
# Terraform registers missing providers on apply; the read-only plan identity cannot.
providers="Microsoft.ContainerService Microsoft.ContainerRegistry Microsoft.Network Microsoft.OperationalInsights Microsoft.Insights Microsoft.ManagedIdentity Microsoft.Compute Microsoft.PolicyInsights Microsoft.Consumption"
for namespace in ${providers}; do
  state="$(az provider show --subscription "${SUBSCRIPTION}" --namespace "${namespace}" --query registrationState -o tsv 2>/dev/null || true)"
  if [[ "${state}" == "Registered" ]]; then
    pass "resource provider ${namespace} registered"
  else
    warn "resource provider ${namespace} is '${state:-unknown}': az provider register --subscription ${SUBSCRIPTION} --namespace ${namespace}"
  fi
done

# ------------------------------------------------------- VM sizes and quota
if [[ ${#VM_SIZES[@]} -gt 0 ]]; then
  usage="$(az vm list-usage --subscription "${SUBSCRIPTION}" --location "${LOCATION}" -o json)"
  total_needed=0
  for entry in "${VM_SIZES[@]}"; do
    size="${entry%%:*}"
    nodes="${entry##*:}"
    if [[ "${nodes}" == "${entry}" ]]; then
      nodes="${NODES}"
    fi
    sku="$(az vm list-skus --subscription "${SUBSCRIPTION}" --location "${LOCATION}" --size "${size}" \
      --resource-type virtualMachines --all -o json | jq --arg size "${size}" '[.[] | select(.name == $size)] | first // empty')"
    if [[ -z "${sku}" ]]; then
      fail "VM size ${size} is not offered in ${LOCATION}"
      continue
    fi
    restrictions="$(jq -r '[.restrictions[]?.reasonCode] | unique | join(",")' <<<"${sku}")"
    zones="$(jq -r '[.locationInfo[]?.zones[]?] | unique | join(",")' <<<"${sku}")"
    family="$(jq -r '.family // empty' <<<"${sku}")"
    vcpus="$(jq -r '[.capabilities[]? | select(.name == "vCPUs") | .value] | first // empty' <<<"${sku}")"
    if [[ -n "${restrictions}" ]]; then
      fail "VM size ${size} is restricted for this subscription in ${LOCATION} (${restrictions})"
      continue
    fi
    pass "VM size ${size}: ${vcpus:-?} vCPUs, zones ${zones:-none}"
    if [[ -z "${family}" || ! "${vcpus}" =~ ^[0-9]+$ || ! "${nodes}" =~ ^[0-9]+$ ]]; then
      warn "could not work out the quota need for ${size}; check it in the portal (Quotas)"
      continue
    fi
    needed=$((vcpus * nodes))
    total_needed=$((total_needed + needed))
    free="$(jq -r --arg family "${family}" '[.[] | select(.name.value == $family) | (.limit - .currentValue)] | first // empty' <<<"${usage}")"
    if [[ -z "${free}" ]]; then
      warn "no quota entry found for family ${family}; check it in the portal (Quotas)"
    elif [[ "${free}" -ge "${needed}" ]]; then
      pass "quota ${family}: ${needed} vCPUs needed for ${nodes} x ${size}, ${free} free"
    else
      fail "quota ${family}: ${needed} vCPUs needed for ${nodes} x ${size}, only ${free} free - request an increase or pick another size"
    fi
  done
  regional_free="$(jq -r '[.[] | select(.name.value == "cores") | (.limit - .currentValue)] | first // empty' <<<"${usage}")"
  if [[ -n "${regional_free}" && ${total_needed} -gt 0 ]]; then
    if [[ "${regional_free}" -ge "${total_needed}" ]]; then
      pass "regional vCPU quota: ${total_needed} needed, ${regional_free} free"
    else
      fail "regional vCPU quota: ${total_needed} needed, only ${regional_free} free"
    fi
  fi
else
  warn "no VM sizes given: quota not checked (--vm-size SIZE:NODES or --env)"
fi

# ----------------------------------------------------- Kubernetes version
if [[ -n "${K8S_VERSION}" ]]; then
  versions="$(az aks get-versions --subscription "${SUBSCRIPTION}" --location "${LOCATION}" -o json)"
  offered="$(jq -r '[.values[]?.version] | join(" ")' <<<"${versions}")"
  if jq -e --arg v "${K8S_VERSION}" 'any(.values[]?; .version == $v and (.isPreview // false | not))' <<<"${versions}" >/dev/null; then
    pass "Kubernetes ${K8S_VERSION} is generally available in ${LOCATION}"
  elif jq -e --arg v "${K8S_VERSION}" 'any(.values[]?; .version == $v)' <<<"${versions}" >/dev/null; then
    warn "Kubernetes ${K8S_VERSION} is offered in ${LOCATION} as a preview only"
  else
    fail "Kubernetes ${K8S_VERSION} is not offered in ${LOCATION} (offered: ${offered:-unknown})"
  fi
fi

# ------------------------------------------------- Istio add-on revision
if [[ -n "${MESH_REVISION}" ]]; then
  revisions="$(az aks mesh get-revisions --subscription "${SUBSCRIPTION}" --location "${LOCATION}" -o json)"
  offered="$(jq -r '[.meshRevisions[]?.revision] | join(" ")' <<<"${revisions}")"
  if jq -e --arg r "${MESH_REVISION}" 'any(.meshRevisions[]?; .revision == $r)' <<<"${revisions}" >/dev/null; then
    pass "Istio add-on revision ${MESH_REVISION} is offered in ${LOCATION} (offered: ${offered})"
    if [[ -n "${K8S_VERSION}" ]]; then
      compatible="$(jq -r --arg r "${MESH_REVISION}" '[.meshRevisions[]? | select(.revision == $r) | .compatibleWith[]?.versions[]?] | unique | join(" ")' <<<"${revisions}")"
      case " ${compatible} " in
        *" ${K8S_VERSION}"*) pass "${MESH_REVISION} supports Kubernetes ${K8S_VERSION}" ;;
        "  ") warn "could not read which Kubernetes versions ${MESH_REVISION} supports" ;;
        *) fail "${MESH_REVISION} does not list Kubernetes ${K8S_VERSION} as compatible (supports: ${compatible})" ;;
      esac
    fi
  else
    fail "Istio add-on revision ${MESH_REVISION} is not offered in ${LOCATION} (offered: ${offered:-unknown})"
  fi
fi

if ((failures > 0)); then
  die "${failures} check(s) failed, ${warnings} warning(s) for ${SUBSCRIPTION} in ${LOCATION}"
fi
log_info "preflight passed for ${SUBSCRIPTION} in ${LOCATION} (${warnings} warning(s))"
