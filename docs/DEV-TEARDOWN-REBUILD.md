# ShopSphere dev: tear down and rebuild on demand

Dev is a practice lab. Tear it down when you stop practising, so it stops
costing money, and rebuild it when you need it again. Recorded owner decision:
**"No dev data needed"**. A teardown keeps no application data; a rebuild
starts with empty databases.

## Tear down: one workflow run

From Azure Cloud Shell, signed in to GitHub (`gh auth login`), one line:

```
gh workflow run terraform-deploy.yml --repo ERMIASKENO/gabikujube -f environment=dev -f action=destroy -f components=all -f confirm=dev
```

Or in GitHub: Actions > terraform-deploy > Run workflow, with environment
`dev`, action `destroy`, components `all`, confirm `dev`.

Follow it with `gh run watch --repo ERMIASKENO/gabikujube` (pick the run named
`destroy dev: all`). It takes roughly 30 to 60 minutes. The run:

1. starts a stopped PostgreSQL server and a stopped cluster: Azure does not
   delete their databases and node pools while they are stopped;
2. turns off, in that run's checkout only, the `prevent_destroy` guards on the
   dev PostgreSQL server, its inventory/users/orders databases, Service Bus and
   Key Vault, and lets the provider delete the dev resource group together with
   anything Azure added to it (`scripts/ci/dev-teardown.sh`). The committed
   guards do not change: staging and prod keep them, and a dev destroy of
   single components is guarded as before;
3. takes the role assignments out of the dev state without deleting them
   (`dev-teardown.sh forget-access`). The pipeline identity is a Contributor,
   which may not remove role assignments: a destroy that includes them stops
   with `AuthorizationFailed`. They all sit on resources inside the dev
   resource group;
4. plans the removal of everything else in the dev state and applies that
   saved plan: `rg-shopsphere-dev`, and through the cluster
   `rg-shopsphere-dev-nodes`.

Never touched: `rg-shopsphere-tfstate`, its storage account and the state blob
`tfstate/platform/dev.tfstate`. The rebuild uses them.

If the run stops halfway (for example while Azure is still releasing the
PostgreSQL subnet), run the same command again. It continues with what is
left.

Check the result from Cloud Shell, in any checkout of this repository:

```
python3 scripts/ops/verify_dev_retirement.py
```

`GROUP CHECK COMPLETE` means both dev resource groups are gone and the state
group is still there.

What remains afterwards:

- The Key Vault is soft-deleted for 90 days (purge protection; it is never
  purged). A deleted vault is not billed; its name stays reserved.
- The Log Analytics workspace is soft-deleted for 14 days.
- The state storage account costs a few cents a month.
- Cost Management shows usage up to the deletion for a day or two after it
  ([cost data latency](https://learn.microsoft.com/azure/cost-management-billing/costs/understand-cost-mgt-data)).
- The nightly `terraform-drift` run reports dev as missing while it is torn
  down. That issue closes after the rebuild.
- Workflows that publish images to the dev registry fail while dev is torn
  down.

## Rebuild

A rebuild creates role assignments (registry pull, Key Vault and Service Bus
access, network). The pipeline identity may not do that, so the rebuild runs
from Azure Cloud Shell with the account that built dev
(`admkenoe01@testheiway.onmicrosoft.com`: Contributor and User Access
Administrator on the subscription). In Cloud Shell (PowerShell):

1. Remove role assignments that still point into the old dev groups, if Azure
   kept any. This lists them:

   ```
   az role assignment list --all --query "[?contains(scope,'/resourceGroups/rg-shopsphere-dev') || contains(scope,'/resourcegroups/rg-shopsphere-dev')].id" -o tsv
   ```

   Only if it printed lines, delete them:

   ```
   az role assignment delete --ids (az role assignment list --all --query "[?contains(scope,'/resourceGroups/rg-shopsphere-dev') || contains(scope,'/resourcegroups/rg-shopsphere-dev')].id" -o tsv)
   ```

   Otherwise the recovered Key Vault can refuse its new assignments with
   `RoleAssignmentExists`.

2. Build dev in a fresh checkout:

   ```
   git clone https://github.com/ERMIASKENO/gabikujube.git ~/gabikujube-rebuild
   cd ~/gabikujube-rebuild
   bash scripts/ops/tf.sh dev apply all
   ```

   Terraform shows the plan and asks for `yes`. Keep the Cloud Shell tab in
   front while it runs (Cloud Shell closes idle sessions after 20 minutes). If
   the session closes, run the last line again; if Terraform then reports the
   state as locked, run
   `terraform -chdir=infra/terraform/stacks/platform force-unlock <lock ID>`
   with the ID it printed, then the last line again.

- The provider recovers the soft-deleted Key Vault of the same name
  (`recover_soft_deleted_key_vaults = true`) and writes fresh secrets.
- PostgreSQL, Redis, Service Bus, the registry and the cluster are new. The
  databases are empty and get a new password.
- Then publish the app images to the new registry, bootstrap GitOps and
  smoke-test the shop as described in `docs/RUNBOOK.md`. From Cloud Shell,
  `scripts/ops/aks-ops.sh allow-my-address` admits your address to the cluster
  API first.
- Later changes that create no role assignments deploy through the
  `terraform-deploy` workflow as before.

The first rebuild after a teardown has not been run yet. If it stops, the error
names the resource; fix that and run it again.
