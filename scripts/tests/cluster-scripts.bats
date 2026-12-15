#!/usr/bin/env bats
# scripts/bootstrap/bootstrap-cluster.sh, scripts/ops/cluster-diagnose.sh and
# scripts/ops/refresh-secrets.sh against a stand-in for the cluster: kubectl, az, helm and sleep are stubs
# that answer from scripts/tests/fixtures/cluster and record every call. What
# is pinned here is what cannot be tried out without a cluster in trouble: the
# repair of an interrupted teardown and the reading of the cluster's state.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  export STUB_FIXTURES="${BATS_TEST_DIRNAME}/fixtures/cluster"
  export STUB_STATE="${BATS_TEST_TMPDIR}/state"
  export STUB_LOG="${BATS_TEST_TMPDIR}/calls.log"
  STUB_MESH_REVISION="$(grep -o 'asm-[0-9][0-9]*-[0-9][0-9]*' "${ROOT}/gitops/cluster-config/base/namespaces.yaml" | head -n 1)"
  export STUB_MESH_REVISION
  mkdir -p "${STUB_STATE}" "${BATS_TEST_TMPDIR}/bin"
  : > "${STUB_LOG}"

  cat > "${BATS_TEST_TMPDIR}/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "${STUB_LOG}"
fx="${STUB_FIXTURES}"
torn() { [[ "${STUB_SCENARIO:-clean}" == torn ]]; }
count() {
  local f="${STUB_STATE}/count-$1" n=0
  [[ -f "${f}" ]] && n="$(cat "${f}")"
  n=$(( n + 1 ))
  echo "${n}" > "${f}"
  echo "${n}"
}
case "$*" in
  "config current-context") echo aks-test ;;
  "get namespace istio-system") exit 1 ;;
  "get applications.argoproj.io,applicationsets.argoproj.io -n argocd -o json")
    if torn; then cat "${fx}/apps-torn.json"; else cat "${fx}/apps-healthy.json"; fi ;;
  "get applications.argoproj.io -n argocd -o json")
    n="$(count apps)"
    if torn && { [[ "${STUB_APPS:-}" == always-torn ]] || (( n <= ${STUB_TORN_CALLS:-2} )); }; then
      cat "${fx}/apps-torn.json"
    else
      cat "${fx}/apps-healthy.json"
    fi ;;
  "get applications.argoproj.io root -n argocd -o jsonpath="*) ;;
  "get namespaces -o json")
    if torn; then cat "${fx}/namespaces.json"; else echo '{"items":[]}'; fi ;;
  "wait --for=delete namespace/shop"*)
    # still there on the first wait, gone on the second
    (( $(count nswait) > 1 )) || exit 1 ;;
  "get namespace shop -o json") jq '.items[] | select(.metadata.name == "shop")' "${fx}/namespaces.json" ;;
  "get jobs.batch -n shop -o json") cat "${fx}/jobs.json" ;;
  "get pods -n shop -o json") echo '{"items":[]}' ;;
  "get pods -A -o json") cat "${fx}/pods.json" ;;
  "get rollouts.argoproj.io -n shop -o json") cat "${fx}/rollouts.json" ;;
  "get externalsecrets.external-secrets.io -A -o json"|"get externalsecrets.external-secrets.io -n shop -o json")
    # none: External Secrets is not installed; unreachable: no cluster answers;
    # stuck: a refresh never happens; ready: every secret is in order.
    # Otherwise a refresh follows the request.
    if [[ "${STUB_ES:-}" == none ]]; then
      echo "error: the server doesn't have a resource type \"externalsecrets\"" >&2
      exit 1
    fi
    if [[ "${STUB_ES:-}" == unreachable ]]; then
      echo "The connection to the server localhost:8080 was refused - did you specify the right host or port?" >&2
      exit 1
    fi
    es="$(cat "${fx}/externalsecrets.json")"
    if [[ "${STUB_ES:-}" == ready ]]; then
      es="$(jq '.items[].status.conditions[0].status = "True"' <<<"${es}")"
    fi
    if [[ -f "${STUB_STATE}/refresh-requested" && "${STUB_ES:-}" != stuck ]]; then
      es="$(jq '.items[].status.refreshTime = "2026-12-06T16:00:00Z"' <<<"${es}")"
    fi
    printf '%s\n' "${es}" ;;
  "annotate externalsecrets.external-secrets.io "*) : > "${STUB_STATE}/refresh-requested" ;;
  "get gateways.gateway.networking.k8s.io -A -o json") cat "${fx}/gateways.json" ;;
  "get gateways.gateway.networking.k8s.io shop-gateway"*) printf '20.1.2.3' ;;
  "get validatingpolicies"*) echo "error: the server doesn't have a resource type" >&2; exit 1 ;;
  "patch applications.argoproj.io "*) printf '%s' "${!#}" > "${STUB_STATE}/patch-$3.json" ;;
  "create namespace "*) echo "apiVersion: v1" ;;
  "apply -f -") cat > /dev/null ;;
  "logs "*"--previous"*)
    [[ "$*" != *job-bad* ]] || exit 1
    echo "previous log of $3 $4 $6" ;;
  "logs "*) echo "current log of $3 $4 $6" ;;
