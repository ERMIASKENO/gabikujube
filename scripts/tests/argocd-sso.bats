#!/usr/bin/env bats
# scripts/bootstrap/argocd-sso.sh against stand-ins for az and kubectl. What is
# pinned here: a shell that cannot reach the cluster stops before the app
# registration in Entra ID is touched, every redirect URI is registered, and
# the client secret is issued once and never shown.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  export STUB_LOG="${BATS_TEST_TMPDIR}/calls.log"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  : > "${STUB_LOG}"

  # STUB_APP: "" = no app registration with that name yet
  cat > "${BATS_TEST_TMPDIR}/bin/az" <<'STUB'
#!/usr/bin/env bash
echo "az $*" >> "${STUB_LOG}"
case "$*" in
  "account show "*) echo "00000000-0000-0000-0000-00000000aaaa" ;;
  "ad app list "*) printf '%s\n' "${STUB_APP-11111111-1111-1111-1111-111111111111}" ;;
  "ad app create "*) echo "22222222-2222-2222-2222-222222222222" ;;
  "ad app credential reset "*) echo "s3cr3t-of-the-test" ;;
esac
exit 0
STUB
  # STUB_CONTEXT: "" = no kubeconfig. STUB_CLUSTER: ok | credentials | timeout.
  # STUB_SECRET: present | absent (the Secret argocd-sso).
  cat > "${BATS_TEST_TMPDIR}/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "kubectl $*" >> "${STUB_LOG}"
case "$*" in
  "config current-context")
    [[ -n "${STUB_CONTEXT-aks-test}" ]] || { echo "error: current-context is not set" >&2; exit 1; }
    echo "${STUB_CONTEXT-aks-test}" ;;
  "get namespaces "*)
    case "${STUB_CLUSTER:-ok}" in
      credentials) echo "error: You must be logged in to the server (the server has asked for the client to provide credentials)" >&2; exit 1 ;;
      timeout) echo "Unable to connect to the server: dial tcp 192.0.2.1:443: i/o timeout" >&2; exit 1 ;;
    esac ;;
  "get secret "*) [[ "${STUB_SECRET:-present}" == present ]] || exit 1 ;;
  *" -f -"*) cat > /dev/null ;;
esac
exit 0
STUB
  chmod +x "${BATS_TEST_TMPDIR}"/bin/*
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

sso() {
  run bash "${ROOT}/scripts/bootstrap/argocd-sso.sh" "$@"
}

# refute_call <start of a recorded call>: fails the test when such a call was made
refute_call() {
  if grep -q -- "^$1" "${STUB_LOG}"; then
    echo "unexpected call: $(grep -- "^$1" "${STUB_LOG}" | head -n 1)"
    return 1
  fi
}

@test "a shell without a kubectl context stops before Entra ID is touched" {
  STUB_CONTEXT="" sso --redirect-uri https://shop.example.com/argocd/auth/callback
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not connected to a cluster"* ]]
  [[ "${output}" == *"nothing was changed"* ]]
  refute_call 'az ad '
  refute_call 'kubectl apply'
}

@test "a cluster that asks for credentials stops before Entra ID is touched" {
  STUB_CLUSTER=credentials sso --redirect-uri https://shop.example.com/argocd/auth/callback
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"the cluster does not answer (kubectl context: aks-test)"* ]]
  [[ "${output}" == *"asked for the client to provide credentials"* ]]
  [[ "${output}" == *"nothing was changed"* ]]
  refute_call 'az ad '
}

@test "an API server that does not answer stops before Entra ID is touched" {
  STUB_CLUSTER=timeout sso
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"i/o timeout"* ]]
  [[ "${output}" == *"allow-my-address"* ]]
  refute_call 'az ad '
}

@test "an existing app registration gets every redirect URI and keeps its secret" {
  sso --redirect-uri https://shop.example.com/argocd/auth/callback --redirect-uri http://localhost:8080/argocd/auth/callback
  [ "${status}" -eq 0 ]
  grep -q -- '^az ad app update --id 11111111-1111-1111-1111-111111111111 --web-redirect-uris https://shop.example.com/argocd/auth/callback http://localhost:8080/argocd/auth/callback ' "${STUB_LOG}"
  [[ "${output}" == *"redirect URI:     https://shop.example.com/argocd/auth/callback"* ]]
  [[ "${output}" == *"redirect URI:     http://localhost:8080/argocd/auth/callback"* ]]
  [[ "${output}" == *"already exists"* ]]
  refute_call 'az ad app create'
  refute_call 'az ad app credential reset'
}

@test "a missing Secret gets a new client secret that is never shown" {
  STUB_SECRET=absent sso
  [ "${status}" -eq 0 ]
  grep -q -- '^az ad app credential reset --id 11111111-1111-1111-1111-111111111111 ' "${STUB_LOG}"
  grep -q -- '^kubectl apply -f -' "${STUB_LOG}"
  grep -q -- '^kubectl rollout restart deployment/argocd-server -n argocd' "${STUB_LOG}"
  [[ "${output}" != *"s3cr3t-of-the-test"* ]]
}

@test "--rotate issues a new client secret although the Secret exists" {
  sso --rotate
  [ "${status}" -eq 0 ]
  grep -q -- '^az ad app credential reset ' "${STUB_LOG}"
}

@test "the first run creates the app registration" {
  STUB_APP="" STUB_SECRET=absent sso --redirect-uri https://shop.example.com/argocd/auth/callback
  [ "${status}" -eq 0 ]
  grep -q -- '^az ad app create --display-name argocd-shopsphere-dev ' "${STUB_LOG}"
  [[ "${output}" == *"client ID: 22222222-2222-2222-2222-222222222222"* ]]
}

@test "a redirect URI over plain http is refused unless it is localhost" {
  sso --redirect-uri http://shop.example.com/argocd/auth/callback
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"expected https://"* ]]
  refute_call 'az '
}
