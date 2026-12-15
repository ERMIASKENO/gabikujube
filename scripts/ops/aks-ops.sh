#!/usr/bin/env bash
# Day-to-day operations on an environment's AKS cluster.
#
# Usage: aks-ops.sh <command> --env dev [--project shopsphere]
#                             [--resource-group RG] [--cluster NAME] [--subscription ID]
#                             [--address IPV4]
#
#   status               power state, versions, node pools, add-ons, mesh revisions
#   credentials          fetch a kubeconfig (works for local accounts and for Entra sign-in)
#   upgrades             Kubernetes versions the cluster can move to
#   node-image-upgrade   roll every node pool to the latest node image now
#   stop                 stop the cluster: nodes are deallocated, compute cost stops
#   start                start a stopped cluster
#   rotate-certs         rotate the cluster certificates (restarts nodes; needs --yes)
#   api-access           which addresses may reach the Kubernetes API (kubectl), and
#                        whether the address of this shell is one of them
#   allow-my-address     admit the address of this shell to the Kubernetes API until
#                        the next deploy of component aks
#
# api-access and allow-my-address are for a cluster whose API is limited to a
# list of addresses (aks.api_authorized_ip_ranges in envs/<env>.tfvars). The
# list in Git stays the rule: allow-my-address adds one address on top of what
# is in force, for a shell whose address is not worth listing (Azure Cloud
# Shell has a different one in every session), and Terraform puts the list of
# Git back at the next deploy of component aks. The address of this shell is
# looked up at https://api.ipify.org; --address names it instead.
#
# Resource names follow the Terraform convention (rg-<project>-<env>,
# aks-<project>-<env>); override them with --resource-group / --cluster.
# Node counts and sizes are owned by Terraform: change them in
# envs/<env>.tfvars, not here, or the next apply reverts them.
# DRY_RUN=true prints the changing commands instead of running them.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"

COMMAND="${1:-}"
if [[ $# -gt 0 ]]; then
  shift
fi

ENV_NAME="" PROJECT="shopsphere" RG="" CLUSTER="" SUBSCRIPTION="" ASSUME_YES=false ADDRESS=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="$2"; shift ;;
    --project) PROJECT="$2"; shift ;;
    --resource-group) RG="$2"; shift ;;
    --cluster) CLUSTER="$2"; shift ;;
    --subscription) SUBSCRIPTION="$2"; shift ;;
    --address) ADDRESS="$2"; shift ;;
    --yes) ASSUME_YES=true ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done

if [[ -n "${ENV_NAME}" ]]; then
  [[ "${ENV_NAME}" =~ ^(dev|staging|prod)$ ]] || die "--env must be dev, staging or prod"
  RG="${RG:-rg-${PROJECT}-${ENV_NAME}}"
  CLUSTER="${CLUSTER:-aks-${PROJECT}-${ENV_NAME}}"
fi
[[ -n "${COMMAND}" && -n "${RG}" && -n "${CLUSTER}" ]] ||
  die "usage: aks-ops.sh status|credentials|upgrades|node-image-upgrade|stop|start|rotate-certs|api-access|allow-my-address --env dev|staging|prod"

case "$COMMAND" in
  status|upgrades|api-access|stop) ;;
  *) bash "${ROOT}/scripts/ops/require-writable-env.sh" "$ENV_NAME" "$RG" "$CLUSTER" ;;
esac
require_cmd az
if [[ -n "${SUBSCRIPTION}" ]]; then
  az account set --subscription "${SUBSCRIPTION}"
fi

cluster=(--resource-group "${RG}" --name "${CLUSTER}")

node_pools() {
  az aks nodepool list --resource-group "${RG}" --cluster-name "${CLUSTER}" --query '[].name' -o tsv
}

# The addresses the API server admits, comma-separated on one line; empty when
# it admits every address.
authorized_ranges() {
  az aks show "${cluster[@]}" -o tsv \
    --query "join(',', apiServerAccessProfile.authorizedIpRanges || \`[]\`)"
}

