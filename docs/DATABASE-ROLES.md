# Moving the three PostgreSQL services off `shopadmin`

**Do not change a running workload's secret first.** This is an opt-in PostgreSQL 16 operator procedure for private dev/staging servers, not a deployment. Nothing in Terraform, Argo CD, the pause/resume scripts or a workload invokes it. `roles.py` only prints a plan unless the exact allowed server **and database** are confirmed. There is no production target.

## What the scoped logins can do

Each database keeps its existing `public` tables and data. `ss_<database>_migrate` owns only its service's application tables (including their indexes and owned sequences) and can create objects in that database's `public` schema. It does **not** own the database or schema. It authenticates for migrations, not as the running application. There are no blanket grants on current or future tables. Add a reviewed grant and probe with each new migration.

|Database / login|Runtime operations (column-limited unless table-wide access is necessary)|Schema source in this repository|
|---|---|---|
|`users` / `ss_users_runtime`|Register and look up accounts. Insert, read, update and delete sign-in counters; never update/delete account rows.|`apps/user/src/store.js`: `SCHEMA`, `postgresAttempts`, `postgresStore` (startup via `server.js`).|
|`inventory` / `ss_inventory_runtime`|Read stock by SKU, update `available`, insert reservation lines; `USAGE` on the owned `reservations_id_seq` for BIGSERIAL. Cannot seed stock or read reservation rows.|`apps/inventory/app/migrate.py` DDL; `store.py` insert-only seed source and reservation SQL.|
|`inventory` / `ss_inventory_reconcile`|Only read `reservations.created_at` for the reconciliation count; cannot write or read order IDs.|`apps/inventory/app/reconcile.py`.|
|`orders` / `ss_orders_runtime`|Insert/find orders including the idempotency key. Update only status, timestamp and idempotency key (the abandon path clears the key). No delete.|`apps/order/src/main/java/com/shopsphere/order/JdbcOrderStore.java`: `SCHEMA`, `prepare`, JDBC statements.|

`shopadmin` retains inherited membership in each **migration** role so old pods and hooks still work after an explicit ownership transfer. Membership never points from an app login to the administrator. The three historical Key Vault names (`user-database-url`, `inventory-database-url`, `order-database-url`) remain under Terraform control, untouched. This does not provision a payment database or use it for the order service.

## 1. Prepare without changing dev

1. Start in an isolated staging subscription/server when it exists. Confirm backup/PITR retention, current restore point, change owner, abort window and a reviewer. Don't start a paused dev server for a rehearsal. Don't enable public access for a runner. Confirm the subscription, private DNS/delegated subnet, port 5432, trusted CA, expected server FQDN and database owner out of band.
2. Inventory **all** consumers and maintenance identities, grants, PUBLIC defaults, role memberships, ownership and SECURITY DEFINER functions, triggers, row-security policies, extensions, search paths and default ACLs. Stop on unknowns. These are service-dedicated databases, not arbitrary pre-existing schemas. Use `\l+`, `\dn+`, `\dp public.*`, `\ddp` and `\du+` in a private admin session; catalog lookups are sufficient, do not export customer rows. Save a restricted, reviewed before-state (ACLs/owners/config, not password hashes). Confirm pre-existing app tables are plain tables owned by `shopadmin`; mismatched owners must be reviewed, never use `REASSIGN OWNED`.
3. PostgreSQL ACLs are additive: `REVOKE ... FROM ss_users_runtime` cannot override PUBLIC. **Separate DBA approval and manual change:** preserve `CONNECT`, temp use, schema create and explicit grants for *each legitimate existing principal* before narrowing PUBLIC. This includes the original admin. For each of the three named databases, a DBA may, after that review, issue the equivalent of the example below. Run the schema portion while connected to that database. Repeat for `inventory` and `orders`; don't blindly apply to Azure-managed databases or roles. Coordinate with teams owning any **additional** application database so these logins cannot get unreviewed access there. Denied cross-database checks cover the three in this plan, not future databases or system catalogs.

   ```sql
   -- Example: connected to users, only after inspecting its actual ACLs.
   BEGIN;
   GRANT CONNECT, TEMPORARY ON DATABASE users TO shopadmin;
   -- Restore needed privileges to each reviewed existing consumer FIRST.
   REVOKE CONNECT, CREATE, TEMPORARY ON DATABASE users FROM PUBLIC;
   REVOKE CREATE ON SCHEMA public FROM PUBLIC;
   COMMIT;
   ```

   The tool **checks** these prerequisites, never revokes grants or credentials. Verify the original identities can reconnect before continuing. A manual ACL change is a separate rollback unit; retain the exact before-state, do not blindly grant PUBLIC access back.
