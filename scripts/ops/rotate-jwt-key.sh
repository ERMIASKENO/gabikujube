#!/usr/bin/env bash
# Rotates the RS256 signing key used by the user service.
#   new JWK -> Key Vault secret "user-jwt-signing-key"
#   External Secrets syncs it (refreshInterval) -> Reloader restarts user pods
#   gateway picks up the new public key from /.well-known/jwks.json
# Tokens are short-lived (15 min), so the old key needs no grace period
# beyond one token lifetime.
#
# The secret is stored with an expiry date: landing zones commonly deny Key
# Vault secrets without one ("Secrets should have the specified maximum
# validity period"). Run this script again before it expires.
#
# Usage: rotate-jwt-key.sh --vault kv-shopsphereprod [--validity-days 90]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/common.sh
source "${ROOT}/scripts/lib/common.sh"
require_cmd az node

VAULT="" VALIDITY_DAYS=90
while [[ $# -gt 0 ]]; do
  case "$1" in
    --vault) VAULT="${2:-}"; shift ;;
    --validity-days) VALIDITY_DAYS="${2:-}"; shift ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
[[ -n "${VAULT}" ]] || die "--vault is required"
[[ "${VALIDITY_DAYS}" =~ ^[1-9][0-9]*$ ]] || die "--validity-days must be a number of days"
expires="$(date -u -d "+${VALIDITY_DAYS} days" +%Y-%m-%dT%H:%M:%SZ)"

kid="$(date -u +%Y%m%d%H%M%S)"
# generate in memory, never written to disk
jwk="$(KID="${kid}" node -e '
  const { generateKeyPairSync } = require("node:crypto");
  const { privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const jwk = privateKey.export({ format: "jwk" });
  process.stdout.write(JSON.stringify({ ...jwk, kid: process.env.KID, alg: "RS256", use: "sig" }));
')"

if is_dry_run; then
  log_info "[dry-run] would store new key kid=${kid} in ${VAULT}, expiring ${expires}"
  exit 0
fi

az keyvault secret set --vault-name "${VAULT}" --name user-jwt-signing-key \
  --value "${jwk}" --content-type application/jwk+json --tags "kid=${kid}" \
  --expires "${expires}" -o none
log_info "stored new signing key kid=${kid}, expiring ${expires}; ESO + Reloader will roll the user service"
