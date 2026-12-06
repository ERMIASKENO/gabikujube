#!/usr/bin/env bash
# Removes old and untagged images from a container registry. The Basic and
# Standard plans have no retention policy, so without this the registry grows
# with every build. Runs `acr purge` as a one-off ACR task inside the registry.
#
# Usage:
#   acr-cleanup.sh --registry acrshopspheredev [--older-than 30d] [--keep 10]
#                  [--filter 'shopsphere/.*:.*'] [--subscription ID]
#
#   --older-than  only tags older than this (acr purge duration: 30d, 12h, ...)
#   --keep        always keep the newest N tags of each repository
#   --filter      repository:tag regular expression (default: every repository)
#
# Images still referenced by a running workload are not protected by ACR:
# choose --older-than and --keep so that deployed versions stay.
# DRY_RUN=true lists what would be deleted and deletes nothing.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"
require_cmd az

REGISTRY="" OLDER_THAN="30d" KEEP=10 FILTER=".*:.*" SUBSCRIPTION=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --registry) REGISTRY="$2"; shift ;;
    --older-than) OLDER_THAN="$2"; shift ;;
    --keep) KEEP="$2"; shift ;;
    --filter) FILTER="$2"; shift ;;
    --subscription) SUBSCRIPTION="$2"; shift ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
[[ "${REGISTRY}" =~ ^[a-zA-Z0-9]{5,50}$ ]] || die "--registry <name> is required (the registry name, not the login server)"
[[ "${OLDER_THAN}" =~ ^[0-9]+[dhm]$ ]] || die "--older-than looks like 30d, 12h or 90m"
[[ "${KEEP}" =~ ^[0-9]+$ ]] || die "--keep must be a number"
[[ "${FILTER}" != *"'"* ]] || die "--filter must not contain single quotes"

purge="acr purge --filter '${FILTER}' --ago ${OLDER_THAN} --keep ${KEEP} --untagged"
if is_dry_run; then
  purge+=" --dry-run"
  log_info "dry run: nothing will be deleted"
fi

args=(acr run --registry "${REGISTRY}" --cmd "${purge}" /dev/null)
if [[ -n "${SUBSCRIPTION}" ]]; then
  args+=(--subscription "${SUBSCRIPTION}")
fi

log_info "running in ${REGISTRY}: ${purge}"
az "${args[@]}"
