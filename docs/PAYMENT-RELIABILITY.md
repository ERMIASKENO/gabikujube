# Payment retries: simulator only

This endpoint records a **simulated decision**, not a card authorization, capture or settlement. No processor is contacted. Never send PAN, CVV, a real payment token, or credentials in a request. Actual balances cannot be inferred from these rows or metrics.

## Wire contract

`POST /api/payments/charge` is internal to Order. Send exactly one `Idempotency-Key` and one JSON object with exactly `orderId`, `amountCents`, `currency` and `cardToken`. Keys and order IDs match `[A-Za-z0-9][A-Za-z0-9._:-]{0,127}`. Amount is a positive signed 64-bit integer in minor units. Supported simulator currencies: `EUR`, `GBP`, `USD`. Only `tok_visa` (approve) and `tok_decline` (decline) are accepted.

| Result | Meaning / caller action |
|---|---|
| `200` with `paymentId`, `orderId`, `status` | First result or exact replay. A decline is a terminal result with `status: declined` and `reason: card_declined`, not an HTTP error. |
| `400`, `422` | Invalid key/JSON or unsupported input. No attempt recorded. Do not retry unchanged. |
| `409` | Same key, different order/amount/currency/token, or a different key for an existing order. Original result unchanged. Investigate; do not mint a new key. |
| `500`, `503`, timeout or lost connection | Outcome unknown. Retry the **identical key and payload**, never conclude the payment was declined. |

Request JSON field order/whitespace do not affect replay. Duplicate/unknown fields and trailing content are rejected. Only the versioned payload fingerprint, key, order/amount/currency, response fields and creation time are stored; neither a raw token nor a raw body is logged or stored by Payment. One terminal attempt per order is intentional here; future reauthorization after a decline requires an explicit attempt model.

## Durability and its limits

With `PAYMENT_DATABASE_URL`, every replica and every blue/green revision must use the **same PostgreSQL primary and table**. A primary key on the idempotency key and unique constraint on the order ID arbitrate concurrent inserts. `INSERT ... ON CONFLICT DO NOTHING`, then a separate read in the same `READ COMMITTED` transaction, sees a concurrent winner. The response is returned only after commit; replays return the persisted ID, status and reason. Competing candidates have **no external side effects**. There is no TTL or row deletion path. Size the table, backups and recovery plan accordingly. Recovery to an older data point can lose later keys; fence writes and reconcile before resuming. `payment_charges_total` counts newly committed ledger inserts observed by that process, not an audit log or money moved; crashes can lose metrics. `SIMULATED_ERROR_RATE` now simulates failure **after a new commit**, not a different result on every retry.

**Order:** after reserving stock, it sends the stored `orderId` as the payment key and retries once on a 5xx/transport exception, without repeating reservation. An unconfirmed, malformed or conflicting result leaves the same order `pending`, retains its checkout-key mapping and leaves the cart untouched. A later call with the **same checkout key** returns that pending order rather than beginning another charge. There is no automatic pending-order reconciliation. A new browser checkout currently generates a new checkout key; this slice does not deduplicate separate checkouts/users, make inventory atomic, or guarantee exactly-once events. Do not direct a customer to resubmit a pending order. Persisting a checkout intent across browser refresh/retry, scoping it to the authenticated customer and validating its request fingerprint are follow-up work.

## Configuration and promotion

