#!/usr/bin/env bash
# Helper for the Istio-based service mesh add-on, whose control plane is
# installed per revision (asm-1-31, asm-1-32, ...). A minor upgrade is a canary:
#
#   1. istio-revision.sh available --location <region>      what the region offers
#   2. terraform.tfvars: service_mesh.revisions = ["asm-1-31", "asm-1-32"]; apply
#      (both control planes now run side by side in aks-istio-system)
#   3. istio-revision.sh relabel --env dev --from asm-1-31 --to asm-1-32 --restart
#      (namespaces move to the new revision, workloads restart with new sidecars)
#   4. istio-revision.sh status --env dev                    nothing left on the old one
#   5. terraform.tfvars: service_mesh.revisions = ["asm-1-32"]; apply
#
# Namespaces join the mesh with the label istio.io/rev=<revision>; the usual
# istio-injection=enabled label is ignored by the add-on.
#
# If a namespace's labels are managed in Git (Argo CD), change the label there
# instead: `relabel` is for namespaces that are not under GitOps control, and
# Argo CD would revert it.
#
# Usage:
#   istio-revision.sh available --location <region> [--subscription ID]
#   istio-revision.sh status    --env dev
#   istio-revision.sh relabel   --env dev --from asm-1-31 --to asm-1-32 [--restart]
#
# status and relabel use your current kubectl context (aks-ops.sh credentials).
# DRY_RUN=true prints the changing commands instead of running them.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"

COMMAND="${1:-}"
if [[ $# -gt 0 ]]; then
  shift
fi

ENV_NAME="" PROJECT="shopsphere" LOCATION="" SUBSCRIPTION="" FROM="" TO="" RESTART=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="$2"; shift ;;
    --project) PROJECT="$2"; shift ;;
    --location) LOCATION="$2"; shift ;;
    --subscription) SUBSCRIPTION="$2"; shift ;;
    --from) FROM="$2"; shift ;;
    --to) TO="$2"; shift ;;
    --restart) RESTART=true ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done

valid_revision() {
  [[ "$1" =~ ^asm-[0-9]+-[0-9]+$ ]]
}

case "${COMMAND}" in
  available)
    require_cmd az
    [[ -n "${LOCATION}" ]] || die "available needs --location <region>"
    if [[ -n "${SUBSCRIPTION}" ]]; then
      az aks mesh get-revisions --subscription "${SUBSCRIPTION}" --location "${LOCATION}" -o table
    else
      az aks mesh get-revisions --location "${LOCATION}" -o table
    fi
    ;;

  status)
    require_cmd kubectl
    if [[ -n "${ENV_NAME}" ]] && command -v az >/dev/null 2>&1; then
      log_info "revisions installed on aks-${PROJECT}-${ENV_NAME}:"
      az aks show --resource-group "rg-${PROJECT}-${ENV_NAME}" --name "aks-${PROJECT}-${ENV_NAME}" \
        --query 'serviceMeshProfile.istio.revisions' -o tsv
    fi
    log_info "control plane pods:"
    kubectl get pods -n aks-istio-system -o wide
    log_info "namespaces in the mesh and the revision they use:"
    kubectl get namespaces -l istio.io/rev -L istio.io/rev
    ;;

  relabel)
    require_cmd kubectl
    valid_revision "${FROM}" || die "relabel needs --from asm-<major>-<minor>"
    valid_revision "${TO}" || die "relabel needs --to asm-<major>-<minor>"
    kubectl get deployment "istiod-${TO}" -n aks-istio-system >/dev/null 2>&1 ||
      die "revision ${TO} is not installed on this cluster yet: add it to service_mesh.revisions and apply first"

    namespaces="$(kubectl get namespaces -l "istio.io/rev=${FROM}" -o jsonpath='{.items[*].metadata.name}')"
    if [[ -z "${namespaces}" ]]; then
      log_info "no namespace uses ${FROM}"
      exit 0
    fi
    for namespace in ${namespaces}; do
      log_info "namespace ${namespace}: ${FROM} -> ${TO}"
      run_cmd kubectl label namespace "${namespace}" "istio.io/rev=${TO}" --overwrite
      if [[ "${RESTART}" == "true" ]]; then
        # new pods get the sidecar of the new revision; old pods keep working until replaced
        run_cmd kubectl rollout restart deployment,statefulset,daemonset -n "${namespace}" ||
          log_warn "nothing to restart in ${namespace}"
      fi
    done
    if [[ "${RESTART}" != "true" ]]; then
      log_warn "pods keep their old sidecar until they restart: repeat with --restart or roll the workloads yourself"
    fi
    log_info "Argo Rollouts workloads are not restarted by kubectl rollout: use 'kubectl argo rollouts restart <name> -n <namespace>'"
    ;;

  *)
    die "usage: istio-revision.sh available|status|relabel [options] (see the header of this script)"
    ;;
esac
