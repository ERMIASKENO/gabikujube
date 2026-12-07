#!/usr/bin/env bash
# End-to-end smoke test through the real edge (Front Door -> Istio -> services).
# Used by post-deploy.yml and by humans after an incident.
#
# Usage: smoke-test.sh --base-url https://shop.example.com [--timeout 10] [--insecure] [--checkout] [--sign-in-limit]
#   --insecure  accept a certificate that no public authority signed. For an
#               environment published with a self-signed certificate (dev):
#               the connection is still encrypted, the server is not verified.
#   --checkout  also place one order the way a shopper does: create a
#               throwaway account, sign in, fill a cart, check out with
#               the access token and read the order back by its number.
#               Off by default because it leaves traces: the account and
#               the order stay in their databases and one unit of
#               sku-1001 leaves the stock. The payment service is a
#               simulator, nothing is charged. When the order is not
#               accepted, the HTTP status and the answer are printed.
#               An order calls five services and publishes an event: when
#               it gets no answer in time, read the log of the order service.
#   --sign-in-limit  also check that guessing a password is stopped: sign in
#               with a wrong password, to an address that has no account,
#               until the user service answers 429 instead of 401 (after 5
#               attempts unless the environment sets SIGN_IN_ATTEMPTS). No
#               account is touched; the count it leaves behind ends by itself.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"
require_cmd curl jq

BASE="" TIMEOUT=10 INSECURE=false CHECKOUT=false SIGN_IN_LIMIT=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --base-url) BASE="${2%/}"; shift ;;
    --timeout) TIMEOUT="$2"; shift ;;
    --insecure) INSECURE=true ;;
    --checkout) CHECKOUT=true ;;
    --sign-in-limit) SIGN_IN_LIMIT=true ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
[[ -n "${BASE}" ]] || die "--base-url is required"

curl_opts=(--max-time "${TIMEOUT}")
if [[ "${INSECURE}" == true ]]; then
  log_warn "not verifying the server certificate of ${BASE}"
  curl_opts+=(--insecure)
fi

failures=0
user="smoke-$(date +%s)-$RANDOM"

http() { # method path [json-body]
  curl -fsS "${curl_opts[@]}" -X "$1" -H 'content-type: application/json' \
       ${3:+--data "$3"} "${BASE}$2"
}

check() { # name command...
  local name="$1"; shift
  if retry 3 2 "$@" >/dev/null; then
    log_info "PASS ${name}"
  else
    log_error "FAIL ${name}"
    failures=$((failures + 1))
  fi
}

products_not_empty() { http GET /api/products | jq -e 'length > 0'; }
cart_round_trip() {
  http POST "/api/cart/${user}/items" '{"productId":"sku-1001","quantity":1}' >/dev/null
  http GET "/api/cart/${user}" | jq -e '.items[0].productId == "sku-1001"'
}
recommendations() { http GET "/api/recommendations?productId=sku-1001" | jq -e '.recommendations | length > 0'; }
orders_require_auth() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' "${curl_opts[@]}" -X POST "${BASE}/api/orders")"
  [[ "${code}" == "403" || "${code}" == "401" ]]
}

check "frontend /healthz"            http GET /healthz
check "catalog returns products"     products_not_empty
check "cart add + read"              cart_round_trip
check "recommendations"              recommendations
check "jwks published"               http GET /.well-known/jwks.json
check "orders rejected without JWT"  orders_require_auth

# Sign-in and order, step by step. Every step leaves its HTTP status (and the
# order its answer) behind, so a failure names the service that refused.
buyer="${user}-buyer"
checkout_step="" checkout_code="" checkout_answer=""

status_of() { # method path [json-body] [header] -> checkout_code; the answer goes to ${checkout_answer}
  : > "${checkout_answer}"   # never show the answer of an earlier step
  checkout_code="$(curl -sS -o "${checkout_answer}" -w '%{http_code}' "${curl_opts[@]}" -X "$1" \
    -H 'content-type: application/json' ${4:+-H "$4"} ${3:+--data "$3"} "${BASE}$2")" || checkout_code="000"
}

