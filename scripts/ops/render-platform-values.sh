#!/usr/bin/env bash
# Feeds Terraform outputs into the GitOps layer, replacing the manual step of
# copying client IDs / hostnames from the portal into YAML.
#   terraform output -json  ->  gitops/envs/<env>/apps/*.yaml + platform/*.yaml
# Only non-secret identifiers are written; secrets stay in Key Vault.
# Outputs of components that are switched off (envs/<env>.tfvars) are null;
# the values that depend on them are left untouched.
#
# Usage: render-platform-values.sh --env prod [--tf-dir infra/terraform/stacks/platform]
#        (or pipe JSON: terraform output -json | render-platform-values.sh --env prod --stdin)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"
require_cmd jq yq

ENV_NAME="" TF_DIR="${ROOT}/infra/terraform/stacks/platform" FROM_STDIN=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="$2"; shift ;;
    --tf-dir) TF_DIR="$2"; shift ;;
    --stdin) FROM_STDIN=true ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
[[ "${ENV_NAME}" =~ ^(dev|staging|prod)$ ]] || die "--env dev|staging|prod required"

if ${FROM_STDIN}; then
  out="$(cat)"
else
  require_cmd terraform
  out="$(terraform -chdir="${TF_DIR}" output -json)"
fi

# opt <jq-path> - the output's value, or empty when the output is null/absent
opt() { jq -r "$1 // empty" <<<"${out}"; }
envdir="${ROOT}/gitops/envs/${ENV_NAME}"

acr="$(opt '.acr_login_server.value')"
sb="$(opt '.servicebus_fqdn.value')"
redis="$(opt '.redis_host.value')"
order_id="$(opt '.workload_client_ids.value.order')"
notif_id="$(opt '.workload_client_ids.value.notification')"
keda_id="$(opt '.workload_client_ids.value.keda')"
eso_id="$(opt '.workload_client_ids.value["external-secrets"]')"
cm_id="$(opt '.workload_client_ids.value["cert-manager"]')"

if [[ -n "${acr}" ]]; then
  for f in "${envdir}"/apps/*.yaml; do
    svc="$(basename "${f}" .yaml)"
    REPO="${acr}/shopsphere/${svc}" yq -i '.image.repository = strenv(REPO)' "${f}"
  done
else
  log_warn "no container registry output (acr component off): image repositories left as they are"
fi

if [[ -n "${sb}" && -n "${order_id}" && -n "${notif_id}" && -n "${keda_id}" ]]; then
  ORDER_ID="${order_id}" SB="${sb}" \
    yq -i '.serviceAccount.workloadIdentityClientId = strenv(ORDER_ID) | .env.SERVICEBUS_FQDN = strenv(SB)' "${envdir}/apps/order.yaml"

  NOTIF_ID="${notif_id}" KEDA_ID="${keda_id}" SB="${sb}" SBNS="${sb%%.*}" \
    yq -i '.serviceAccount.workloadIdentityClientId = strenv(NOTIF_ID)
           | .env.SERVICEBUS_FQDN = strenv(SB)
           | .autoscaling.keda.serviceBus.namespace = strenv(SBNS)
           | .autoscaling.keda.serviceBus.identityClientId = strenv(KEDA_ID)' "${envdir}/apps/notification.yaml"
else
  log_warn "no Service Bus / workload identity outputs (data or workload_identity component off): order and notification left as they are"
fi

if [[ -n "${redis}" ]]; then
  URL="rediss://${redis}:10000" yq -i '.env.REDIS_URL = strenv(URL)' "${envdir}/apps/cart.yaml"
else
  log_warn "no Redis output (data component off): cart left as it is"
fi

if [[ -n "${eso_id}" ]]; then
  ESO_ID="${eso_id}" \
    yq -i '.serviceAccount.annotations["azure.workload.identity/client-id"] = strenv(ESO_ID)' "${envdir}/platform/external-secrets.yaml"
fi

if [[ -n "${cm_id}" ]]; then
  CM_ID="${cm_id}" yq -i '.serviceAccount.annotations["azure.workload.identity/client-id"] = strenv(CM_ID)' "${envdir}/platform/cert-manager.yaml"
fi

log_info "updated ${envdir}; review with: git diff -- gitops/envs/${ENV_NAME}"