esac
exit 0
EOF
  cat > "${BATS_TEST_TMPDIR}/bin/az" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *serviceMeshProfile.mode*) echo Istio ;;
  *serviceMeshProfile.istio.revisions*) echo "${STUB_MESH_REVISION}" ;;
esac
exit 0
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "${BATS_TEST_TMPDIR}/bin/helm"
  printf '#!/usr/bin/env bash\nexit 0\n' > "${BATS_TEST_TMPDIR}/bin/sleep"
  chmod +x "${BATS_TEST_TMPDIR}"/bin/*
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

bootstrap() {
  # Exercise a supported target with synthetic desired state, not live release pins.
  local fixture="${BATS_TEST_TMPDIR}/repo"
  mkdir -p "$fixture/scripts" "$fixture/gitops/envs/staging/apps"
  cp -R "$ROOT/scripts/bootstrap" "$ROOT/scripts/lib" "$ROOT/scripts/ops" "$fixture/scripts/"
  ln -s "$ROOT/gitops/cluster-config" "$fixture/gitops/cluster-config"
  ln -s "$ROOT/gitops/bootstrap" "$fixture/gitops/bootstrap"
  printf 'image:\n  digest: "sha256:%064d"\n' 1 > "$fixture/gitops/envs/staging/apps/fixture.yaml"
  run bash "$fixture/scripts/bootstrap/bootstrap-cluster.sh" --env staging --subscription fixture \
    --resource-group rg-fixture-staging --cluster aks-fixture-staging
  echo "${output}"
  echo "--- calls"
  cat "${STUB_LOG}"
}

line_of() { grep -n -m 1 -F -- "$1" "${STUB_LOG}" | cut -d: -f1; }

# fails when a call that starts with the given words was made
refute_call() {
  if grep -q -- "^$1" "${STUB_LOG}"; then
    echo "unexpected call: $1"
    return 1
  fi
}

@test "bootstrap on a cluster in order repairs nothing and deletes nothing" {
  bootstrap
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"jq: error"* ]]
  refute_call 'patch '
  refute_call 'delete '
  grep -q -F "apply -f ${BATS_TEST_TMPDIR}/repo/gitops/bootstrap/root-staging.yaml" "${STUB_LOG}"
  [[ "${output}" == *"applications healthy: 2/2"* ]]
  [[ "${output}" == *"the shop answers on https://20.1.2.3/"* ]]
}

@test "bootstrap ends an interrupted teardown before it creates anything" {
  STUB_SCENARIO=torn bootstrap
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"jq: error"* ]]
  [[ "${output}" == *"half-deleted and holding up the rollout: applications.argoproj.io/cluster-config applicationsets.argoproj.io/shop-apps"* ]]
  grep -q -F -x 'patch applications.argoproj.io/cluster-config -n argocd --type merge -p {"metadata":{"finalizers":null}}' "${STUB_LOG}"
  grep -q -F -x 'patch applicationsets.argoproj.io/shop-apps -n argocd --type merge -p {"metadata":{"finalizers":null}}' "${STUB_LOG}"
  (( $(line_of 'patch applications.argoproj.io/cluster-config') < $(line_of 'create namespace argocd') ))
}

@test "bootstrap frees a namespace that only a left-behind sync hook keeps" {
  STUB_SCENARIO=torn bootstrap
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"NamespaceContentRemaining: Some resources are remaining"* ]]
  grep -q -F -x 'patch jobs.batch inventory-migrate -n shop --type merge -p {"metadata":{"finalizers":null}}' "${STUB_LOG}"
  # finalizers of other owners are not touched
  refute_call 'patch jobs.batch other'
  refute_call 'patch jobs.batch plain'
  grep -q -F 'get pods -n shop -o json' "${STUB_LOG}"
}

@test "bootstrap restarts the root app without its finalizer after a repair" {
  STUB_SCENARIO=torn bootstrap
  [ "${status}" -eq 0 ]
  [ "$(cat "${STUB_STATE}/patch-root.json")" = '{"metadata":{"finalizers":null}}' ]
  (( $(line_of 'patch applications.argoproj.io root') < $(line_of 'delete applications.argoproj.io root -n argocd') ))
  (( $(line_of 'delete applications.argoproj.io root -n argocd') < $(line_of "apply -f ${BATS_TEST_TMPDIR}/repo/gitops/bootstrap/root-staging.yaml") ))
}

@test "bootstrap starts failed syncs again with the application's own options" {
  STUB_SCENARIO=torn bootstrap
  [ "${status}" -eq 0 ]
  jq -e '.operation.sync.prune == true
         and .operation.sync.syncOptions == ["CreateNamespace=true", "ServerSideApply=true"]
         and .operation.retry.limit == 3
         and .operation.initiatedBy.username == "bootstrap-cluster.sh"' "${STUB_STATE}/patch-kps.json"
  # not an application with a sync under way, not one that is being deleted
  [ ! -e "${STUB_STATE}/patch-busy.json" ]
  [ ! -e "${STUB_STATE}/patch-cluster-config.json" ]
}

@test "bootstrap names the resources that hold an application up, unhealthy first" {
  STUB_SCENARIO=torn bootstrap
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"  cluster-config: OutOfSync/Progressing | being deleted | one or more tasks failed"* ]]
  [[ "${output}" == *"      Gateway/shop-gateway: Synced/Progressing waiting for address
      Certificate/c: OutOfSync/Degraded
      Namespace/shop: OutOfSync/-"* ]]
  [[ "${output}" == *"cluster aks-fixture-staging is fully reconciled from Git"* ]]
}

@test "bootstrap shows the diagnosis and stops when the time is up" {
  STUB_SCENARIO=torn STUB_APPS=always-torn TIMEOUT_MIN=0 bootstrap
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"=== pods that are not running or not ready"* ]]
  [[ "${output}" == *"timed out waiting for applications"* ]]
}

diagnose() {
  STUB_SCENARIO=torn STUB_APPS=always-torn run bash "${ROOT}/scripts/ops/cluster-diagnose.sh" "$@"
  echo "${output}"
}

@test "diagnose runs through although one read fails" {
  diagnose
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"jq: error"* ]]
  [[ "${output}" == *"the server doesn't have a resource type"* ]]
  [[ "${output}" == *"=== latest warning events"* ]]
}

@test "diagnose explains applications that are not synced and healthy" {
  diagnose
  [[ "${output}" == *'cluster-config: OutOfSync/Progressing
  last sync (Failed): one or more tasks failed, reason: "x" denied
  OrphanedResourceWarning: Application has 2 orphaned resources
  Gateway/shop-gateway in istio-ingress: Synced/Progressing waiting for address
  Certificate/c: OutOfSync/Degraded
  Namespace/shop: OutOfSync/-
  failed in the last sync: Telemetry/mesh-default: denied the request
  failed in the last sync: Job/hook: backoff'* ]]
  [[ "${output}" == *"kps: Synced/Degraded"* ]]
  [[ "${output}" != *"busy: "* ]]
}

@test "diagnose says what keeps a namespace from being deleted" {
  diagnose
  [[ "${output}" == *"shop
    NamespaceContentRemaining: Some resources are remaining: jobs.batch has 1 resource instances, pods. has 2 resource instances
    NamespaceFinalizersRemaining: Some content in the namespace has finalizers remaining: argocd.argoproj.io/hook-finalizer in 1 resource instances"* ]]
}

@test "diagnose gives the reason for every pod that is not running or not ready" {
  diagnose
  [[ "${output}" == *"shop/pending-1: Pending
    not scheduled: 0/4 nodes are available: 2 Insufficient cpu"* ]]
  [[ "${output}" == *"shop/crash-1: Running
    app: CrashLoopBackOff, 7 restarts - back-off 5m0s restarting failed container (last exit: OOMKilled, code 137)"* ]]
  [[ "${output}" == *'monitoring/grafana-1: Pending (being deleted)
    grafana: CreateContainerConfigError - secret "grafana-admin" not found'* ]]
  [[ "${output}" == *"shop/job-bad: Failed DeadlineExceeded
    m: Error"* ]]
  [[ "${output}" == *"shop/notready: Running
    app: running, not ready"* ]]
  [[ "${output}" != *"shop/ok-1"* ]]
  [[ "${output}" != *"shop/job-ok"* ]]
}

@test "diagnose prints the log of containers that crash, the previous run first" {
  diagnose --logs 5
  [[ "${output}" == *"--- shop/crash-1 [app]
previous log of shop crash-1 app"* ]]
  [[ "${output}" == *"--- shop/job-bad [m]
current log of shop job-bad m"* ]]
  [[ "${output}" != *"[istio-proxy]"* ]]
  [[ "${output}" != *"[init]"* ]]
  grep -q -F -x 'logs -n shop crash-1 -c app --previous --tail=5' "${STUB_LOG}"
}

@test "diagnose reports rollouts, Key Vault secrets and the gateway" {
  diagnose
  [[ "${output}" == *"  cart: Degraded ProgressDeadlineExceeded"* ]]
  [[ "${output}" == *"shop/cart-secrets: SecretSyncedError: Secret does not exist"* ]]
  [[ "${output}" != *"shop/user-secrets"* ]]
  [[ "${output}" == *"  istio-ingress/shop-gateway
    Accepted=True Accepted: accepted
    Programmed=False AddressNotAssigned: waiting for the load balancer
    listener https: 3 routes attached, ResolvedRefs=False InvalidCertificateRef: secret not found"* ]]
}

@test "diagnose rejects a log length that is not a number" {
  run bash "${ROOT}/scripts/ops/cluster-diagnose.sh" --logs many
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"--logs takes a number"* ]]
}

@test "bootstrap refreshes the secrets first and has Argo CD look at Git afterwards" {
  bootstrap
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"jq: error"* ]]
  grep -q -x 'annotate externalsecrets.external-secrets.io cart-secrets -n shop force-sync=[0-9]* --overwrite' "${STUB_LOG}"
  grep -q -x 'annotate externalsecrets.external-secrets.io user-secrets -n shop force-sync=[0-9]* --overwrite' "${STUB_LOG}"
  (( $(line_of 'annotate externalsecrets.external-secrets.io') < $(line_of "apply -f ${BATS_TEST_TMPDIR}/repo/gitops/bootstrap/root-staging.yaml") ))
  (( $(line_of "apply -f ${BATS_TEST_TMPDIR}/repo/gitops/bootstrap/root-staging.yaml") < $(line_of 'annotate applications.argoproj.io --all -n argocd argocd.argoproj.io/refresh=normal --overwrite') ))
  # a secret that is not in order is reported and does not stop the hand-over
  [[ "${output}" == *"shop/cart-secrets is not ready: SecretSyncedError Secret does not exist"* ]]
  [[ "${output}" == *"cluster aks-fixture-staging is fully reconciled from Git"* ]]
}

@test "bootstrap gives a sync that gave up one more go when the rollout stands still" {
  # torn for the first four reads: the start, the first round of the wait,
  # the diagnosis and the restart that follows it
  STUB_SCENARIO=torn STUB_TORN_CALLS=4 STALL_MIN=0 bootstrap
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"nothing has moved for 0 minutes"* ]]
  [ "$(grep -c '^patch applications.argoproj.io kps ' "${STUB_LOG}")" -eq 2 ]
  [[ "${output}" == *"cluster aks-fixture-staging is fully reconciled from Git"* ]]
}

refresh() {
  run bash "${ROOT}/scripts/ops/refresh-secrets.sh" "$@"
  echo "${output}"
  echo "--- calls"
  cat "${STUB_LOG}"
}

@test "refresh-secrets asks for every secret and is content when all are in order" {
  STUB_ES=ready refresh
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"jq: error"* ]]
  [[ "${output}" == *"asked External Secrets to read 2 secrets from Key Vault again"* ]]
  [[ "${output}" == *"all secrets are refreshed from Key Vault"* ]]
  grep -q -x 'annotate externalsecrets.external-secrets.io cart-secrets -n shop force-sync=[0-9]* --overwrite' "${STUB_LOG}"
  grep -q -x 'annotate externalsecrets.external-secrets.io user-secrets -n shop force-sync=[0-9]* --overwrite' "${STUB_LOG}"
}

@test "refresh-secrets names a secret that is not ready after the refresh" {
  refresh
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"shop/cart-secrets is not ready: SecretSyncedError Secret does not exist"* ]]
  [[ "${output}" != *"shop/user-secrets is not ready"* ]]
  [[ "${output}" != *"not refreshed within"* ]]
}

@test "refresh-secrets names the secrets that were not refreshed in time" {
  STUB_ES=stuck refresh --timeout 10
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not refreshed within 10 seconds: shop/cart-secrets shop/user-secrets"* ]]
}

@test "refresh-secrets has nothing to do where External Secrets is not installed" {
  STUB_ES=none refresh
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"nothing to refresh"* ]]
  refute_call 'annotate '
}

@test "refresh-secrets fails when no cluster answers instead of finding nothing to refresh" {
  STUB_ES=unreachable refresh
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"cannot read the ExternalSecrets of the cluster (kubectl context: aks-test)"* ]]
  [[ "${output}" == *"The connection to the server localhost:8080 was refused"* ]]
  [[ "${output}" == *"nothing was refreshed"* ]]
  [[ "${output}" != *"nothing to refresh"* ]]
  refute_call 'annotate '
}

@test "refresh-secrets has nothing to do on a cluster that has no ExternalSecret yet" {
  STUB_FIXTURES="${BATS_TEST_TMPDIR}/empty"
  mkdir -p "${STUB_FIXTURES}"
  echo '{"items":[]}' > "${STUB_FIXTURES}/externalsecrets.json"
  refresh
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no ExternalSecrets here yet: nothing to refresh"* ]]
  refute_call 'annotate '
}

@test "refresh-secrets keeps to one namespace when asked" {
  STUB_ES=ready refresh --namespace shop
  [ "${status}" -eq 0 ]
  grep -q -F -x 'get externalsecrets.external-secrets.io -n shop -o json' "${STUB_LOG}"
  refute_call 'get externalsecrets.external-secrets.io -A'
}

@test "refresh-secrets rejects a timeout that is not a number" {
  refresh --timeout soon
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"--timeout takes a number of seconds"* ]]
}
