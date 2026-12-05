#!/usr/bin/env bash
# Turns component names into Terraform -target arguments, so a deploy can be
# limited to exactly the building blocks you name. Used by
# .github/workflows/terraform-deploy.yml and scripts/ops/tf.sh.
#
#   tf-targets.sh all            -> prints nothing (whole environment)
#   tf-targets.sh aks,acr        -> -target=module.aks -target=... -target=module.acr
#   tf-targets.sh --list         -> component names and their Terraform addresses
#
# Terraform adds whatever a target depends on (aks brings the network, the
# Log Analytics workspace and, if enabled, the registry it pulls from), so the
# list only has to name what you want, not its prerequisites.
#
# Adding a resource to the stack: give it a line in addresses_for() and add its
# name to COMPONENTS. Nothing else needs to change in the workflow.
set -euo pipefail

COMPONENTS="foundation network monitoring acr aks keyvault data identities jumpbox edge alerts budget"

# addresses_for <component> - Terraform addresses in infra/terraform/stacks/platform
addresses_for() {
  case "$1" in
    foundation) echo "azurerm_resource_group.this" ;;
    network)    echo "module.network" ;;
    monitoring) echo "azurerm_log_analytics_workspace.this" ;;
    acr)        echo "module.acr" ;;
    aks)        echo "module.aks azurerm_role_assignment.aks_acr_pull" ;;
    keyvault)   echo "module.keyvault" ;;
    data)       echo "module.data" ;;
    identities) echo "module.workload_identity" ;;
    jumpbox)    echo "module.jumpbox" ;;
    edge)       echo "module.edge" ;;
    alerts)     echo "azurerm_monitor_action_group.platform azurerm_monitor_metric_alert.aks_node_cpu" ;;
    budget)     echo "azurerm_consumption_budget_resource_group.this" ;;
    *)          return 1 ;;
  esac
}

fail() {
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
    echo "::error::$*" >&2
  else
    echo "error: $*" >&2
  fi
  exit 2
}

if [[ $# -ne 1 ]]; then
  fail "usage: tf-targets.sh all | <component>[,<component>...] | --list"
fi

if [[ "$1" == "--list" ]]; then
  for component in ${COMPONENTS}; do
    printf '%-11s %s\n' "${component}" "$(addresses_for "${component}")"
  done
  exit 0
fi

# Commas and spaces both separate names; anything else is rejected before it
# gets anywhere near a command line.
if [[ ! "$1" =~ ^[a-z,\ ]+$ ]]; then
  fail "components may only contain lowercase names separated by commas: '$1'"
fi

requested="${1//,/ }"
targets=""
count=0
for component in ${requested}; do
  count=$((count + 1))
  if [[ "${component}" == "all" ]]; then
    targets=""
    all=true
    continue
  fi
  addresses="$(addresses_for "${component}")" ||
    fail "unknown component '${component}'. Valid: all ${COMPONENTS}"
  for address in ${addresses}; do
    case " ${targets} " in
      *" -target=${address} "*) ;;
      *) targets="${targets:+${targets} }-target=${address}" ;;
    esac
  done
done

if [[ ${count} -eq 0 ]]; then
  fail "no component given. Valid: all ${COMPONENTS}"
fi
if [[ "${all:-false}" == "true" ]]; then
  if [[ ${count} -gt 1 ]]; then
    fail "'all' cannot be combined with other components"
  fi
  exit 0
fi

echo "${targets}"
