# ShopSphere dev: retire the lab and bring it back

**Current decision: HOLD. Do not generate a destroy plan or execute a deletion.** The `data` module protects the PostgreSQL server, the inventory/users/orders databases and the Service Bus namespace with `prevent_destroy`; the `keyvault` module protects the vault. No supported operating path for retiring these **existing** objects has been established. A newly created disposable lab succeeding would not resolve that question. Keeping the lab costs money; this HOLD is not retirement.

**Recorded owner decision: “No dev data needed”.** No new dev application-data export or backup will be made. No restore test is required in the absence of a retention obligation. Existing legal or policy holds still apply; they do not reopen this decision. A future rebuild starts fresh from approved seeds, not old application data.

The dev operator runs the Bash examples privately from the **root of a trusted checkout**, not in a pipeline. Scope is limited to `rg-shopsphere-dev` in HeiTest and `rg-shopsphere-dev-nodes` **through its owning AKS cluster**. Never delete the node group or its children directly. Staging, production, subscription-wide objects and shared resources are excluded.

## Next step: private platform-owner change request

Use the existing inventory and group-check results; no repeat of the baseline is needed now. Copy this into the restricted change record, not a public issue:

```text
To: Platform owner — ShopSphere dev (HeiTest)
For each existing protected ID (PostgreSQL server; inventory, users and orders
databases; Service Bus namespace; Key Vault), decide: retain, or retire by a
supported method that keeps protections effective throughout. If no such method
is established, record HOLD. Retaining any of these objects rules out full teardown.
Evidence: map each Terraform address to its live ID, owner, guard and pinned
provider version. Cite official provider/service guidance and a reproducible
non-production rehearsal with equivalent protections and existing-resource history.
Document dependencies/order, locks and retention holds, state continuity, stop
points and expected final inventory. Obtain independent review against the dev IDs.
No guard changes, unprotected interval, direct deletion, state surgery, purge or
scope exception. This requests a design decision, not a plan or execution.
```

Keep assignees and evidence in the restricted record. Before any future preview, the dev operator and reviewer reconcile that evidence with the approved commit and lockfile, both dev groups (including unmanaged children), AKS `nodeResourceGroup` and the node group's `managedBy` ID. Resolve external consumers, cross-group roles and dependencies, locks, retention and scope; arrange a maintenance window and verify a dev-only freeze of deployment, start/resume, image and GitOps writers. Unknown or shared impacts keep the HOLD in place. Never bypass it by removing modules, targeting resources or force-unlocking state. Do not include secrets, raw state, provider logs or plans in tickets.

**Future identity and retained-backend check.** Use an owner-only shell and read blob **metadata only**, never its contents. Read the literal subscription from the clean reviewed `envs/dev.tfvars`, not a display name. Stop on any error or mismatch.

```bash
set -euo pipefail
repo=$(git rev-parse --show-toplevel)
stack="$repo/infra/terraform/stacks/platform"
pin=$(cd "$repo/scripts/ops" && python3 -B -c 'from verify_dev_retirement import dev_subscription; print(dev_subscription())')
test "$(az account show --query id -o tsv)" = "$pin"
test "$(az account show --query name -o tsv)" = HeiTest
rg=rg-shopsphere-tfstate; acct=stshopspheretf056836ea; container=tfstate; key=platform/dev.tfstate
expected="/subscriptions/$pin/resourceGroups/$rg/providers/Microsoft.Storage/storageAccounts/$acct"
actual=$(az storage account show --subscription "$pin" -g "$rg" -n "$acct" --query id -o tsv)
test "${actual,,}" = "${expected,,}"
test "$(az storage container exists --subscription "$pin" --auth-mode login --account-name "$acct" \
  --name "$container" --query exists -o tsv)" = true
meta=$(az storage blob show --subscription "$pin" --auth-mode login --account-name "$acct" \
  --container-name "$container" --name "$key" \
  --query '{name:name,contentLength:properties.contentLength,etag:properties.etag,modified:properties.lastModified,lease:properties.lease.status}' -o json)
python3 -B -c '
import json, sys
m = json.load(sys.stdin)
n = m["contentLength"]
if not (m["name"] == sys.argv[1] and type(n) is int and n > 0
        and m["etag"] and m["modified"] and m["lease"] == "unlocked"):
    sys.exit("HOLD: unexpected state blob metadata or active lease")
print(json.dumps(m))
' "$key" <<<"$meta"
```

