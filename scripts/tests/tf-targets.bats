#!/usr/bin/env bats
# The deploy workflow trusts scripts/ci/tf-targets.sh to turn component names
# into Terraform -target arguments; these tests pin that contract.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  SCRIPT="${ROOT}/scripts/ci/tf-targets.sh"
}

@test "all means the whole environment: no -target arguments" {
  run bash "${SCRIPT}" all
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "components become -target arguments in the order given" {
  run bash "${SCRIPT}" aks,acr
  [ "${status}" -eq 0 ]
  [ "${output}" = "-target=module.aks -target=azurerm_role_assignment.aks_acr_pull -target=module.acr" ]
}

@test "spaces and repeated names are tolerated" {
  run bash "${SCRIPT}" "acr, aks ,acr"
  [ "${status}" -eq 0 ]
  [ "${output}" = "-target=module.acr -target=module.aks -target=azurerm_role_assignment.aks_acr_pull" ]
}

@test "an unknown component is rejected and the valid names are listed" {
  run bash "${SCRIPT}" aks,database
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"unknown component 'database'"* ]]
  [[ "${output}" == *"keyvault"* ]]
}

@test "anything but lowercase names and commas is rejected" {
  run bash "${SCRIPT}" 'aks;echo pwned'
  [ "${status}" -eq 2 ]
  run bash "${SCRIPT}" 'AKS'
  [ "${status}" -eq 2 ]
  run bash "${SCRIPT}" ''
  [ "${status}" -eq 2 ]
}

@test "all cannot be mixed with single components" {
  run bash "${SCRIPT}" all,aks
  [ "${status}" -eq 2 ]
}

@test "--list names every component with its Terraform addresses" {
  run bash "${SCRIPT}" --list
  [ "${status}" -eq 0 ]
  [ "${#lines[@]}" -eq 12 ]
  [[ "${output}" == *"module.aks"* ]]
}

@test "every listed address exists in the platform stack" {
  stack="${ROOT}/infra/terraform/stacks/platform"
  while read -r _ addresses; do
    for address in ${addresses}; do
      kind="${address%%.*}"
      name="${address#*.}"
      if [ "${kind}" = "module" ]; then
        grep -q "^module \"${name}\" {" "${stack}/main.tf"
      else
        grep -q "^resource \"${kind}\" \"${name}\" {" "${stack}/main.tf"
      fi
    done
  done < <(bash "${SCRIPT}" --list)
}
