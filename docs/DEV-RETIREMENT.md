# ShopSphere dev retirement

**Status: replaced by the on-demand lab.** Dev is torn down and rebuilt with
one workflow run each: see [DEV-TEARDOWN-REBUILD.md](DEV-TEARDOWN-REBUILD.md).
The owner's retention decision is **"No dev data needed"**.

Earlier destroy runs deleted nothing: [run #8](https://github.com/ERMIASKENO/gabikujube/actions/runs/48826103306)
stopped on a stopped PostgreSQL server and [run #9](https://github.com/ERMIASKENO/gabikujube/actions/runs/48883208229)
on `prevent_destroy`. A whole-environment dev destroy now starts stopped
services and lifts the dev guards for that run only. The shared Terraform
backend (`rg-shopsphere-tfstate`) is never part of a teardown.

## Read-only group check

From a reviewed checkout, with Python 3 and Azure CLI signed in to the pinned dev subscription, use an operator identity with confirmed subscription-wide resource-group read visibility. Do not broaden access to run this check. It requires no cluster connection, state access, secret reads or running services.

```sh
python3 scripts/ops/verify_dev_retirement.py
```

| Exit | Meaning | Next action |
|---|---|---|
| `0` | **Group check complete:** both dev groups absent, shared group present. | Teardown finished. This does not certify zero cost: check Cost Management over the next days. |
| `1` | **Outstanding:** shared group present; one or both dev groups remain. | The teardown is not finished: run it again. |
| `2` | **Unverified / unsafe:** e.g. missing shared group, wrong account context, CLI error or unexpected reply. | Stop. Check the Azure sign-in and that the shared state group exists. Never read an error as deletion. |

The verifier checks the active subscription and explicitly pins each group read. It accepts only the reviewed literal `env`/`subscription_id` header in `dev.tfvars` and exact Azure CLI booleans. It does not expose raw CLI diagnostics. Do not publish IDs, state, credentials or raw operational logs in the PR.

Offline regression check (no Azure CLI, credentials or network needed):

```sh
python3 -m unittest discover -s tests/ops -p 'test_verify_dev_retirement.py' -v
```