Record the metadata privately and verify appropriate Entra RBAC; a positive byte count is not proof of state integrity. Resolve active writers or leases with their owners. No credentials fallback. Keep `rg-shopsphere-tfstate/stshopspheretf056836ea/tfstate/platform/dev.tfstate` **through every phase**, with `use_azuread_auth = true` and the default workspace. Never bootstrap/reset the backend, change key/workspace, migrate/copy/restore state, download state for review, or create an empty blob. Do not run `init` against an unverified backend.

## Future preview only — not authorized while HOLD is open

Proceed **only** after owners establish the supported change above, the reviewer verifies it applies to the actual dev IDs, dev-only writers are paused and ownership of every change is resolved. The offline checker is intentionally **conservative and rejecting**, not a general Azure scope verifier. Many real shapes, including AKS and subscription-level resources, are unsupported. If it rejects, stop. Have owners specify type/provider/version, canonical IDs, parent and dependency semantics, target or secondary scopes, and negative fixtures; obtain a separately reviewed, fail-closed implementation and tests. Do not ignore a HOLD, filter the JSON, drop resources, or substitute manual approval for a failing gate.

Use an exclusive new clean worktree of the approved immutable commit. Compare HEAD and `.terraform.lock.hcl` to independently approved references, verify tracked files, and reject **all** extra files (including ignored `.terraform`, overrides, auto-tfvars, partial plans and local state). Inspect the reviewed stack, provider features, module sources and inputs for side effects including purge and cascading group deletes. Use the approved Terraform 1.17.2 binary (independently verify distribution/signature or digest), provider checksums, modules, Python and shell. Use a clean, trusted session without aliases, functions, shell hooks, logging/tracing, CLI config overrides, provider mirrors/dev overrides, unexpected credential helpers or injected environment. Reject inherited Terraform options (`TF_CLI_ARGS*`, `TF_VAR_*`, workspace, data directory, logging, etc.) and Azure provider/backend overrides; **stop rather than setting/unsetting variables to force a result**. Do not use wrappers, workflow/component selectors, `-target`, `-exclude`, `-replace`, refresh suppression, lock suppression or parallel writers. Terraform JSON alone cannot prove planning mode or absence of targeting.

The following is a single **future private preview** sequence. Set `approved_commit`, `approved_lock_sha256` and `private_parent` from the independent private change record first. `private_parent` must be an absolute path on approved owner-only encrypted storage **outside the checkout**, not a shared mount, synced/public folder or CI artifact store. Start with the identity/backend checks above and repeat them if sessions change.

```bash
set -euo pipefail
umask 077
cd "$repo"
test "$(git rev-parse HEAD)" = "${approved_commit:?}"
git diff --quiet HEAD --
git diff --cached --quiet
test -z "$(git ls-files --others)"   # includes ignored files; no exclude rules
test "$(sha256sum "$stack/.terraform.lock.hcl" | cut -d' ' -f1)" = "${approved_lock_sha256:?}"
if compgen -e | grep -E '^(TF_|TERRAFORM_|ARM_|AZURE_STORAGE_)' >/dev/null; then exit 1; fi
test "$(type -t terraform)" = file
tf=$(type -P terraform)  # independently verified absolute executable
test "${tf:0:1}" = /
test "${private_parent:?}" = "$(realpath "$private_parent")"
case "$private_parent/" in "$repo/"*) exit 1;; esac
private="$private_parent/dev-retire-$approved_commit-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -m 700 -- "$private"  # must be NEW; never reuse an old plan
export TF_DATA_DIR="$private/terraform-data"
cd "$stack"
"$tf" init -input=false -lockfile=readonly -backend-config=envs/dev.backend.hcl >"$private/init.log" 2>&1
test "$("$tf" workspace show)" = default
"$tf" plan -destroy -input=false -var-file=envs/dev.tfvars -out="$private/destroy.tfplan" >"$private/plan.log" 2>&1
cd "$private"
sha256sum destroy.tfplan > destroy.sha256
"$tf" -chdir="$stack" show -json "$private/destroy.tfplan" 2>"$private/show.err" |
  python3 -BEs "$repo/scripts/ops/check_dev_destroy_plan.py" >"$private/gate.log" 2>&1
sha256sum -c destroy.sha256
```

