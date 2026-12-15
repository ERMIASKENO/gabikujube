#!/usr/bin/env bash
# Pauses an environment to save cost and brings it back: the cluster and the
# PostgreSQL servers of its resource group, in the right order, with a check
# after every step.
#
# Usage: pause-resume.sh <command> --env dev [--subscription ID] [--project shopsphere]
#                        [--resource-group RG] [--cluster NAME] [--timeout 900]
#                        [--skip-workload-check] [--yes]
#
#   status   what runs and what is stopped. Changes nothing; prints running,
#            paused or partly-paused on stdout
#   pause    stop the cluster, then PostgreSQL
#   resume   start PostgreSQL, then the cluster, fetch a kubeconfig and wait
#            until every node and every pod is ready and the gateways have
#            their address; then remove the dead copies of pods that a stop
#            and a start leave behind
#
# In the evening and the next morning, for an environment in another
# subscription than the default of az:
#   bash scripts/ops/pause-resume.sh pause  --env dev --subscription <id>
#   bash scripts/ops/pause-resume.sh resume --env dev --subscription <id>
#
# The order matters. Pause: the cluster first, so no service is cut off from
# its database while it still takes requests; if the cluster does not stop,
# PostgreSQL is left running. Resume: PostgreSQL first, so the services find
# their database when their pods start; if PostgreSQL does not come up, the
# cluster is not started.
#
# Both commands can be repeated: what is already stopped or running is left
# alone, so a run that broke off halfway is finished by running it again.
# The exit code is 0 only when every check passed.
#
#   --timeout              seconds that resume waits for nodes and for pods (default 900)
#   --skip-workload-check  resume stops after the Azure side: no kubeconfig, no kubectl
#   --yes                  needed to pause prod
#   DRY_RUN=true           prints the stop and start commands instead of running them
#
# What a pause does not cover: everything else in the resource group keeps its
# price (Azure Managed Redis cannot be stopped; the registry, Service Bus, the
# NAT gateway, public addresses, disks and logs stay). Azure starts a stopped
# PostgreSQL server again by itself after 7 days; `status` shows it, `pause`
# stops it again. Leave 15 to 30 minutes between a pause and a resume: Azure
# needs that long to finish stopping a cluster. A stopped cluster keeps its
# state for 12 months.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"

USAGE="usage: pause-resume.sh status|pause|resume --env dev|staging|prod [--subscription ID] [--timeout SECONDS] [--skip-workload-check] [--yes]"

COMMAND="${1:-}"
if [[ $# -gt 0 ]]; then
  shift
fi

ENV_NAME="" PROJECT="shopsphere" RG="" CLUSTER="" SUBSCRIPTION="" TIMEOUT=900
ASSUME_YES=false CHECK_WORKLOADS=true
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env) ENV_NAME="${2:-}"; shift ;;
    --project) PROJECT="${2:-}"; shift ;;
    --resource-group) RG="${2:-}"; shift ;;
    --cluster) CLUSTER="${2:-}"; shift ;;
    --subscription) SUBSCRIPTION="${2:-}"; shift ;;
    --timeout) TIMEOUT="${2:-}"; shift ;;
    --skip-workload-check) CHECK_WORKLOADS=false ;;
    --yes) ASSUME_YES=true ;;
    *) die "unknown argument $1 (${USAGE})" ;;
  esac
  shift
done

if [[ -n "${ENV_NAME}" ]]; then
  [[ "${ENV_NAME}" =~ ^(dev|staging|prod)$ ]] || die "--env must be dev, staging or prod"
  RG="${RG:-rg-${PROJECT}-${ENV_NAME}}"
  CLUSTER="${CLUSTER:-aks-${PROJECT}-${ENV_NAME}}"
fi
[[ "${COMMAND}" =~ ^(status|pause|resume)$ && -n "${RG}" && -n "${CLUSTER}" ]] || die "${USAGE}"
[[ "${TIMEOUT}" =~ ^[0-9]+$ ]] || die "--timeout takes a number of seconds"
if [[ $COMMAND == resume ]]; then
  bash "${ROOT}/scripts/ops/require-writable-env.sh" "$ENV_NAME" "$RG" "$CLUSTER"
fi
require_cmd az

# Passed to every az call instead of "az account set": the default subscription
# of the shell stays what it was.
sub=()
if [[ -n "${SUBSCRIPTION}" ]]; then
  sub=(--subscription "${SUBSCRIPTION}")
fi
az_() { az "$@" "${sub[@]}"; }

