#!/usr/bin/env bash
# Disposable loopback database, never a deployment. Invoke with bash.
set -euo pipefail
cd "$(dirname "$0")"
id=$(docker run --rm -d -e POSTGRES_DB=payment_tx_test -e POSTGRES_HOST_AUTH_METHOD=trust \
  -p 127.0.0.1::5432 postgres:16-alpine)
trap 'docker rm -f "$id" >/dev/null' EXIT
for ((i=0; i<60; i++)); do
  if docker exec "$id" pg_isready -h 127.0.0.1 -U postgres -d payment_tx_test >/dev/null; then break; fi
  sleep 1
done
psql_test() { docker exec -i "$id" psql -X -v ON_ERROR_STOP=1 -U postgres -d payment_tx_test; }
psql_test < migrations/001_simulated_payments.sql
psql_test <<'SQL'
CREATE ROLE payment_test_runtime LOGIN;
GRANT USAGE ON SCHEMA payment TO payment_test_runtime;
GRANT SELECT, INSERT ON payment.simulated_charges TO payment_test_runtime;
SQL
port=$(docker port "$id" 5432/tcp)
export PAYMENT_TEST_DATABASE_URL="postgres://payment_test_runtime@127.0.0.1:${port##*:}/payment_tx_test?sslmode=disable"
go test -race -count=1 -run '^TestPostgresReplicaReplay$' -v ./...
