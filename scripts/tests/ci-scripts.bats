#!/usr/bin/env bats

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  cd "${BATS_TEST_TMPDIR}"
}

@test "promotion-plan reads CI digest artifacts" {
  mkdir -p digests
  echo '{"service":"cart","digest":"sha256:'"$(printf 'a%.0s' {1..64})"'","tag":"abc1234"}' > digests/cart.json
  TARGET=dev SOURCE=ci-artifacts run bash "${ROOT}/scripts/ci/promotion-plan.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'items=[{"service":"cart"'* ]]
}

@test "promotion-plan rejects malformed digests" {
  mkdir -p digests
  echo '{"service":"cart","digest":"latest","tag":"x"}' > digests/cart.json
  TARGET=dev SOURCE=ci-artifacts run bash "${ROOT}/scripts/ci/promotion-plan.sh"
  [ "${status}" -ne 0 ]
}

@test "promotion-plan from git skips services already at the same digest" {
  # A fixture, not the repository's own values: those change with every release.
  same="sha256:$(printf 'b%.0s' {1..64})"
  newer="sha256:$(printf 'c%.0s' {1..64})"
  mkdir -p gitops/envs/dev/apps gitops/envs/staging/apps
  printf 'image:\n  tag: "abc1234"\n  digest: "%s"\n' "${same}" > gitops/envs/dev/apps/cart.yaml
  printf 'image:\n  tag: "abc1234"\n  digest: "%s"\n' "${same}" > gitops/envs/staging/apps/cart.yaml
  printf 'image:\n  tag: "def5678"\n  digest: "%s"\n' "${newer}" > gitops/envs/dev/apps/order.yaml
  printf 'image:\n  tag: "abc1234"\n  digest: "%s"\n' "${same}" > gitops/envs/staging/apps/order.yaml
  export GITOPS_DIR="${BATS_TEST_TMPDIR}/gitops"

  TARGET=staging SOURCE=git SERVICES=cart run bash "${ROOT}/scripts/ci/promotion-plan.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"items=[]"* ]]

  # the service that moved on in dev is the only one promoted
  TARGET=staging SOURCE=git SERVICES=all run bash "${ROOT}/scripts/ci/promotion-plan.sh"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *'items=[{"service":"order","digest":"'"${newer}"'","tag":"def5678"}]'* ]]
}

@test "health-check writes valid prometheus textfile atomically" {
  run bash "${ROOT}/scripts/linux/health-check.sh" --textfile "${BATS_TEST_TMPDIR}/out/health.prom"
  [ -f "${BATS_TEST_TMPDIR}/out/health.prom" ]
  grep -qE '^shopsphere_host_health_status [012]$' "${BATS_TEST_TMPDIR}/out/health.prom"
  grep -qE '^shopsphere_host_memory_used_percent [0-9]+$' "${BATS_TEST_TMPDIR}/out/health.prom"
  # no temp files left behind
  [ "$(find "${BATS_TEST_TMPDIR}/out" -name 'health.prom.*' | wc -l)" -eq 0 ]
}
