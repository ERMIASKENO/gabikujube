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
# Answers by URL (the last argument). Called with "-o <file>" it behaves like
# "curl -o <file> -w '%{http_code}'": the answer goes to the file, the HTTP
# status to stdout. Orders are accepted only with the token the login returns.
# A sign-in with the password "not-the-password" is answered 401 as often as
# STUB_LIMIT_AFTER says (5 unless set) and 429 from then on.
echo "$*" >> "${STUB_LOG}"
out="" signed_in=false previous=""
for arg in "$@"; do
  [[ "${previous}" == "-o" ]] && out="${arg}"
  [[ "${arg}" == "authorization: Bearer stub-token" ]] && signed_in=true
  previous="${arg}"
done
code=200
case "${!#}" in
  */api/products) body='[{"id":"sku-1001"}]' ;;
  */api/cart/*/items) body='{}' ;;
  */api/cart/*)
    [[ "${STUB_CART:-}" != broken ]] || exit 22
    body='{"items":[{"productId":"sku-1001","quantity":1}]}' ;;
  */api/recommendations*) body='{"recommendations":["sku-1002"]}' ;;
  */api/users/register) code=201 body='{"id":"u-1"}' ;;
  */api/users/login)
    if [[ "$*" == *not-the-password* ]]; then
      if [[ -n "${STUB_GUESS_CODE:-}" ]]; then
        code="${STUB_GUESS_CODE}" body='{"error":"account store unavailable"}'
      elif (( $(grep -c -- 'not-the-password' "${STUB_LOG}") > ${STUB_LIMIT_AFTER:-5} )); then
        code=429 body='{"error":"too many sign-in attempts for this account, try again later"}'
      else
        code=401 body='{"error":"invalid credentials"}'
      fi
    else
      body="${STUB_LOGIN_BODY:-{\"accessToken\":\"stub-token\"\}}"
    fi ;;
  */api/orders/*)
    if [[ "${signed_in}" == true ]]; then
      code="${STUB_READ_CODE:-200}" body="${STUB_READ_BODY:-{\"orderId\":\"ord_1\",\"status\":\"paid\"\}}"
    else
      code=403 body='RBAC: access denied'
    fi ;;
  */api/orders)
    if [[ "${signed_in}" == true && "${STUB_ORDER:-}" == hangs ]]; then
      echo 'curl: (28) Operation timed out' >&2
      printf '000'
      exit 28
    elif [[ "${signed_in}" == true ]]; then
      code="${STUB_ORDER_CODE:-201}" body="${STUB_ORDER_BODY:-{\"orderId\":\"ord_1\",\"status\":\"paid\"\}}"
    else
      code=403 body='RBAC: access denied'
    fi ;;
  *) body='{}' ;;
esac
if [[ -n "${out}" ]]; then
  printf '%s' "${body}" > "${out}"
  printf '%s' "${code}"
else
  echo "${body}"
fi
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

@test "smoke-test places no order unless asked to" {
  smoke --base-url https://shop.test
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"signed-in checkout"* ]]
  refute_option '/api/users/'
  refute_option 'authorization:'
  [ "$(grep -c -F -- 'https://shop.test/api/orders' "${STUB_LOG}")" -eq 1 ]
}

@test "smoke-test --checkout signs in and orders with the access token" {
  smoke --base-url https://shop.test --checkout
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS signed-in checkout"* ]]
  [[ "${output}" == *"all smoke checks passed against https://shop.test"* ]]
  grep -q -F -- 'https://shop.test/api/users/register' "${STUB_LOG}"
  grep -q -F -- 'https://shop.test/api/users/login' "${STUB_LOG}"
  grep -q -E -- '-H authorization: Bearer stub-token --data \{"userId":"smoke-[0-9-]+-buyer","country":"PL","cardToken":"tok_visa"\} https://shop.test/api/orders$' "${STUB_LOG}"
  # the order is read back by its number, with the same token
  grep -q -E -- '-X GET .*-H authorization: Bearer stub-token https://shop.test/api/orders/ord_1$' "${STUB_LOG}"
  # neither the token nor the password of the throwaway account is printed
  [[ "${output}" != *"stub-token"* ]]
  [[ "${output}" != *"password"* ]]
}