# the az calls that change something: printed instead of run when DRY_RUN=true
change() {
  if is_dry_run; then
    log_info "[dry-run] az $* ${sub[*]}"
  else
    az_ "$@"
  fi
}

POLL=15            # seconds between two looks at a state
STATE_TIMEOUT=900  # seconds a cluster or a server gets to reach the state asked for
SELF="scripts/ops/pause-resume.sh"
# how to call this script again for the same environment, for the messages
if [[ -n "${ENV_NAME}" ]]; then
  TARGET="--env ${ENV_NAME}"
else
  TARGET="--resource-group ${RG} --cluster ${CLUSTER}"
fi
TARGET+="${SUBSCRIPTION:+ --subscription ${SUBSCRIPTION}}"

# ---- Azure side -------------------------------------------------------------

CLUSTER_POWER="" CLUSTER_PROVISIONING=""
read_cluster() {
  local out
  out="$(az_ aks show --resource-group "${RG}" --name "${CLUSTER}" \
    --query '[powerState.code, provisioningState]' -o tsv)" ||
    die "cannot read cluster ${CLUSTER} in ${RG}. Signed in (az login)? The right subscription (--subscription ID)?"
  # one value per line or both on one line, depending on the az version
  read -r -d '' CLUSTER_POWER CLUSTER_PROVISIONING <<<"${out}" || true
  [[ -n "${CLUSTER_POWER}" && -n "${CLUSTER_PROVISIONING}" ]] ||
    die "cluster ${CLUSTER} reports no power state (az answered: ${out:-nothing})"
}

# lines of "<name><tab><state>", one per PostgreSQL server of the resource group
list_servers() {
  az_ postgres flexible-server list --resource-group "${RG}" --query '[].[name, state]' -o tsv
}

server_state() {
  az_ postgres flexible-server show --resource-group "${RG}" --name "$1" --query state -o tsv
}

cluster_is() {
  read_cluster
  [[ "${CLUSTER_POWER}" == "$1" && "${CLUSTER_PROVISIONING}" == "Succeeded" ]]
}

server_is() {
  [[ "$(server_state "$1")" == "$2" ]]
}

# wait_until <seconds> <command...>: repeats the command until it succeeds
wait_until() {
  local limit="$1" waited=0
  shift
  until "$@"; do
    (( waited < limit )) || return 1
    sleep "${POLL}"
    waited=$(( waited + POLL ))
  done
}

# An operation that is under way must end first: Azure refuses a second one.
cluster_must_be_idle() {
  case "${CLUSTER_PROVISIONING}" in
    Succeeded|Failed|Canceled) ;;
    *) die "cluster ${CLUSTER} is busy (${CLUSTER_PROVISIONING}). Nothing was changed; try again when '${SELF} status ${TARGET}' shows Succeeded" ;;
  esac
}

SERVERS=""
read_servers() {
  SERVERS="$(list_servers)" ||
    die "cannot list the PostgreSQL servers of ${RG}. Nothing was changed"
}

# ---- status -----------------------------------------------------------------

show_status() {
  local name state running=0 stopped=0 other=0
  read_cluster
  read_servers
  log_info "cluster ${CLUSTER}: ${CLUSTER_POWER} (${CLUSTER_PROVISIONING})"
  case "${CLUSTER_POWER}/${CLUSTER_PROVISIONING}" in
    Running/Succeeded) running=1 ;;
    Stopped/Succeeded) stopped=1 ;;
    *) other=1 ;;
  esac
  while IFS=$'\t' read -r name state; do
    [[ -n "${name}" ]] || continue
    log_info "PostgreSQL ${name}: ${state}"
    case "${state}" in
      Ready) running=$(( running + 1 )) ;;
      Stopped) stopped=$(( stopped + 1 )) ;;
      *) other=$(( other + 1 )) ;;
    esac
  done <<<"${SERVERS}"
  if (( other == 0 && stopped == 0 )); then
    echo running
  elif (( other == 0 && running == 0 )); then
    echo paused
  else
    echo partly-paused
    log_warn "finish with '${SELF} pause ${TARGET}' or '${SELF} resume ${TARGET}'"
  fi
}

# ---- pause ------------------------------------------------------------------

