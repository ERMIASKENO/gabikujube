#!/usr/bin/env bats
# scripts/ops/pause-resume.sh against a stand-in for Azure and the cluster: az,
# kubectl and sleep are stubs. az keeps the power state of one cluster and one
# PostgreSQL server in files and changes it on stop and start; kubectl answers
# with nodes, pods and a gateway; every call is recorded. What is pinned here
# is the order of the steps and that a step which did not work is noticed.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  export STUB_STATE="${BATS_TEST_TMPDIR}/state"
  export STUB_LOG="${BATS_TEST_TMPDIR}/calls.log"
  mkdir -p "${STUB_STATE}" "${BATS_TEST_TMPDIR}/bin"
  : > "${STUB_LOG}"

  cat > "${BATS_TEST_TMPDIR}/bin/az" <<'EOF'
#!/usr/bin/env bash
# STUB_AKS_STOP / STUB_AKS_START / STUB_PSQL_STOP / STUB_PSQL_START:
#   refused  the call fails          ignored  the call succeeds and nothing changes
# STUB_PSQL=none: the resource group has no PostgreSQL server
echo "az $*" >> "${STUB_LOG}"
state() { cat "${STUB_STATE}/$1" 2>/dev/null || echo "$2"; }
turn() {  # <how> <file> <new state>
  if [[ "$1" == refused ]]; then
    echo "(BadRequest) The managed cluster has the following webhooks, that might prevent stop/start cluster operations" >&2
    exit 1
  fi
  [[ "$1" == ignored ]] || echo "$3" > "${STUB_STATE}/$2"
}
case "$*" in
  "aks show "*) printf '%s\n%s\n' "$(state power Running)" "$(state provisioning Succeeded)" ;;
  "aks stop "*) turn "${STUB_AKS_STOP:-}" power Stopped ;;
  "aks start "*) turn "${STUB_AKS_START:-}" power Running ;;
  "aks get-credentials "*) ;;
  "postgres flexible-server list "*)
    [[ "${STUB_PSQL:-}" == none ]] || printf 'psql-shopsphere-dev\t%s\n' "$(state psql Ready)" ;;
  "postgres flexible-server show "*) state psql Ready ;;
  "postgres flexible-server stop "*) turn "${STUB_PSQL_STOP:-}" psql Stopped ;;
  "postgres flexible-server start "*) turn "${STUB_PSQL_START:-}" psql Ready ;;
  *) echo "az stub: unexpected call: $*" >&2; exit 2 ;;
esac
EOF

  cat > "${BATS_TEST_TMPDIR}/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
# Times: "new" lies after any start this test can make, "old" before it.
# STUB_NODES=old     the nodes have not reported since the start
# STUB_PODS=slow     a pod is pending for the first two looks
#           stuck    a pod stays pending
#           old      a pod is listed as ready since before the start
#           ended    a pod ended with an error, the others are ready
#           leftover a pod of a ReplicaSet and a pod of a job ended with an
#                    error, the others are ready
# STUB_DELETE=refused  the cluster refuses to delete a pod
#             gone     the pod is no longer one that ended with an error
# STUB_GATEWAY=none  the gateway has no address    absent  no Gateway API
echo "kubectl $*" >> "${STUB_LOG}"
new="2099-01-01T00:00:00Z" old="2000-01-01T00:00:00Z"
count() {
  local f="${STUB_STATE}/count-$1" n=0
  [[ -f "${f}" ]] && n="$(cat "${f}")"
  n=$(( n + 1 ))
  echo "${n}" > "${f}"
  echo "${n}"
}
case "$*" in
  "config view "*) ;;
  "get nodes -o jsonpath="*)
    reported="${new}"
    [[ "${STUB_NODES:-}" != old ]] || reported="${old}"
    printf 'aks-system-000000|True|%s\naks-user-000000|True|%s\n' "${new}" "${reported}" ;;
  "get nodes") echo "NAME STATUS" ;;
  "get pods -A -o jsonpath="*)
    n="$(count pods)"
    order="shop/order-7dd7db67fb-c8qnx|Running|True|${new}|ReplicaSet"
    case "${STUB_PODS:-}" in
      slow) (( n > 2 )) || order="shop/order-7dd7db67fb-c8qnx|Pending|||ReplicaSet" ;;
      stuck) order="shop/order-7dd7db67fb-c8qnx|Pending|||ReplicaSet" ;;
      old) order="shop/order-7dd7db67fb-c8qnx|Running|True|${old}|ReplicaSet" ;;
      ended) order+=$'\n'"shop/cart-old|Failed|False|${old}|" ;;
      leftover) order+=$'\n'"shop/order-7dd7db67fb-q64ss|Failed|False|${old}|ReplicaSet"$'\n'"shop/user-migrate-x2x4p|Failed|False|${old}|Job" ;;
    esac
    printf '%s\n' "kube-system/coredns-1|Running|True|${new}|ReplicaSet" "shop/inventory-migrate-85xbh|Succeeded|False|${old}|Job" "${order}" ;;
  "delete pods --namespace "*)
    case "${STUB_DELETE:-}" in
      refused) echo "Error from server (Forbidden)" >&2; exit 1 ;;
      gone) echo "No resources found" ;;
      *) echo 'pod "order-7dd7db67fb-q64ss" deleted' ;;
    esac ;;
  "get crd gateways.gateway.networking.k8s.io") [[ "${STUB_GATEWAY:-}" != absent ]] || exit 1 ;;
  "get gateways.gateway.networking.k8s.io -A -o jsonpath="*)
    if [[ "${STUB_GATEWAY:-}" == none ]]; then
      echo "istio-ingress/shop-gateway||False"
    else
      echo "istio-ingress/shop-gateway|20.1.2.3|True"
    fi ;;
  *) echo "kubectl stub: unexpected call: $*" >&2; exit 2 ;;