4. From a checked-out, reviewed revision, plan per operation and DB. Python 3 (standard library) suffices for planning. For execution use a privately routed trusted host with `psql` 16, `PGSSLROOTCERT` pointing to an absolute trusted CA bundle and `PGPASSFILE` pointing to a private 0600 regular file owned by the operator. Provision exact host/port/db/user entries via a secret broker or private credential mount. Do not put credentials in URIs on the command line, shell history, tracing, SQL literals, PRs, CI logs or Terraform variables. The runner forces `verify-full`, ignores ambient libpq overrides and disables password prompts.

   ```sh
   python scripts/database/roles.py bootstrap staging users
   python scripts/database/roles.py migrate staging users
   python scripts/database/roles.py verify staging users
   ```

## 2. Bootstrap, migrate, verify — one service at a time

Only the maintenance owner enters this phase; no background hook runs it. Avoid concurrent manual schema changes and inventory syncs. Wait for in-flight hooks and scale events; stop on lock timeouts, never forcibly terminate customer sessions. Use a private, approved change window. Set paths only (no credential value):

```sh
export PGPASSFILE=/run/secrets/operator/pgpass
export PGSSLROOTCERT=/etc/ssl/certs/ca-certificates.crt
# Example target, not a wildcard; replace both database occurrences for another service.
python scripts/database/roles.py bootstrap staging users --execute-on psql-shopsphere-staging.postgres.database.azure.com/users
```

* `bootstrap` as `shopadmin` creates initially passwordless, marked logins; if they exist it validates the marker, flags and absence of memberships. No password is set or reset. It grants the owner capability to the service migrator and adopts **only** the known tables if present; ownership follows to owned indexes/sequences. Explicitly review any additional service schema/objects or untrusted SECURITY DEFINER functions. This operation requires permission to create roles, manage their membership, grant database/schema privileges and transfer the known objects. Do not elevate workloads to make bootstrap pass. A failed operation rolls back entirely for that DB; earlier completed DBs are unaffected.
* Individually commission the new credentials **once** via an authorized secret process, for example interactive `psql` **`\password ss_users_migrate`** under an approved admin session on the verified private host. Use SCRAM and a private, non-recorded terminal; generate unique values with the approved manager. Repeat for the runtime and inventory reconciliation principals. Never put a literal password in `ALTER ROLE ...`, shell history or psql arguments. Keep migration credentials accessible only to the release/operator identity, not to the app service account. Store distinct expiring secrets under **new** keys, e.g. `user-database-url-runtime-v1` and `user-database-url-migrate-v1`; use `inventory-database-url-reconcile-v1` for the CronJob. Broker the encoded DSNs directly into Key Vault through approved secret input; never print them. Set driver-appropriate trusted roots and `sslmode=verify-full`, URL-encode userinfo, validate private DNS and hostname verification with each driver. No automated rotation, revocation, key write or exposure of a secret is included.
* `migrate` authenticates as `ss_<database>_migrate`. The users/orders SQL matches the source arrays and takes the same advisory locks; inventory uses the checked-out application's literal `DDL` and `SEED` (existing stock is never reset). It also grants the reviewed DML rights. Never run this step as admin: the authenticated-login guard rejects that. Inspect changes to canonical migrations and their source-parity tests before running another revision.

```sh
python scripts/database/roles.py migrate staging users --execute-on psql-shopsphere-staging.postgres.database.azure.com/users
python scripts/database/roles.py verify staging users --execute-on psql-shopsphere-staging.postgres.database.azure.com/users
```

`verify` signs in independently as the migrator, the runtime and, for inventory, the reconciliation login. Migration DDL must work; runtime DDL and a forbidden DML statement must throw **insufficient_privilege**, not just any error. It executes allowed, zero-row SQL shaped like the application, checks effective column/table/sequence rights (including PUBLIC and grant options), confirms the sequence linkage without advancing it, and checks `CONNECT` is absent on both sibling DBs. Probe transactions always roll back. Unexpected success, drift, wrong major version, TLS/auth failure or missing data structures is a STOP. Save success/denial status and timing, not credentials or rows. In staging additionally test actual authenticated connection attempts from each workload principal to both sibling DBs with appropriately scoped passfile entries; distinguish server **permission denied for database** from an authentication, DNS or TLS failure. Check other user-created databases separately.

## 3. Cutover is intentionally blocked on the workload split

**The current images/manifests cannot simply receive runtime DSNs.** `CREATE ... IF NOT EXISTS` is still DDL; pre-creating the tables does not grant schema CREATE or ownership for index creation. Never give these rights to runtime to turn a readiness probe green.