Never expose the binary plan, JSON, terminal transcript, diagnostics, variable/state dumps or human-readable plan in public CI; do not upload them. A nonzero pipeline status, warning about targeting, drift, unknown value or any incomplete evidence means **no execution**. Inspect the private plan log and gate summary locally. The independent reviewer must also inspect `terraform show` of that **same binary** in private, checking every address, action, before-ID, projected final inventory, real group children, references, outputs, data reads and collateral effects against the signed inventory. No hidden shared/backend or out-of-scope impact is acceptable. Bind reviewed binary SHA-256, exact trusted command, timestamps, state identity/lineage and serial (private approved metadata method), backend ETag, commit, lockfile, binary/toolchain versions, scope, operator and reviewers to the restricted approval. Record the digest independently of the adjacent checksum file. Stop here: **preview is not approval to apply.**

## Future named owner execution and verification

Only the **dev operator assigned as executor** may execute, in the recorded window and with final approval of the independently recorded digest. Recheck account, group ownership, backend metadata, freeze, state freshness, checkout, tools, stored plan digest against the independent record, and successful private review. Any changed hash, stale plan, changed inventory, active writer, access uncertainty or Terraform error invalidates approval; stop and privately investigate. Never generate a replacement plan during execution. From the same initialized stack with the same private `TF_DATA_DIR`, the dev operator manually runs `"$tf" apply "$private/destroy.tfplan"` with stdout and stderr directed to an owner-only private log. Applying a saved plan **does not prompt**. Never run a bare apply/destroy, automated destroy, retry blindly or clean up leftovers by hand.

**After execution only**, run `python3 -B scripts/ops/verify_dev_retirement.py` from the reviewed checkout. It checks the subscription pin and **group presence only**: **0** = both dev groups absent and backend group present; **1** = backend group present and at least one dev group remains; **2** = unverified, including a missing backend group. AKS removes its own node group; allow reconciliation and escalate remaining children to the AKS owner.

Exit 0 does not verify the state blob, external resources or billing. Separately repeat the private Entra metadata check (ETag may change; a missing or empty blob is not expected). Reconcile final Terraform inventory, external dependencies, paused automation and retained or soft-deleted items. Check Cost Management for both dev groups and resource IDs against deletion UTC after billing ingestion and on the subsequent bill; a zero same-day view is not proof of zero cost. Close with dated evidence and expire private artifacts under the retention policy.

## Rebuild on demand — only after verified retirement

1. Obtain fresh dev rebuild approval, quota/capacity, approved code, seeds and provider versions. Keep external dev automation paused. Recheck HeiTest, both groups' expected absence, and the same retained backend/key. Initialize a clean reviewed checkout as above, default workspace, using the existing blob. If state and Azure disagree, stop; never bootstrap a replacement or import/forget objects ad hoc.
2. Check regional availability and name reservations (particularly ACR and Key Vault). **Key Vault exception:** for a same-name soft-deleted vault, coordinate supported recovery, never purge. Verify ownership and recovery settings; recovery does not restore Azure RBAC assignments or all integrations. Recreate/verify approved roles, identities, network access, secret versions and workload access before starting apps. Stop on unresolved collisions, access failures or uncertain vault ownership.
3. Obtain a fresh private **normal** full dev plan from `envs/dev.tfvars` against that same key, review and checksum-bind it separately (the destroy checker is **not** a rebuild checker). The assigned dev operator applies only the approved rebuild plan. Confirm the AKS-created node RG is owned by the new cluster. Initialize fresh databases with approved migrations and seeds; do not restore old app data, queues or volumes. Reconcile endpoints, identities, secrets and certificates privately.
4. Operator publishes approved app images to the rebuilt **dev** registry and verifies digests/pull permissions; no automatic publication or promotion. From authorized network access verify the dev cluster/context, bootstrap the reviewed dev GitOps configuration, then verify controllers, sync/health, pods, ingress/DNS/TLS and dependencies. Smoke-test storefront, inventory and a disposable user/order end to end; check database and messaging health without exposing secrets. Confirm cost tags, alerts and budget. Keep external dev schedules/redeployments paused for this on-demand lab unless separately authorized; do not affect stage/prod.

References: [Terraform destroy planning and saved plans](https://developer.hashicorp.com/terraform/cli/commands/plan), [Terraform lifecycle protections](https://developer.hashicorp.com/terraform/language/meta-arguments/lifecycle#prevent_destroy), [AzureRM backend](https://developer.hashicorp.com/terraform/language/backend/azurerm), [Key Vault recovery considerations](https://learn.microsoft.com/azure/key-vault/general/soft-delete-overview), [cost data latency](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data).