esac
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "${BATS_TEST_TMPDIR}/bin/sleep"
  chmod +x "${BATS_TEST_TMPDIR}"/bin/*
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

# given <cluster power> <PostgreSQL state> [cluster provisioning state]
given() {
  echo "$1" > "${STUB_STATE}/power"
  echo "$2" > "${STUB_STATE}/psql"
  echo "${3:-Succeeded}" > "${STUB_STATE}/provisioning"
}

pr() {
  run bash "${ROOT}/scripts/ops/pause-resume.sh" "$@"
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

@test "status tells running, paused and partly paused apart and changes nothing" {
  given Running Ready
  pr status --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"cluster aks-shopsphere-dev: Running (Succeeded)"* ]]
  [[ "${output}" == *"PostgreSQL psql-shopsphere-dev: Ready"* ]]
  [ "${lines[-1]}" = "running" ]

  given Stopped Stopped
  pr status --env dev
  [ "${lines[-1]}" = "paused" ]

  # Azure started the server again after 7 days
  given Stopped Ready
  pr status --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"partly-paused"* ]]
  [[ "${output}" == *"scripts/ops/pause-resume.sh pause --env dev"* ]]

  refute_call 'az aks stop'
  refute_call 'az aks start'
  refute_call 'az postgres flexible-server st'
  refute_call 'kubectl'
}

@test "pause stops the cluster first, PostgreSQL second, and checks both" {
  given Running Ready
  pr pause --env dev
  [ "${status}" -eq 0 ]
  (( $(line_of 'az aks stop --resource-group rg-shopsphere-dev --name aks-shopsphere-dev') < $(line_of 'az postgres flexible-server stop --resource-group rg-shopsphere-dev --name psql-shopsphere-dev') ))
  [[ "${output}" == *"cluster aks-shopsphere-dev is stopped"* ]]
  [[ "${output}" == *"PostgreSQL psql-shopsphere-dev is stopped"* ]]
  [[ "${output}" == *"paused: cluster aks-shopsphere-dev and 1 PostgreSQL server(s)"* ]]
  [[ "${output}" == *"scripts/ops/pause-resume.sh resume --env dev"* ]]
  refute_call 'kubectl'
}

@test "pause leaves PostgreSQL running when the cluster refuses to stop" {
  given Running Ready
  STUB_AKS_STOP=refused pr pause --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"did not stop, so PostgreSQL was left running"* ]]
  [[ "${output}" == *"names a webhook"* ]]
  refute_call 'az postgres flexible-server stop'
  [ "$(cat "${STUB_STATE}/psql")" = "Ready" ]
}

@test "pause does not take a stop for granted: a cluster that still runs is an error" {
  given Running Ready
  STUB_AKS_STOP=ignored pr pause --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is Running (Succeeded) instead of Stopped, so PostgreSQL was left running"* ]]
  refute_call 'az postgres flexible-server stop'
}

@test "pause reports a PostgreSQL server that did not stop" {
  given Running Ready
  STUB_PSQL_STOP=ignored pr pause --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"PostgreSQL psql-shopsphere-dev is not Stopped after"* ]]
  [[ "${output}" == *"the cluster is stopped, PostgreSQL is not"* ]]
  [[ "${output}" != *"paused: cluster"* ]]
}

@test "pause on a paused environment stops nothing, pause after a half pause finishes it" {
  given Stopped Stopped
  pr pause --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"cluster aks-shopsphere-dev is already stopped"* ]]
  [[ "${output}" == *"PostgreSQL psql-shopsphere-dev is already stopped"* ]]
  refute_call 'az aks stop'
  refute_call 'az postgres flexible-server stop'

  given Stopped Ready
  pr pause --env dev
  [ "${status}" -eq 0 ]
  refute_call 'az aks stop'
  grep -q '^az postgres flexible-server stop ' "${STUB_LOG}"
  [ "$(cat "${STUB_STATE}/psql")" = "Stopped" ]
}

@test "pause works for an environment without a PostgreSQL server" {
  given Running Ready
  STUB_PSQL=none pr pause --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"no PostgreSQL server in rg-shopsphere-dev"* ]]
  [[ "${output}" == *"paused: cluster aks-shopsphere-dev and 0 PostgreSQL server(s)"* ]]
}

@test "pause refuses while the cluster is busy and refuses prod without --yes" {
  given Running Ready Updating
  pr pause --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is busy (Updating). Nothing was changed"* ]]
  refute_call 'az aks stop'

  : > "${STUB_LOG}"
  given Running Ready
  pr pause --env prod
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"repeat with --yes"* ]]
  [ ! -s "${STUB_LOG}" ]
  pr pause --env prod --yes
  [ "${status}" -eq 0 ]
  grep -q '^az aks stop --resource-group rg-shopsphere-prod --name aks-shopsphere-prod$' "${STUB_LOG}"
}

@test "the subscription goes to every az call and the default of the shell is left alone" {
  given Running Ready
  pr pause --env dev --subscription 00000000-0000-0000-0000-000000000001
  [ "${status}" -eq 0 ]
  [ -z "$(grep '^az ' "${STUB_LOG}" | grep -v -- ' --subscription 00000000-0000-0000-0000-000000000001$')" ]
  grep -q '^az aks stop .* --subscription 00000000-0000-0000-0000-000000000001$' "${STUB_LOG}"
  refute_call 'az account'
  [[ "${output}" == *"scripts/ops/pause-resume.sh resume --env dev --subscription 00000000-0000-0000-0000-000000000001"* ]]
}

@test "DRY_RUN prints the stops and makes none" {
  given Running Ready
  DRY_RUN=true pr pause --env dev
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"[dry-run] az aks stop --resource-group rg-shopsphere-dev --name aks-shopsphere-dev"* ]]
  [[ "${output}" == *"[dry-run] az postgres flexible-server stop --resource-group rg-shopsphere-dev --name psql-shopsphere-dev"* ]]
  [[ "${output}" == *"dry run: nothing was changed"* ]]
  refute_call 'az aks stop'
  refute_call 'az postgres flexible-server stop'
  [ "$(cat "${STUB_STATE}/power")" = "Running" ]
}

@test "resume starts PostgreSQL first, the cluster second, then checks nodes, pods and gateway" {
  given Stopped Stopped
  pr resume --env staging
  [ "${status}" -eq 0 ]
  (( $(line_of 'az postgres flexible-server start --resource-group rg-shopsphere-staging --name psql-shopsphere-dev') < $(line_of 'az aks start --resource-group rg-shopsphere-staging --name aks-shopsphere-staging') ))
  (( $(line_of 'az aks start') < $(line_of 'az aks get-credentials --resource-group rg-shopsphere-staging --name aks-shopsphere-staging --overwrite-existing') ))
  (( $(line_of 'az aks get-credentials') < $(line_of 'kubectl get nodes') ))
  (( $(line_of 'kubectl get nodes') < $(line_of 'kubectl get pods') ))
  [[ "${output}" == *"PostgreSQL psql-shopsphere-dev is running"* ]]
  [[ "${output}" == *"all nodes are ready"* ]]
  [[ "${output}" == *"all pods are ready"* ]]
  [[ "${output}" == *"gateway istio-ingress/shop-gateway on 20.1.2.3"* ]]
  [[ "${output}" == *"resumed: PostgreSQL, cluster aks-shopsphere-staging"* ]]
}

@test "dev resume is refused even when workload checks are skipped; no CLI is called" {
  pr resume --env dev --skip-workload-check --yes
  [ "${status}" -ne 0 ]
  [[ "${output}" == *"Dev retirement freeze"* ]]
  [ ! -s "${STUB_LOG}" ]
}

@test "resume does not start the cluster when PostgreSQL does not come up" {
  given Stopped Stopped
  STUB_PSQL_START=refused pr resume --env staging
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"did not start, so the cluster was not started"* ]]
  refute_call 'az aks start'

  STUB_PSQL_START=ignored pr resume --env staging
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is not Ready after"* ]]
  refute_call 'az aks start'
}

@test "resume refuses while the cluster is still stopping" {
  given Stopped Stopped Stopping
  pr resume --env staging
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is busy (Stopping)"* ]]
  refute_call 'az aks start'
}

@test "resume waits for pods that take their time" {
  given Stopped Stopped
  STUB_PODS=slow pr resume --env staging
  [ "${status}" -eq 0 ]
  [ "$(cat "${STUB_STATE}/count-pods")" -eq 3 ]
  [[ "${output}" == *"all pods are ready"* ]]
}

@test "resume fails and names the pods that did not come back" {
  given Stopped Stopped
  STUB_PODS=stuck pr resume --env staging --timeout 30
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not ready after 30 seconds:"* ]]
  [[ "${output}" == *"shop/order-7dd7db67fb-c8qnx: Pending, not ready"* ]]
  [[ "${output}" != *"coredns"* ]]
  [[ "${output}" != *"inventory-migrate"* ]]
  [[ "${output}" == *"scripts/ops/cluster-diagnose.sh"* ]]
  [[ "${output}" != *"resumed:"* ]]
}

@test "resume does not believe a ready that dates from before the start" {
  given Stopped Stopped
  STUB_PODS=old pr resume --env staging --timeout 30
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"shop/order-7dd7db67fb-c8qnx: last reported ready at 2000-01-01T00:00:00Z, before this start"* ]]

  given Stopped Stopped
  STUB_NODES=old pr resume --env staging --timeout 30
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"not every node is ready after 30 seconds"* ]]
}

@test "resume on a running environment starts nothing and still checks it" {
  given Running Ready
  # nothing was started, so pods that have been ready for long are in order
  STUB_PODS=old STUB_NODES=old pr resume --env staging
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"cluster aks-shopsphere-staging is already running"* ]]
  refute_call 'az aks start'
  refute_call 'az postgres flexible-server start'
  grep -q '^kubectl get pods ' "${STUB_LOG}"
  [[ "${output}" == *"resumed:"* ]]
}

@test "resume mentions pods that ended with an error without failing on them" {
  given Stopped Stopped
  STUB_PODS=ended pr resume --env staging
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"1 pod(s) ended with an error"* ]]
}

@test "resume removes the dead copy of a replaced pod, and only while it is one" {
  given Stopped Stopped
  STUB_PODS=leftover pr resume --env staging
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"removed shop/order-7dd7db67fb-q64ss"* ]]
  grep -qxF -- 'kubectl delete pods --namespace shop --field-selector metadata.name=order-7dd7db67fb-q64ss,status.phase=Failed --wait=false' "${STUB_LOG}"
  # one delete: the failed job is a result, the running pods are the shop
  [ "$(grep -c '^kubectl delete' "${STUB_LOG}")" -eq 1 ]
  [[ "${output}" == *"1 pod(s) ended with an error and belong to no ReplicaSet"* ]]
  # after the pods are ready, not while they come up
  [ "$(line_of 'kubectl delete pods')" -gt "$(line_of 'kubectl get pods -A')" ]
  [[ "${output}" == *"resumed:"* ]]
}

@test "resume says so and goes on when a dead copy cannot be removed" {
  given Stopped Stopped
  STUB_PODS=leftover STUB_DELETE=refused pr resume --env staging
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"shop/order-7dd7db67fb-q64ss ended with an error, has been replaced and could not be removed"* ]]
  [[ "${output}" != *"removed shop/"* ]]
  [[ "${output}" == *"resumed:"* ]]

  # the pod changed between the look and the delete: nothing is claimed
  given Stopped Stopped
  STUB_PODS=leftover STUB_DELETE=gone pr resume --env staging
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"shop/order-7dd7db67fb-q64ss was left alone"* ]]
  [[ "${output}" != *"removed shop/"* ]]
}

@test "resume deletes nothing when no pod ended with an error" {
  given Stopped Stopped
  pr resume --env staging
  [ "${status}" -eq 0 ]
  refute_call 'kubectl delete'
}

@test "resume fails when a gateway got no address, and skips gateways where there are none" {
  given Stopped Stopped
  STUB_GATEWAY=none pr resume --env staging
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"no address was given to: istio-ingress/shop-gateway"* ]]

  : > "${STUB_LOG}"
  given Stopped Stopped
  STUB_GATEWAY=absent pr resume --env staging
  [ "${status}" -eq 0 ]
  refute_call 'kubectl get gateways'
}

@test "resume --skip-workload-check stops after the Azure side and says so" {
  given Stopped Stopped
  pr resume --env staging --skip-workload-check
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"nodes and pods were not checked"* ]]
  [[ "${output}" != *"resumed:"* ]]
  refute_call 'kubectl'
  refute_call 'az aks get-credentials'
}

@test "a command or an environment that does not exist is refused before any call" {
  pr restart --env dev
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"usage: pause-resume.sh status|pause|resume"* ]]
  pr pause --env test
  [ "${status}" -eq 1 ]
  pr pause
  [ "${status}" -eq 1 ]
  pr resume --env dev --timeout soon
  [ "${status}" -eq 1 ]
  [ ! -s "${STUB_LOG}" ]
}