1. For `user` and `order`, the app owners must first ship an opt-in, tested path which skips startup DDL and instead checks the existing schema under the runtime identity (e.g. zero-row SELECT of required columns). Make missing/incompatible schema unready, not an in-memory fallback. Keep legacy behavior for the old deployment until this is proven. Have a separate migration job/approved release step using its own credential. Test a genuine cold start and a second replica for both services on staging.
2. For `inventory`, `deploy/charts/microservice/templates/jobs.yaml` currently feeds the **same** `secretEnv` and service account to the sync-wave **−1** migration Job, CronJob and workload. Change this in a separately reviewed integration, or replace its migration hook and reconcile job with independently credentialed jobs. Verify the rendered runtime, migration and reconcile pod specs and Secret/SA access are isolated. Provision secrets in wave −2 and run the canonical migration plus the grants before the app in wave 0. Keep missing `DATABASE_URL` a hard failure in the job wrapper; upstream inventory migration otherwise skips if unset. Do not leave a second old admin hook active or allow runtime to read the migrator Secret. Restrict service-account RBAC/Key Vault and secret mounting independently; a different key name alone is not isolation.
3. After successful verification, change the **service-specific workload reference** to the new runtime key in a separate reviewed PR, in staging first, one service per canary. Do not overwrite any old Terraform key or bump `secret_version`. Ensure env-injected DSNs reach new pods (don't assume Secret refresh restarts processes). Check known-account test login and rate limiting, synthetic inventory availability/reserve/reconcile, order create/find/idempotency with sandbox dependencies; verify readiness, independent cold restart, pool reconnects and no authorization errors. Never test a real charge or customer account. Capture baseline and post-cutover rates and owners' sign-off. Repeat deliberately for dev only when running; validate a scheduled dev resume/reconnect at the next authorized window.
4. **Rollback:** stop promotion/new migration jobs; revert routing/images and Secret references *together* to the last working version (including hook/CronJob), reconcile ExternalSecrets and roll workloads so pools reconnect. The original secrets were neither overwritten nor revoked and `shopadmin` inherits the migrator's table rights. Confirm the old pods and hooks can cold-start, login/reconcile/read/write, then assess errors and any data divergence. Expand-only migrations stay in place; do not drop tables, undo customer writes, roll back database clocks, reassign everything or rotate the shared admin as part of rollback. If separate baseline ACLs must be restored, a DBA replays only the previously captured grants. Keep the scoped logins/credentials inactive from workloads for investigation. Removal of old workload access, rotation or retiring a secret is a later explicit change after all consumers and fallback windows are accounted for.

## Staging-only recovery drill (manual, never in the role utility)

Use a separate approved, **non-production staging subscription**, isolated VNet/private DNS and a **new disposable restored server**. Record source server resource ID, staging subscription/tenant, restore timestamp/retention, approved distinct target ID/name, owner, budget, expiry, RPO/RTO goals. Require a second operator to check all IDs; **abort** for dev/prod, shared DNS, same target/source, public routes, external payment/broker egress or an uncertain subscription. Do not change any original secret, endpoint, DNS record or GitOps pointer.

Record UTC time and a synthetic order/inventory marker in staging, then restore to a chosen point using the approved Azure PITR procedure (new server only). Connect privately to the restore, with separate drill-only access and independently checked TLS name. Check consistency of the three restored DBs, grants, owned sequences, expected synthetic marker at the chosen point and DML/DDL separation. The normal runner deliberately refuses a restore's different hostname: use its **offline-generated verification SQL** in locked-down psql sessions on the independently verified restore, one block per indicated login. Test a staging-only cold start with real external effects disabled. Record measured recovery elapsed time and last consistent marker versus RTO/RPO. A failing drill is evidence, not authorization for a failover. Teardown requires separate authorization for the **new target resource ID only**; record closure. Never delete or restore over the original server.

## Local checks

```sh
python -m unittest discover -s scripts/database -p 'test_*.py' -v
# Optional engine-level rehearsal; requires a preloaded postgres:16 image and LOCAL Docker socket.
python scripts/database/test_pg16.py --disposable-local-container
```

The second command uses a new networkless container, no host port, no existing database, and no image pull. It repeats bootstrap/migration on admin-owned objects, checks denied sibling connections and real ACL denials, inserts no customer records, checks stock isn't reset, proves the old admin can still run startup DDL and intentionally injects a surplus grant to ensure verification fails. It removes only the container it created. Neither test represents an Azure, ESO, application cutover or recovery drill.
