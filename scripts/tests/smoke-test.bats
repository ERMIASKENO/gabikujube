#!/usr/bin/env bats
# scripts/ops/smoke-test.sh against a stand-in for the shop: curl is a stub
# that answers like the services do and records how it was called.

setup() {
  ROOT="$(cd "${BATS_TEST_DIRNAME}/../.." && pwd)"
  export STUB_LOG="${BATS_TEST_TMPDIR}/calls.log"
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  : > "${STUB_LOG}"
  cat > "${BATS_TEST_TMPDIR}/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "${STUB_LOG}"
case "${!#}" in
  */api/products) echo '[{"id":"sku-1001"}]' ;;
  */api/cart/*/items) echo '{}' ;;
  */api/cart/*)
    [[ "${STUB_CART:-}" != broken ]] || exit 22
    echo '{"items":[{"productId":"sku-1001","quantity":1}]}' ;;
  */api/recommendations*) echo '{"recommendations":["sku-1002"]}' ;;
  */api/orders) printf '403' ;;
  *) echo '{}' ;;
esac
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "${BATS_TEST_TMPDIR}/bin/sleep"
  chmod +x "${BATS_TEST_TMPDIR}"/bin/*
  export PATH="${BATS_TEST_TMPDIR}/bin:${PATH}"
}

smoke() {
  run bash "${ROOT}/scripts/ops/smoke-test.sh" "$@"
  echo "${output}"
  echo "--- calls"
  cat "${STUB_LOG}"
}

# fails when any recorded call contains the given word
refute_option() {
  if grep -q -- "$1" "${STUB_LOG}"; then
    echo "unexpected option: $1"
    return 1
  fi
}

@test "smoke-test verifies the certificate unless told otherwise" {
  smoke --base-url https://shop.test/
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"all smoke checks passed against https://shop.test"* ]]
  refute_option '--insecure'
  grep -q -F -- '--max-time 10' "${STUB_LOG}"
}

@test "smoke-test --insecure accepts a self-signed certificate on every request" {
  smoke --base-url https://shop.test --insecure --timeout 5
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"not verifying the server certificate of https://shop.test"* ]]
  [ "$(grep -c -- '--insecure' "${STUB_LOG}")" -eq "$(grep -c '' "${STUB_LOG}")" ]
  grep -q -F -- '--max-time 5 --insecure -X POST https://shop.test/api/orders' "${STUB_LOG}"
}

@test "smoke-test names the check that fails and exits with an error" {
  STUB_CART=broken smoke --base-url https://shop.test
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL cart add + read"* ]]
  [[ "${output}" == *"PASS catalog returns products"* ]]
  [[ "${output}" == *"1 smoke check(s) failed against https://shop.test"* ]]
}