signed_in_checkout() {
  local email="${buyer}@smoke.invalid" password="smoke-${user}-${RANDOM}${RANDOM}" token order_id
  checkout_step="create an account (user service)"
  status_of POST /api/users/register "{\"email\":\"${email}\",\"password\":\"${password}\",\"name\":\"smoke test\"}"
  [[ "${checkout_code}" == "201" ]] || return 1
  checkout_step="sign in (user service)"
  status_of POST /api/users/login "{\"email\":\"${email}\",\"password\":\"${password}\"}"
  [[ "${checkout_code}" == "200" ]] || return 1
  token="$(jq -er '.accessToken' "${checkout_answer}" 2>/dev/null)" || token=""
  # this answer holds the access token: it must never reach the log
  echo '(the sign-in answer is not shown; it had no accessToken)' > "${checkout_answer}"
  [[ -n "${token}" ]] || return 1
  checkout_step="fill the cart (cart service)"
  status_of POST "/api/cart/${buyer}/items" '{"productId":"sku-1001","quantity":1}'
  [[ "${checkout_code}" == 2* ]] || return 1
  checkout_step="place the order with the access token (gateway, then order service)"
  status_of POST /api/orders "{\"userId\":\"${buyer}\",\"country\":\"PL\",\"cardToken\":\"tok_visa\"}" "authorization: Bearer ${token}"
  [[ "${checkout_code}" == "201" ]] || return 1
  checkout_step="read the order (expected status: paid)"
  jq -e '.status == "paid"' "${checkout_answer}" >/dev/null || return 1
  order_id="$(jq -r '.orderId' "${checkout_answer}")"
  checkout_step="read the order back by its number (order service and its store)"
  status_of GET "/api/orders/${order_id}" "" "authorization: Bearer ${token}"
  [[ "${checkout_code}" == "200" ]] || return 1
  checkout_step="compare the order read back (expected ${order_id}, status paid)"
  [[ "$(jq -r '.orderId + " " + .status' "${checkout_answer}" 2>/dev/null)" == "${order_id} paid" ]]
}

# Wrong sign-ins for an address without an account, until the user service
# stops counting on: 401 = counted, 429 = refused. Gives up well above any
# limit an environment would set.
SIGN_IN_TRIES=30
limit_after=0

sign_in_limit() {
  local email="${user}-guess@smoke.invalid" attempt
  for (( attempt = 1; attempt <= SIGN_IN_TRIES; attempt++ )); do
    status_of POST /api/users/login "{\"email\":\"${email}\",\"password\":\"not-the-password\"}"
    limit_after=$((attempt - 1))
    case "${checkout_code}" in
      401) ;;
      429) return 0 ;;
      *) return 1 ;;
    esac
  done
  limit_after="${SIGN_IN_TRIES}"
  return 1
}

if [[ "${CHECKOUT}" == true || "${SIGN_IN_LIMIT}" == true ]]; then
  checkout_answer="$(mktemp)"
  trap 'rm -f "${checkout_answer}"' EXIT
fi

if [[ "${CHECKOUT}" == true ]]; then
  # one attempt: a repeated order would take more stock
  if signed_in_checkout; then
    log_info "PASS signed-in checkout"
  else
    log_error "FAIL signed-in checkout at: ${checkout_step}"
    if [[ "${checkout_code}" == "000" ]]; then
      log_error "     no answer within ${TIMEOUT}s (the reason curl gave is on the line above)"
    else
      log_error "     HTTP ${checkout_code}: $(head -c 400 "${checkout_answer}" | tr -d '\r\n')"
    fi
    failures=$((failures + 1))
  fi
  http DELETE "/api/cart/${buyer}" >/dev/null 2>&1 || true
fi

if [[ "${SIGN_IN_LIMIT}" == true ]]; then
  if sign_in_limit; then
    log_info "PASS sign-in limit (refused after ${limit_after} attempts)"
  else
    if [[ "${checkout_code}" == "401" ]]; then
      log_error "FAIL sign-in limit: ${limit_after} wrong sign-ins in a row were all answered with 401, none with 429"
    elif [[ "${checkout_code}" == "000" ]]; then
      log_error "FAIL sign-in limit: no answer within ${TIMEOUT}s (the reason curl gave is on the line above)"
    else
      log_error "FAIL sign-in limit: after ${limit_after} counted attempts the answer was HTTP ${checkout_code}: $(head -c 400 "${checkout_answer}" | tr -d '\r\n')"
    fi
    failures=$((failures + 1))
  fi
fi

http DELETE "/api/cart/${user}" >/dev/null 2>&1 || true

if (( failures > 0 )); then
  die "${failures} smoke check(s) failed against ${BASE}"
fi
log_info "all smoke checks passed against ${BASE}"