@test "smoke-test --checkout says which step refused, with status and answer" {
  STUB_ORDER_CODE=409 STUB_ORDER_BODY='{"error":"downstream: Conflict"}' smoke --base-url https://shop.test --checkout
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL signed-in checkout at: place the order with the access token"* ]]
  [[ "${output}" == *'HTTP 409: {"error":"downstream: Conflict"}'* ]]
  [[ "${output}" == *"PASS orders rejected without JWT"* ]]
  [[ "${output}" == *"1 smoke check(s) failed against https://shop.test"* ]]
}

@test "smoke-test --checkout reports an order that was not paid" {
  STUB_ORDER_BODY='{"orderId":"ord_1","status":"payment_declined"}' smoke --base-url https://shop.test --checkout
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL signed-in checkout at: read the order (expected status: paid)"* ]]
  [[ "${output}" == *'"status":"payment_declined"'* ]]
}

@test "smoke-test --checkout reports an order that cannot be read back" {
  STUB_READ_CODE=404 STUB_READ_BODY='{"error":"no such order"}' smoke --base-url https://shop.test --checkout
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL signed-in checkout at: read the order back by its number"* ]]
  [[ "${output}" == *'HTTP 404: {"error":"no such order"}'* ]]
}

@test "smoke-test --checkout reports a different order read back" {
  STUB_READ_BODY='{"orderId":"ord_2","status":"paid"}' smoke --base-url https://shop.test --checkout
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL signed-in checkout at: compare the order read back (expected ord_1, status paid)"* ]]
}

@test "smoke-test --checkout never prints the answer of the sign-in" {
  STUB_LOGIN_BODY='{"token":"stub-token"}' smoke --base-url https://shop.test --checkout
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL signed-in checkout at: sign in (user service)"* ]]
  [[ "${output}" != *"stub-token"* ]]
  refute_option 'authorization:'
}

@test "smoke-test --checkout reports an order that gets no answer, without an older answer" {
  STUB_ORDER=hangs smoke --base-url https://shop.test --checkout --timeout 7
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL signed-in checkout at: place the order with the access token"* ]]
  [[ "${output}" == *"no answer within 7s"* ]]
  [[ "${output}" != *"HTTP 000"* ]]
  [[ "${output}" != *"productId"* ]]
}

@test "smoke-test --sign-in-limit passes when wrong sign-ins are refused after the limit" {
  smoke --base-url https://shop.test --sign-in-limit
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS sign-in limit (refused after 5 attempts)"* ]]
  [[ "${output}" == *"all smoke checks passed against https://shop.test"* ]]
  # five counted attempts and the one that was refused, all for an address without an account
  [ "$(grep -c -E -- '--data \{"email":"smoke-[0-9-]+-guess@smoke.invalid","password":"not-the-password"\} https://shop.test/api/users/login$' "${STUB_LOG}")" -eq 6 ]
  refute_option '/api/users/register'
  refute_option 'authorization:'
}

@test "smoke-test --sign-in-limit fails when wrong sign-ins are never refused" {
  STUB_LIMIT_AFTER=1000 smoke --base-url https://shop.test --sign-in-limit
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL sign-in limit: 30 wrong sign-ins in a row were all answered with 401, none with 429"* ]]
  [[ "${output}" == *"1 smoke check(s) failed against https://shop.test"* ]]
  [ "$(grep -c -- 'not-the-password' "${STUB_LOG}")" -eq 30 ]
}

@test "smoke-test --sign-in-limit reports an answer that is neither counted nor refused" {
  STUB_GUESS_CODE=503 smoke --base-url https://shop.test --sign-in-limit
  [ "${status}" -eq 1 ]
  [[ "${output}" == *'FAIL sign-in limit: after 0 counted attempts the answer was HTTP 503: {"error":"account store unavailable"}'* ]]
  [ "$(grep -c -- 'not-the-password' "${STUB_LOG}")" -eq 1 ]
}

@test "smoke-test --checkout --sign-in-limit orders first and then checks the limit" {
  smoke --base-url https://shop.test --checkout --sign-in-limit
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"PASS signed-in checkout"*"PASS sign-in limit (refused after 5 attempts)"* ]]
  [[ "${output}" != *"stub-token"* ]]
}