pause() {
  local name state failed=0 count=0
  if [[ "${ENV_NAME}" == "prod" && "${ASSUME_YES}" != "true" ]]; then
    die "pause takes prod down until it is resumed; repeat with --yes"
  fi
  read_cluster
  read_servers

  if [[ "${CLUSTER_POWER}" == "Stopped" && "${CLUSTER_PROVISIONING}" == "Succeeded" ]]; then
    log_info "cluster ${CLUSTER} is already stopped"
  else
    if [[ "${CLUSTER_PROVISIONING}" == "Stopping" ]]; then
      log_info "cluster ${CLUSTER} is already stopping"
    else
      cluster_must_be_idle
      log_warn "stopping cluster ${CLUSTER}: the workloads go down until the resume"
      change aks stop --resource-group "${RG}" --name "${CLUSTER}" ||
        die "cluster ${CLUSTER} did not stop, so PostgreSQL was left running. '${SELF} status ${TARGET}' shows where it stands. When the answer of Azure above names a webhook, that webhook stands in the way of the stop: see 'did not stop' in docs/RUNBOOK.md"
    fi
    if ! is_dry_run; then
      wait_until "${STATE_TIMEOUT}" cluster_is Stopped ||
        die "cluster ${CLUSTER} is ${CLUSTER_POWER} (${CLUSTER_PROVISIONING}) instead of Stopped, so PostgreSQL was left running"
      log_info "cluster ${CLUSTER} is stopped"
    fi
  fi

  while IFS=$'\t' read -r name state; do
    [[ -n "${name}" ]] || continue
    count=$(( count + 1 ))
    case "${state}" in
      Stopped)
        log_info "PostgreSQL ${name} is already stopped"
        continue ;;
      Stopping) log_info "PostgreSQL ${name} is already stopping" ;;
      Ready)
        log_info "stopping PostgreSQL ${name}"
        if ! change postgres flexible-server stop --resource-group "${RG}" --name "${name}" </dev/null; then
          log_error "PostgreSQL ${name} did not stop"
          failed=1
          continue
        fi ;;
      *)
        log_error "PostgreSQL ${name} is busy (${state}): not stopped"
        failed=1
        continue ;;
    esac
    is_dry_run && continue
    if wait_until "${STATE_TIMEOUT}" server_is "${name}" Stopped </dev/null; then
      log_info "PostgreSQL ${name} is stopped"
    else
      log_error "PostgreSQL ${name} is not Stopped after ${STATE_TIMEOUT} seconds"
      failed=1
    fi
  done <<<"${SERVERS}"
  (( count > 0 )) || log_info "no PostgreSQL server in ${RG}: nothing more to stop"

  if is_dry_run; then
    log_info "dry run: nothing was changed"
    return 0
  fi
  if (( failed )); then
    die "the cluster is stopped, PostgreSQL is not (see above). Run '${SELF} pause ${TARGET}' again"
  fi
  log_info "paused: cluster ${CLUSTER} and ${count} PostgreSQL server(s). Everything else in ${RG} keeps its price"
  (( count == 0 )) ||
    log_info "Azure starts a stopped PostgreSQL server again after 7 days: '${SELF} status ${TARGET}' shows it"
  log_info "bring it back, not sooner than in 15 to 30 minutes, with: ${SELF} resume ${TARGET}"
}

# ---- resume -----------------------------------------------------------------

# Set when this run started the cluster. Right after a start the cluster still
# shows what it knew before the stop, "ready" included, until its nodes report
# again. So a node counts only when it reported after that moment, and a pod
# only when it became ready after it. Times are compared as text: both sides
# are UTC in the same notation, and the clock of this machine has to be right.
STARTED_AT=""

nodes_ready() {
  local name ready reported lines count=0
  lines="$(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.conditions[?(@.type=="Ready")].status}{"|"}{.status.conditions[?(@.type=="Ready")].lastHeartbeatTime}{"\n"}{end}' 2>/dev/null)" || return 1
  while IFS='|' read -r name ready reported; do
    [[ -n "${name}" ]] || continue
    [[ "${ready}" == "True" ]] || return 1
    [[ -z "${STARTED_AT}" || ! "${reported}" < "${STARTED_AT}" ]] || return 1
    count=$(( count + 1 ))
  done <<<"${lines}"
  (( count > 0 ))
}