# The public IPv4 address this shell reaches the internet from.
my_address() {
  local address="${ADDRESS}"
  if [[ -z "${address}" ]]; then
    require_cmd curl
    address="$(curl -fsS --max-time 10 https://api.ipify.org)" ||
      die "could not look up the public address of this shell (https://api.ipify.org did not answer): name it with --address"
  fi
  [[ "${address}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "not an IPv4 address: ${address}"
  printf '%s' "${address}"
}

ip_to_int() {
  local a b c d
  IFS=. read -r a b c d <<<"$1"
  echo $(( (a << 24) + (b << 16) + (c << 8) + d ))
}

# in_range <address> <address or CIDR>
in_range() {
  local network="${2%/*}" bits=32 mask
  if [[ "$2" == */* ]]; then
    bits="${2#*/}"
  fi
  mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
  (( ($(ip_to_int "$1") & mask) == ($(ip_to_int "${network}") & mask) ))
}

# admitted <address> <comma-separated ranges>
admitted() {
  local range list
  IFS=, read -r -a list <<<"$2"
  for range in "${list[@]}"; do
    if in_range "$1" "${range}"; then
      return 0
    fi
  done
  return 1
}

case "${COMMAND}" in
  status)
    az aks show "${cluster[@]}" -o table --query '{
      name: name, location: location, power: powerState.code, state: provisioningState,
      kubernetes: currentKubernetesVersion, tier: sku.tier, localAccounts: !disableLocalAccounts,
      networkPolicy: networkProfile.networkPolicy, pluginMode: networkProfile.networkPluginMode}'
    echo
    az aks nodepool list --resource-group "${RG}" --cluster-name "${CLUSTER}" -o table --query '[].{
      pool: name, mode: mode, size: vmSize, nodes: count, min: minCount, max: maxCount,
      kubernetes: currentOrchestratorVersion, image: nodeImageVersion, state: provisioningState}'
    echo
    az aks show "${cluster[@]}" -o json --query '{
      serviceMesh: serviceMeshProfile.mode, meshRevisions: serviceMeshProfile.istio.revisions,
      containerInsights: addonProfiles.omsagent.enabled, azurePolicy: addonProfiles.azurepolicy.enabled,
      keda: workloadAutoScalerProfile.keda.enabled, upgradeChannel: autoUpgradeProfile.upgradeChannel,
      nodeOsChannel: autoUpgradeProfile.nodeOsUpgradeChannel}'
    ;;

  credentials)
    require_cmd kubectl
    az aks get-credentials "${cluster[@]}" --overwrite-existing
    # Entra-enabled clusters hand out a kubeconfig that signs in through kubelogin;
    # clusters with local accounts hand out a client certificate and need nothing more.
    if kubectl config view --minify -o jsonpath='{.users[0].user.exec.command}' | grep -q kubelogin; then
      require_cmd kubelogin
      kubelogin convert-kubeconfig -l azurecli
    fi
    kubectl get nodes -o wide
    ;;

  upgrades)
    az aks get-upgrades "${cluster[@]}" -o table
    echo
    log_info "node image versions per pool (latest available vs running: az aks nodepool get-upgrades)"
    while read -r pool; do
      az aks nodepool get-upgrades --resource-group "${RG}" --cluster-name "${CLUSTER}" --nodepool-name "${pool}" \
        --query '{pool: name, latestNodeImage: latestNodeImageVersion}' -o tsv </dev/null
    done < <(node_pools)
    log_info "minor upgrades go through Terraform: bump kubernetes_version in terraform.tfvars, dev first"
    ;;

  node-image-upgrade)
    while read -r pool; do
      log_info "upgrading node image of pool ${pool}"
      run_cmd az aks nodepool upgrade --resource-group "${RG}" --cluster-name "${CLUSTER}" \
        --name "${pool}" --node-image-only </dev/null
    done < <(node_pools)
    ;;

  stop)
    log_warn "stopping ${CLUSTER}: workloads go down until the cluster is started again"
    run_cmd az aks stop "${cluster[@]}"
    ;;

  start)
    run_cmd az aks start "${cluster[@]}"
    ;;

  rotate-certs)
    if [[ "${ASSUME_YES}" != "true" ]]; then
      die "rotate-certs restarts every node and interrupts workloads; repeat with --yes"
    fi
    run_cmd az aks rotate-certs "${cluster[@]}" --yes
    log_info "fetch a new kubeconfig afterwards: aks-ops.sh credentials --env ${ENV_NAME:-<env>}"
    ;;

  api-access)
    ranges="$(authorized_ranges)"
    if [[ -z "${ranges}" ]]; then
      log_info "the API server of ${CLUSTER} accepts connections from any address"
      exit 0
    fi
    log_info "the API server of ${CLUSTER} accepts connections from:"
    printf '%s\n' "${ranges//,/$'\n'}"
    address="$(my_address)"
    if admitted "${address}" "${ranges}"; then
      log_info "this shell (${address}) is admitted"
    else
      log_warn "this shell (${address}) is not admitted: kubectl gets no answer from here. 'aks-ops.sh allow-my-address' admits it until the next deploy of component aks; to keep it, add it to aks.api_authorized_ip_ranges in envs/${ENV_NAME:-<env>}.tfvars"
    fi
    ;;

  allow-my-address)
    ranges="$(authorized_ranges)"
    if [[ -z "${ranges}" ]]; then
      log_info "the API server of ${CLUSTER} accepts connections from any address: nothing to add"
      exit 0
    fi
    address="$(my_address)"
    if admitted "${address}" "${ranges}"; then
      log_info "this shell (${address}) is already admitted"
      exit 0
    fi
    log_warn "admitting ${address} to the API server of ${CLUSTER}, next to the ${ranges//,/, } it has; the next deploy of component aks puts the list of envs/${ENV_NAME:-<env>}.tfvars back"
    run_cmd az aks update "${cluster[@]}" --api-server-authorized-ip-ranges "${ranges},${address}/32" --output none
    log_info "the new list is in force within two minutes; then: aks-ops.sh credentials --env ${ENV_NAME:-<env>}"
    ;;

  *)
    die "unknown command ${COMMAND}"
    ;;
esac
