#!/usr/bin/env bats
# scripts/ops/aks-ops.sh api-access and allow-my-address against stand-ins for
# az and curl. What is pinned here: a cluster that admits every address is left
# alone, an address inside a listed range is recognised, and an address is
# added to the list in force, never in place of it.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  export STUB_LOG="${BATS_TEST_TMPDIR}/calls.log"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  : > "${STUB_LOG}"

  # STUB_RANGES: what the cluster admits, as az prints the joined list
  cat > "${BATS_TEST_TMPDIR}/bin/az" <<'EOF'
#!/usr/bin/env bash
echo "az $*" >> "${STUB_LOG}"
case "$*" in
  "aks show "*authorizedIpRanges*) printf '%s\n' "${STUB_RANGES:-}" ;;
  "aks update "*) [[ "${STUB_UPDATE:-ok}" == ok ]] || { echo "(OperationNotAllowed) the cluster is stopped" >&2; exit 1; } ;;
esac
exit 0
EOF
  # STUB_ADDRESS: the address the shell is seen with; "down" = no answer
  cat > "${BATS_TEST_TMPDIR}/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "${STUB_LOG}"
[[ "${STUB_ADDRESS:-198.51.100.7}" != down ]] || exit 28
printf '%s' "${STUB_ADDRESS:-198.51.100.7}"
EOF
  chmod +x "${BATS_TEST_TMPDIR}"/bin/*
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

ops() {
  run bash "${ROOT}/scripts/ops/aks-ops.sh" "$@" --env staging
}

# refute_call <start of a recorded call>: fails the test when such a call was made
refute_call() {
  if grep -q -- "^$1" "${STUB_LOG}"; then
    echo "unexpected call: $(grep -- "^$1" "${STUB_LOG}" | head -n 1)"
    return 1
  fi
}

@test "api-access says so when the cluster admits every address" {
  STUB_RANGES="" ops api-access
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"accepts connections from any address"* ]]
  refute_call 'curl '
}

@test "api-access lists the addresses and recognises a shell that is admitted" {
  STUB_RANGES="203.0.113.7/32,192.0.2.10/32" STUB_ADDRESS=192.0.2.10 ops api-access
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"203.0.113.7/32"* ]]
  [[ "${output}" == *"192.0.2.10/32"* ]]
  [[ "${output}" == *"this shell (192.0.2.10) is admitted"* ]]
}

@test "api-access recognises an address inside a listed range" {
  STUB_RANGES="203.0.113.0/24" STUB_ADDRESS=203.0.113.200 ops api-access
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"this shell (203.0.113.200) is admitted"* ]]
}

@test "api-access warns about a shell that is not admitted and changes nothing" {
  STUB_RANGES="203.0.113.0/24" STUB_ADDRESS=203.0.114.1 ops api-access
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"this shell (203.0.114.1) is not admitted"* ]]
  refute_call 'az aks update'
}

@test "allow-my-address adds the address to the list in force" {
  STUB_RANGES="203.0.113.7/32,192.0.2.10/32" STUB_ADDRESS=198.51.100.7 ops allow-my-address
  [ "${status}" -eq 0 ]
  grep -q -- '^az aks update --resource-group rg-shopsphere-staging --name aks-shopsphere-staging --api-server-authorized-ip-ranges 203.0.113.7/32,192.0.2.10/32,198.51.100.7/32 ' "${STUB_LOG}"
  [[ "${output}" == *"in force within two minutes"* ]]
}

@test "allow-my-address leaves a cluster alone that admits every address" {
  STUB_RANGES="" ops allow-my-address
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"nothing to add"* ]]
  refute_call 'az aks update'
}

@test "allow-my-address does nothing for an address that is already admitted" {
  STUB_RANGES="203.0.113.7/32,198.51.100.0/24" STUB_ADDRESS=198.51.100.7 ops allow-my-address
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"already admitted"* ]]
  refute_call 'az aks update'
}

@test "allow-my-address takes the address from --address without looking it up" {
  STUB_RANGES="203.0.113.7/32" STUB_ADDRESS=down ops allow-my-address --address 198.51.100.9
  [ "${status}" -eq 0 ]
  grep -q -- '--api-server-authorized-ip-ranges 203.0.113.7/32,198.51.100.9/32 ' "${STUB_LOG}"
  refute_call 'curl '
}

@test "allow-my-address stops when the address cannot be looked up" {
  STUB_RANGES="203.0.113.7/32" STUB_ADDRESS=down ops allow-my-address
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"name it with --address"* ]]
  refute_call 'az aks update'
}

@test "allow-my-address rejects what is not an IPv4 address" {
  STUB_RANGES="203.0.113.7/32" ops allow-my-address --address 2001:db8::1
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"not an IPv4 address"* ]]
  refute_call 'az aks update'
}

@test "allow-my-address fails when Azure refuses the change" {
  STUB_RANGES="203.0.113.7/32" STUB_UPDATE=refused ops allow-my-address
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"cluster is stopped"* ]]
  [[ "${output}" != *"in force within two minutes"* ]]
}

@test "allow-my-address only prints the change with DRY_RUN" {
  DRY_RUN=true STUB_RANGES="203.0.113.7/32" ops allow-my-address
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"[dry-run] az aks update"* ]]
  refute_call 'az aks update'
}