# Fills WAITING with one line per pod that should run and is not ready yet.
# Pods that ended with an error are not waited for, nothing starts them again:
#   LEFTOVER  those that belong to a ReplicaSet, one per line. They are dead
#             copies: the ReplicaSet has started another pod in their place.
#             A stop and a start of the cluster leave some behind.
#   ENDED     the number of the others (a job, a pod started by hand). They
#             may be a result somebody wants to read and are left alone.
# Fails when pods are waiting, when there is no pod at all or when the cluster
# does not answer.
WAITING="" LEFTOVER="" ENDED=0
pods_ready() {
  local pod phase ready since owner lines seen=0
  WAITING="" LEFTOVER="" ENDED=0
  if ! lines="$(kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{"|"}{.status.phase}{"|"}{.status.conditions[?(@.type=="Ready")].status}{"|"}{.status.conditions[?(@.type=="Ready")].lastTransitionTime}{"|"}{.metadata.ownerReferences[*].kind}{"\n"}{end}' 2>/dev/null)"; then
    WAITING="  the cluster did not answer"
    return 1
  fi
  while IFS='|' read -r pod phase ready since owner; do
    [[ -n "${pod}" ]] || continue
    seen=$(( seen + 1 ))
    case "${phase}" in
      Succeeded) continue ;;
      Failed)
        if [[ "${owner}" == "ReplicaSet" ]]; then
          LEFTOVER+="${pod}"$'\n'
        else
          ENDED=$(( ENDED + 1 ))
        fi
        continue ;;
    esac
    if [[ "${ready}" != "True" ]]; then
      WAITING+="  ${pod}: ${phase}, not ready"$'\n'
    elif [[ -n "${STARTED_AT}" && "${since}" < "${STARTED_AT}" ]]; then
      WAITING+="  ${pod}: last reported ready at ${since}, before this start"$'\n'
    fi
  done <<<"${lines}"
  if (( seen == 0 )); then
    WAITING="  the cluster lists no pod"
    return 1
  fi
  [[ -z "${WAITING}" ]]
}

# Removes the pods of LEFTOVER. They reserve nothing, but they stay in every
# list (and in every sum made from one) until somebody deletes them. The
# delete names the pod and asks for one that ended with an error, so a pod
# that changed since the last look is not touched (kubectl then deletes
# nothing and says so). A delete that does not work is told and does not fail
# the resume.
remove_leftovers() {
  local pod answer
  while read -r pod; do
    [[ -n "${pod}" ]] || continue
    if ! answer="$(kubectl delete pods --namespace "${pod%%/*}" \
      --field-selector "metadata.name=${pod#*/},status.phase=Failed" --wait=false 2>&1)"; then
      log_warn "${pod} ended with an error, has been replaced and could not be removed: kubectl delete pod ${pod#*/} --namespace ${pod%%/*}"
    elif [[ "${answer}" == *deleted* ]]; then
      log_info "removed ${pod}: it ended with an error and its ReplicaSet runs another pod in its place"
    else
      log_info "${pod} was left alone: it is no longer a pod that ended with an error"
    fi
  done <<<"${LEFTOVER}"
}

# pods_ready for the wait, which says once a minute how many pods are left
LOOKS=0
pods_ready_or_tell() {
  pods_ready && return 0
  LOOKS=$(( LOOKS + 1 ))
  if (( LOOKS % 4 == 0 )); then
    log_info "still waiting for $(grep -c . <<<"${WAITING}") pod(s)"
  fi
  return 1
}

# A gateway without an address is a shop nobody can reach, whatever the pods say.
# Fills GATEWAYS (one line per gateway with its address) and NO_ADDRESS (the
# gateways without one). A cluster without the Gateway API has none to check.
GATEWAYS="" NO_ADDRESS=""
gateways_ready() {
  local gateway address programmed lines
  GATEWAYS="" NO_ADDRESS=""
  kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1 || return 0
  if ! lines="$(kubectl get gateways.gateway.networking.k8s.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{"|"}{.status.addresses[*].value}{"|"}{.status.conditions[?(@.type=="Programmed")].status}{"\n"}{end}' 2>/dev/null)"; then
    NO_ADDRESS=" any gateway (the cluster did not answer)"
    return 1
  fi
  while IFS='|' read -r gateway address programmed; do
    [[ -n "${gateway}" ]] || continue
    if [[ "${programmed}" == "True" && -n "${address}" ]]; then
      GATEWAYS+="${gateway} on ${address}"$'\n'
    else
      NO_ADDRESS+=" ${gateway}"
    fi
  done <<<"${lines}"
  [[ -z "${NO_ADDRESS}" ]]
}

