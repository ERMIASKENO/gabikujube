#!/usr/bin/env bash
# Validates everything Argo CD would apply, without a cluster:
#   1. helm lint the golden-path chart
#   2. helm template every service x environment (exact Argo CD value layering)
#   3. kustomize build every cluster-config overlay and Argo CD cluster dir
#   4. kubeconform all of it against K8s + CRD schemas (Rollouts, Istio, ...)
#   5. fail if the mesh revision in gitops/ is not the one Terraform installs
#   6. fail if a changed secret would not restart the services that use it
#   7. fail if generated Argo CD files are stale vs components.yaml
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"
require_cmd helm kustomize kubeconform yq

CHART="${ROOT}/deploy/charts/microservice"
OUT="$(mktemp -d)"
on_exit "rm -rf '${OUT}'"
K8S_VERSION="${K8S_VERSION:-1.36.0}"
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

log_info "helm lint"
helm lint "${CHART}" --strict -f "${ROOT}/gitops/apps/cart/values.yaml" -f "${ROOT}/gitops/envs/dev/apps/cart.yaml"

for env in dev staging prod; do
  for dir in "${ROOT}"/gitops/apps/*/; do
    svc="$(basename "${dir}")"
    helm template "${svc}" "${CHART}" --namespace shop \
      -f "${dir}/values.yaml" \
      -f "${ROOT}/gitops/envs/${env}/values.yaml" \
      -f "${ROOT}/gitops/envs/${env}/apps/${svc}.yaml" \
      >"${OUT}/app-${env}-${svc}.yaml"
  done
  kustomize build "${ROOT}/gitops/cluster-config/overlays/${env}" >"${OUT}/cluster-config-${env}.yaml"
  kustomize build "${ROOT}/gitops/clusters/${env}" >"${OUT}/argocd-${env}.yaml"
done
log_info "rendered $(find "${OUT}" -name '*.yaml' | wc -l) files"

kubeconform -strict -summary -output pretty \
  -kubernetes-version "${K8S_VERSION}" \
  -schema-location default -schema-location "${CRD_SCHEMAS}" \
  "${OUT}"/*.yaml

# The Istio add-on is installed per revision: the namespace label and the mesh
# ConfigMap in gitops/ must name a revision that Terraform installs.
log_info "checking the mesh revision in gitops/ against infra/terraform"
tf_revisions="$(grep -o 'asm-[0-9][0-9]*-[0-9][0-9]*' "${ROOT}/infra/terraform/stacks/platform/terraform.tfvars" | sort -u || true)"
for env in dev staging prod; do
  rendered="${OUT}/cluster-config-${env}.yaml"
  label="$(grep -o 'istio.io/rev: *"\{0,1\}asm-[0-9][0-9]*-[0-9][0-9]*' "${rendered}" | grep -o 'asm-[0-9][0-9]*-[0-9][0-9]*' | sort -u || true)"
  [[ -n "${label}" && "$(wc -l <<<"${label}")" -eq 1 ]] || die "${env}: expected exactly one istio.io/rev namespace label, found: ${label:-none}"
  grep -qxF "${label}" <<<"${tf_revisions}" || die "${env}: namespaces use mesh revision ${label}, but terraform.tfvars installs: $(tr '\n' ' ' <<<"${tf_revisions}")"
  grep -q "name: istio-shared-configmap-${label}\$" "${rendered}" || die "${env}: ConfigMap istio-shared-configmap-${label} is missing (gitops/cluster-config/base/istio/mesh-config.yaml)"
  if grep -q 'istio-injection' "${rendered}"; then
    die "${env}: istio-injection labels are ignored by the AKS Istio add-on; use istio.io/rev"
  fi
done

# A service reads its secrets when it starts. The services are Argo Rollouts,
# which Reloader restarts on a changed Secret only when it is told to watch
# Rollouts; and it must restart them, not change their pod template, or Argo CD
# undoes the change. Without either, a rotated password never reaches the pods.
log_info "checking that a changed secret restarts the services"
grep -Eq '^[[:space:]]+isArgoRollouts:[[:space:]]*true' "${ROOT}/gitops/platform/values/reloader.yaml" ||
  die "gitops/platform/values/reloader.yaml must set reloader.isArgoRollouts: true (the services are Argo Rollouts)"
for rendered in "${OUT}"/app-*.yaml; do
  if grep -q '^kind: ExternalSecret$' "${rendered}" && grep -q '^kind: Rollout$' "${rendered}"; then
    grep -q 'reloader.stakater.com/rollout-strategy: restart' "${rendered}" ||
      die "$(basename "${rendered}"): a Rollout with an ExternalSecret needs the annotation reloader.stakater.com/rollout-strategy: restart"
    grep -q 'reloader.stakater.com/auto: "true"' "${rendered}" ||
      die "$(basename "${rendered}"): a Rollout with an ExternalSecret needs reloader.stakater.com/auto on its pods"
  fi
done

log_info "checking generated Argo CD manifests are up to date"
bash "${ROOT}/scripts/ops/render-cluster-apps.sh" >/dev/null 2>&1
if ! git -C "${ROOT}" diff --quiet -- gitops/clusters gitops/bootstrap; then
  git -C "${ROOT}" --no-pager diff --stat -- gitops/clusters gitops/bootstrap
  die "gitops/clusters is stale: run scripts/ops/render-cluster-apps.sh and commit"
fi
log_info "all manifests valid"
