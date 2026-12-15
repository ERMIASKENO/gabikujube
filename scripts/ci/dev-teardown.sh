#!/usr/bin/env bash
# Dev teardown helper for terraform-deploy.yml. Used only when the run is
# environment=dev, action=destroy, components=all; staging and prod never call it.
#
#   dev-teardown.sh start <subscription-id>
#       Starts a stopped PostgreSQL server and a stopped AKS cluster in the dev
#       resource group. Terraform must read and delete the databases and the
#       node pools, which Azure refuses while they are stopped. Whatever no
#       longer exists is skipped, so a teardown that broke off halfway is
#       finished by running it again.
#
#   dev-teardown.sh unprotect
#       In this CI checkout only (nothing is committed), turns off the
#       prevent_destroy guards of the dev data and Key Vault resources and lets
#       the provider delete the dev resource group with anything Azure added to
#       it. Stops with an error if the guards differ from the ones listed here,
#       so a newly protected resource is never removed by surprise.
#
#   dev-teardown.sh forget-access
#       Run in the stack directory after terraform init. Takes the role
#       assignments (and any other Microsoft.Authorization object) out of the
#       dev state (terraform state rm) without touching them in Azure. The
#       pipeline identity is a Contributor, which may not remove role
#       assignments, so a destroy that includes them stops with
#       AuthorizationFailed. They sit on resources inside the dev resource
#       group, which the teardown deletes; a rebuild creates new ones
#       (docs/DEV-TEARDOWN-REBUILD.md).
#
# Never touched: the state storage (rg-shopsphere-tfstate) and the state blob.
# The Key Vault is soft-deleted, not purged (purge protection, 90 days).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
RG="rg-shopsphere-dev"
CLUSTER="aks-shopsphere-dev"
POLL="${DEV_TEARDOWN_POLL:-20}"     # seconds between two looks at a busy resource
LIMIT="${DEV_TEARDOWN_LIMIT:-1200}" # seconds a busy resource gets to settle

die() { echo "::error::dev-teardown: $*" >&2; exit 1; }
say() { echo "dev-teardown: $*"; }

[[ "${ENV:-}" == "dev" ]] || die "runs for the dev environment only (ENV=${ENV:-unset})"

pg_state() { az postgres flexible-server show --subscription "$1" -g "${RG}" -n "$2" --query state -o tsv </dev/null; }
aks_field() { az aks list --subscription "$1" -g "${RG}" --query "[?name=='${CLUSTER}'] | [0].$2" -o tsv </dev/null; }

start_services() {
  local sub="${1:-}" servers name state waited power prov
  [[ -n "${sub}" ]] || die "usage: dev-teardown.sh start <subscription-id>"

  if [[ "$(az group exists --subscription "${sub}" --name "${RG}" -o tsv)" != "true" ]]; then
    say "${RG} does not exist: nothing to start"
    return 0
  fi

  # PostgreSQL: Terraform deletes the databases before the server.
  servers="$(az postgres flexible-server list --subscription "${sub}" -g "${RG}" --query '[].[name, state]' -o tsv)" ||
    die "cannot list the PostgreSQL servers of ${RG}"
  while IFS=$'\t' read -r name state; do
    [[ -n "${name}" ]] || continue
    waited=0
    until [[ "${state}" == "Ready" || "${state}" == "Stopped" ]]; do
      (( waited < LIMIT )) || die "PostgreSQL ${name} stayed ${state} for ${LIMIT}s; run the teardown again later"
      say "PostgreSQL ${name} is ${state}; waiting"
      sleep "${POLL}"
      waited=$(( waited + POLL ))
      state="$(pg_state "${sub}" "${name}")"
    done
    if [[ "${state}" == "Stopped" ]]; then
      say "starting PostgreSQL ${name} so that its databases can be deleted"
      az postgres flexible-server start --subscription "${sub}" -g "${RG}" -n "${name}" -o none </dev/null
      [[ "$(pg_state "${sub}" "${name}")" == "Ready" ]] || die "PostgreSQL ${name} did not become Ready"
    fi
    say "PostgreSQL ${name} is running"
  done <<<"${servers}"

  # AKS: Azure refuses to delete the node pools of a stopped cluster.
  prov="$(aks_field "${sub}" provisioningState)" || die "cannot read cluster ${CLUSTER}"
  if [[ -z "${prov}" ]]; then
    say "cluster ${CLUSTER} does not exist: nothing to start"
    return 0
  fi
  waited=0
  until [[ "${prov}" == "Succeeded" || "${prov}" == "Failed" || "${prov}" == "Canceled" ]]; do
    (( waited < LIMIT )) || die "cluster ${CLUSTER} stayed ${prov} for ${LIMIT}s; run the teardown again later"
    say "cluster ${CLUSTER} is ${prov}; waiting"
    sleep "${POLL}"
    waited=$(( waited + POLL ))
    prov="$(aks_field "${sub}" provisioningState)"
  done
  power="$(aks_field "${sub}" powerState.code)"
  if [[ "${power}" == "Stopped" ]]; then
    say "starting cluster ${CLUSTER} so that its node pools can be deleted (several minutes)"
    az aks start --subscription "${sub}" -g "${RG}" -n "${CLUSTER}" -o none </dev/null
    [[ "$(aks_field "${sub}" powerState.code)" == "Running" ]] || die "cluster ${CLUSTER} did not start"
  fi
  say "cluster ${CLUSTER} is running"
}

