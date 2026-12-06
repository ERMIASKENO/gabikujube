#!/usr/bin/env bash
# Day-to-day operations on an environment's AKS cluster.
#
# Usage: aks-ops.sh <command> --env dev [--project shopsphere]
#                             [--resource-group RG] [--cluster NAME] [--subscription ID]
#
#   status               power state, versions, node pools, add-ons, mesh revisions
#   credentials          fetch a kubeconfig (works for local accounts and for Entra sign-in)
#   upgrades             Kubernetes versions the cluster can move to
#   node-image-upgrade   roll every node pool to the latest node image now
#   stop                 stop the cluster: nodes are deallocated, compute cost stops
#   start                start a stopped cluster
#   rotate-certs         rotate the cluster certificates (restarts nodes; needs --yes)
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
require_cmd az

COMMAND="${1:-}"
if [[ $# -gt 0 ]]; then
  shift
fi

ENV_NAME="" PROJECT="shopsphere" RG="" CLUSTER="" SUBSCRIPTION="" ASSUME_YES=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="$2"; shift ;;
    --project) PROJECT="$2"; shift ;;
    --resource-group) RG="$2"; shift ;;
    --cluster) CLUSTER="$2"; shift ;;
    --subscription) SUBSCRIPTION="$2"; shift ;;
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
  die "usage: aks-ops.sh status|credentials|upgrades|node-image-upgrade|stop|start|rotate-certs --env dev|staging|prod"

if [[ -n "${SUBSCRIPTION}" ]]; then
  az account set --subscription "${SUBSCRIPTION}"
fi

cluster=(--resource-group "${RG}" --name "${CLUSTER}")

node_pools() {
  az aks nodepool list --resource-group "${RG}" --cluster-name "${CLUSTER}" --query '[].name' -o tsv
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

  *)
    die "unknown command ${COMMAND}"
    ;;
esac