check_workloads() {
  log_info "fetching a kubeconfig for ${CLUSTER}"
  az_ aks get-credentials --resource-group "${RG}" --name "${CLUSTER}" --overwrite-existing ||
    die "the cluster runs, but no kubeconfig could be fetched: nodes and pods were not checked"
  # Entra-enabled clusters hand out a kubeconfig that signs in through kubelogin;
  # clusters with local accounts hand out a client certificate and need nothing more.
  if kubectl config view --minify -o jsonpath='{.users[0].user.exec.command}' | grep -q kubelogin; then
    require_cmd kubelogin
    kubelogin convert-kubeconfig -l azurecli
  fi

  log_info "waiting for the nodes (up to ${TIMEOUT} seconds)"
  wait_until "${TIMEOUT}" nodes_ready || {
    kubectl get nodes >&2 || true
    die "not every node is ready after ${TIMEOUT} seconds"
  }
  log_info "all nodes are ready"

  log_info "waiting for the pods (up to ${TIMEOUT} seconds)"
  if ! wait_until "${TIMEOUT}" pods_ready_or_tell; then
    log_error "not ready after ${TIMEOUT} seconds:"
    printf '%s\n' "${WAITING%$'\n'}" >&2
    die "the cluster runs, the workloads are not all back. The reasons: scripts/ops/cluster-diagnose.sh"
  fi
  log_info "all pods are ready"
  remove_leftovers
  (( ENDED == 0 )) ||
    log_warn "${ENDED} pod(s) ended with an error and belong to no ReplicaSet (a job, a pod started by hand): they are left as they are: kubectl get pods -A --field-selector status.phase=Failed"

  wait_until 300 gateways_ready ||
    die "the pods are ready, but no address was given to:${NO_ADDRESS}. Nothing reaches the shop through it. The reasons: scripts/ops/cluster-diagnose.sh"
  local line
  while read -r line; do
    [[ -z "${line}" ]] || log_info "gateway ${line}"
  done <<<"${GATEWAYS}"
}

resume() {
  local name state
  if [[ "${CHECK_WORKLOADS}" == "true" ]]; then
    # before anything is started: a cluster that runs unchecked is not a resume
    require_cmd kubectl
  fi
  read_cluster
  read_servers

  while IFS=$'\t' read -r name state; do
    [[ -n "${name}" ]] || continue
    case "${state}" in
      Ready)
        log_info "PostgreSQL ${name} is already running"
        continue ;;
      Starting) log_info "PostgreSQL ${name} is already starting" ;;
      Stopped)
        log_info "starting PostgreSQL ${name}"
        change postgres flexible-server start --resource-group "${RG}" --name "${name}" </dev/null ||
          die "PostgreSQL ${name} did not start, so the cluster was not started" ;;
      *) die "PostgreSQL ${name} is busy (${state}), so the cluster was not started. Try again when '${SELF} status ${TARGET}' shows Stopped or Ready" ;;
    esac
    is_dry_run && continue
    wait_until "${STATE_TIMEOUT}" server_is "${name}" Ready </dev/null ||
      die "PostgreSQL ${name} is not Ready after ${STATE_TIMEOUT} seconds, so the cluster was not started"
    log_info "PostgreSQL ${name} is running"
  done <<<"${SERVERS}"

  if [[ "${CLUSTER_POWER}" == "Running" && "${CLUSTER_PROVISIONING}" == "Succeeded" ]]; then
    log_info "cluster ${CLUSTER} is already running"
  else
    if [[ "${CLUSTER_PROVISIONING}" == "Starting" ]]; then
      log_info "cluster ${CLUSTER} is already starting"
    else
      cluster_must_be_idle
      log_info "starting cluster ${CLUSTER} (takes several minutes)"
      is_dry_run || STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      change aks start --resource-group "${RG}" --name "${CLUSTER}" ||
        die "cluster ${CLUSTER} did not start. PostgreSQL runs and costs: '${SELF} pause ${TARGET}' stops it again. A start that follows a stop too closely can fail (leave 15 to 30 minutes), and so can a region that is short of capacity"
    fi
    if ! is_dry_run; then
      wait_until "${STATE_TIMEOUT}" cluster_is Running ||
        die "cluster ${CLUSTER} is ${CLUSTER_POWER} (${CLUSTER_PROVISIONING}) instead of Running"
      log_info "cluster ${CLUSTER} is running"
    fi
  fi
  if is_dry_run; then
    log_info "dry run: nothing was changed"
    return 0
  fi

  if [[ "${CHECK_WORKLOADS}" != "true" ]]; then
    log_warn "nodes and pods were not checked (--skip-workload-check)"
    return 0
  fi
  check_workloads
  log_info "resumed: PostgreSQL, cluster ${CLUSTER}, its nodes, pods and gateways are back"
  log_info "the shop itself: scripts/ops/smoke-test.sh --base-url https://<address> (from an address the shop admits)"
}

case "${COMMAND}" in
  status) show_status ;;
  pause) pause ;;
  resume) resume ;;
esac