* **No implicit fallback.** With no DB URL, only the exact opt-in `PAYMENT_ENVIRONMENT=dev` allows memory simulation. The service-only dev values set this for today's unprovisioned ledger; no image/digest is changed. It is not a production or multi-replica ledger. A process serializes inserts and refuses new keys at 10,000 rather than evicting accepted ones. Identical dev inputs produce a deterministic `pay_dev_…` ID, but different pods/restarts cannot detect conflicting prior inputs. Never use dev output as payment evidence.
* **Durable dev first:** provision a dedicated payment database on the existing private PostgreSQL server. Apply `apps/payment/migrations/001_simulated_payments.sql` once per database as a migration owner, **not** from application startup. The migration is additive and transactional; a second application should stop for inspection rather than replace existing data. The runtime login needs CONNECT to that database, USAGE on schema `payment` and only SELECT, INSERT on `payment.simulated_charges`; do not grant UPDATE, DELETE, DDL, ownership or a shared administrator login. Platform owners supply private DNS/network path, TLS roots, rotated least-privilege credentials, backups and restore testing.
* Inject the secret-backed `PAYMENT_DATABASE_URL` (required Secret ref) into both preview and active pods. Use `postgresql://<runtime-user>:<encoded-password>@<private-host>:5432/<payment-db>?sslmode=verify-full&sslrootcert=system`, with a mounted CA path instead of `system` where necessary. Never commit the URL. All modes require `sslmode=verify-full` except loopback dev fixtures. Non-dev also refuses absent URLs. A provided URL always selects PostgreSQL, even in dev. **Remove the dev opt-in when switching dev to durable operation**, so removal of its Secret/config cannot re-enable memory. The pool is capped at five connections per pod; include overlapping blue/green replicas and migrations in the server connection budget.
* Liveness is process-local. Readiness in DB mode checks the ledger schema/permissions and primary writability. Dependency failure yields not-ready and `503` from charge, never a volatile approval. Setup/provisioning and Secret injection are separate reviewed changes; merging this code does not do them. Use the same durable path in staging and production (do not set `PAYMENT_ENVIRONMENT=dev`).
* Coordinate cutover: drain checkout/new work and finish or investigate in-flight orders. The old process-local release has no ledger to migrate. Do not mix serving ledgers, accept a historical retry on a new ledger, or send old-version retries to the new revision. For new traffic, switch to DB-backed Payment first, then the new Order image. Verify preview readiness for both, then open traffic. Review pending orders and conflicts without logging request bodies. No service is published/promoted by this change.
* Rollback: stop new checkouts first; keep the database, schema, Secret and order-key mappings. Roll back only to a compatible **ledger-aware** version. Do not route retries to the old map-based payment or old order logic that releases keys on uncertain responses. If no compatible image exists, leave checkout unavailable, reconcile pending/in-flight attempts and roll forward. No destructive down migration.

## PR and local acceptance (disposable fixtures only)

`.github/workflows/payment-ledger-pr.yml` runs the PostgreSQL 16 acceptance harness, race tests and caller tests on a hosted `pull_request` runner for payment/order changes to `main`. It has read-only contents access and no Azure credentials, cloud services or deployment target. Treat a passing **PostgreSQL 16 replay across replicas and restart** job as a merge prerequisite; this workflow does not modify repository branch protection.

```sh
(cd apps/payment && go vet ./... && go test -race -count=1 ./...)
(cd apps/order && mvn -B -Dtest=CheckoutTest test)
bash apps/payment/test-postgres.sh
```

The last command needs Docker, Go 1.24+ and a race-enabled Go toolchain. It starts a disposable loopback PostgreSQL 16 container, applies the real migration, grants a test runtime login SELECT/INSERT only, runs the opt-in test and removes the container. `TestPostgresReplicaReplay` starts two independent HTTP processes, races 24 requests, expects exactly one injected lost acknowledgement, kills both processes, starts a new one and checks replay, conflicts and one persisted row. Without `PAYMENT_TEST_DATABASE_URL` that test **skips**; a green default unit test run is not PostgreSQL acceptance. These checks do not prove database failover/RPO, load capacity, checkout-wide atomicity or real processor behavior.

## Before any real payments

Use a provider-hosted **sandbox** checkout/fields so card data never traverses this service. Design provider-scoped attempt IDs and provider idempotency keys, durable state transitions, verified signed/timestamped webhook deduplication (including delayed/out-of-order notifications), and query/reconciliation for lost acknowledgements and settlement mismatches. Persist an outbox/inbox, define inventory release/compensation and authenticated pending-order recovery, and alert on stuck/duplicate/amount-mismatched attempts. Rehearse outage, timeout, redelivery and restore against sandbox fixtures before a security/PCI and operations review. No provider integration, webhook endpoint, secret or real charge is included here.