unprotect() {
  python3 - "${ROOT}/infra/terraform" <<'PY'
import pathlib, re, sys

tf = pathlib.Path(sys.argv[1])
guard = re.compile(r"^(\s*prevent_destroy\s*=\s*)true\b", re.M)
# The protected dev resources this teardown is meant to remove, per file.
expected = {
    "modules/data/main.tf": 5,      # PostgreSQL server, inventory/users/orders databases, Service Bus
    "modules/keyvault/main.tf": 1,  # Key Vault (soft-deleted, never purged)
}
found = {}
for path in sorted([*tf.glob("modules/**/*.tf"), *tf.glob("stacks/platform/**/*.tf")]):
    count = len(guard.findall(path.read_text()))
    if count:
        found[path.relative_to(tf).as_posix()] = count
if found != expected:
    sys.exit(f"::error::dev-teardown: prevent_destroy guards are {found}, expected {expected}. "
             "Update scripts/ci/dev-teardown.sh deliberately before a teardown removes anything new.")
providers = tf / "stacks/platform/providers.tf"
rg_guard = re.compile(r"^(\s*prevent_deletion_if_contains_resources\s*=\s*)true\b", re.M)
text = providers.read_text()
if len(rg_guard.findall(text)) != 1:
    sys.exit("::error::dev-teardown: expected one prevent_deletion_if_contains_resources = true in providers.tf")
# Everything checked: now change this checkout.
for rel in expected:
    path = tf / rel
    path.write_text(guard.sub(r"\1false", path.read_text()))
providers.write_text(rg_guard.sub(r"\1false", text))
print("dev-teardown: in this checkout only: 6 prevent_destroy guards off; "
      "the dev resource group may be deleted with what Azure added to it")
PY
}

forget_access() {
  local found addrs=()
  [[ -f "${PWD}/providers.tf" ]] || die "forget-access runs in the stack directory (infra/terraform/stacks/platform)"
  found="$(terraform show -json | python3 -c '
import json, re, sys

state = json.load(sys.stdin)
# Microsoft.Authorization objects: deleting them needs Microsoft.Authorization/*/delete,
# which Contributor lacks.
AUTHZ = re.compile(r"^azurerm_(role_assignment|role_definition|management_lock|"
                   r"(resource_group_|resource_|subscription_)?policy_assignment|policy_(set_)?definition)$")

def walk(module):
    yield from module.get("resources", [])
    for child in module.get("child_modules", []):
        yield from walk(child)

for r in walk(state.get("values", {}).get("root_module", {})):
    if r.get("mode") != "managed":
        continue
    azapi_type = str((r.get("values") or {}).get("type", ""))
    if AUTHZ.match(r["type"]) or (
        r["type"] == "azapi_resource" and azapi_type.lower().startswith("microsoft.authorization/")
    ):
        print(r["address"])
')" || die "cannot read the dev state"
  if [[ -z "${found}" ]]; then
    say "no role assignments or other access objects in the dev state"
    return 0
  fi
  mapfile -t addrs <<<"${found}"
  say "leaving ${#addrs[@]} role assignments/access objects to Azure (out of the state, not deleted):"
  printf '  %s\n' "${addrs[@]}"
  terraform state rm -lock-timeout=5m "${addrs[@]}" >/dev/null
  say "they are out of the dev state; Terraform will not try to delete them"
}

case "${1:-}" in
  start) start_services "${2:-}" ;;
  unprotect) unprotect ;;
  forget-access) forget_access ;;
  *) die "usage: dev-teardown.sh start <subscription-id> | unprotect | forget-access" ;;
esac
