#!/usr/bin/env bash
# Checked-in retirement policy. Invoke before credentials, init or any write.
# Optional group and cluster names are the resolved targets of an AKS wrapper.
set -euo pipefail

env_name=${1:-}
if [[ $# == 3 ]]; then
  group=${2,,} cluster=${3,,}
  if [[ $group == *-dev || $group == *-dev-nodes || $cluster == *-dev ]]; then
    env_name=dev
  elif [[ -z $env_name ]]; then
    # Keep explicit-name invocations for unambiguous non-dev targets.
    for candidate in staging prod; do
      if [[ $group == *-"$candidate" && $cluster == *-"$candidate" ]]; then
        env_name=$candidate
        break
      fi
    done
  fi
elif [[ $# != 1 ]]; then
  echo 'Expected an environment, optionally followed by the group and cluster.' >&2
  exit 2
fi

case "$env_name" in
  staging|prod) exit 0 ;;
  dev) echo 'Dev retirement freeze: this operation is blocked. See docs/DEV-RETIREMENT.md.' >&2 ;;
  *) echo 'Unverified target: specify a supported environment before a write.' >&2 ;;
esac
exit 1
