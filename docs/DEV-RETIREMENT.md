# ShopSphere dev retirement

**Status: blocked before teardown.** The requested outcome is retirement of the entire ShopSphere **dev** environment. The retention decision is **“No dev data needed”**: no new export or backup is requested. It is not approval to override lifecycle guards, retention policies or legal holds. [Run #9](https://github.com/ERMIASKENO/gabikujube/actions/runs/48883208229) stopped before apply on `prevent_destroy`; it is not evidence that anything was removed.

## What remains

Last reviewed Azure inventory (a snapshot, not an execution checklist):

| Group | Evidence | Disposition |
|---|---|---|
| `rg-shopsphere-dev` | 37 listed resources, including AKS, PostgreSQL, Redis, Service Bus, ACR, Key Vault, monitoring, networking and identities. AKS and PostgreSQL were stopped. | In scope, subject to ownership and protection review. Stopped does not mean absent or free. |
| `rg-shopsphere-dev-nodes` | 11 listed resources, including three PVC disks. | In scope as the AKS-managed node group. Account for all three disks in the supported AKS retirement route. |
| `rg-shopsphere-tfstate` | Separate group holding the shared Terraform backend. | **Preserve** the group, storage, state and access. Do not retire the repository, staging, production or unrelated HeiTest assets. |

## Operator gates

1. **Freeze dev provisioning and promotion.** Before teardown, the operator and owners must identify and hold dev-targeted Terraform applies, pending runs, image publishing to dev ACR, promotion/GitOps reconciliation, bootstrap and resume paths, including external schedules. Check pending merges and in-flight work. Record how each path stays frozen after retirement without interrupting other environments. No freeze is enacted by this change.
2. **Reconcile inventory and dependencies.** Refresh the two group inventories in the subscription pinned by [`dev.tfvars`](../infra/terraform/stacks/platform/envs/dev.tfvars). Privately record dev-only vs. shared ownership: Entra identities, federated credentials and role assignments; private DNS zone links and other networks consuming those zones; public DNS/certificate records; external integrations, monitoring and billing scopes. Review service-managed recovery windows and any holds. Do not infer ownership from a name or resource group. Keep shared or uncertain assets; obtain the owning team's decision before any cleanup.
3. **Obtain a supported retirement route.** The responsible resource/platform owner must supply and explicitly authorize a supported route for the protected assets, with exact dev scope, dependency order, stop conditions and private approval reference. Keep all lifecycle guards in force. Until this exists, leave the environment in place. A retention decision, PR approval or merge does not authorize an infrastructure run.
4. **Operator only.** Ermias reviews and merges PRs and alone performs the final authorized run and any cluster commands. Stop on a guard, scope mismatch, changed inventory, shared dependency or uncertain result; return to the owner. This record supplies no teardown command.
5. **Close on evidence.** Run the group check below after operations settle. Independently confirm the shared backend remains intact and usable with its owner; group presence is not a storage or state check. Reconcile non-group assets, dev-only DNS/federation references and delayed cost or recovery records with their owners. Clean up only explicitly authorized dev-owned items. Record UTC time, group verdict, owner sign-offs and outstanding exceptions privately. Do not declare full retirement from three group reads alone.

## Read-only group check

From a reviewed checkout, with Python 3 and Azure CLI signed in to the pinned dev subscription, use an operator identity with confirmed subscription-wide resource-group read visibility. Do not broaden access to run this check. It requires no cluster connection, state access, secret reads or running services.

```sh
python3 scripts/ops/verify_dev_retirement.py
```

| Exit | Meaning | Next action |
|---|---|---|
| `0` | **Group check complete:** both dev groups absent, shared group present. | Continue the independent closeout checks above. This does not certify external cleanup or zero cost. |
| `1` | **Outstanding:** shared group present; one or both dev groups remain. | Keep retirement open; reconcile with the responsible owner. |
| `2` | **Unverified / unsafe:** e.g. missing shared group, wrong account context, CLI error or unexpected reply. | Stop. Confirm the pin, read access and shared backend with the owner. Never interpret an error as deletion. |

The verifier checks the active subscription and explicitly pins each group read. It accepts only the reviewed literal `env`/`subscription_id` header in `dev.tfvars` and exact Azure CLI booleans. It does not expose raw CLI diagnostics. Do not publish IDs, state, credentials or raw operational logs in the PR.

Offline regression check (no Azure CLI, credentials or network needed):

```sh
python3 -m unittest discover -s tests/ops -p 'test_verify_dev_retirement.py' -v
```
