# How to tell whether a release is complete

A registry tag, service job summary, or `digest-frontend` artifact proves nothing about `inventory`. The unit of release is the **set of services requested in one run**. If one fails, sibling builds may still leave images, signatures and SBOMs in ACR. Do not deploy them, open a comparison branch from that failed run, or combine artifacts across runs.

| Entry point | Source of the expected set | Evidence required before changing Git |
| --- | --- | --- |
| `images` on `main` | `all` expands `apps/`; a comma list is trimmed, validated and de-duplicated | Successful matrix and one named digest artifact per selected service, no extras; then and only then a dev comparison branch (or a verified no-change summary) |
| CI push to `main` → `promote` → dev | CI passes the **same change-detection output used by its build matrix** | The requested set exactly matches this run's digest artifacts, after successful build, lint and any applicable platform checks; only then may the bot update dev GitOps |
| `promote` on `main` → staging / prod | Explicit service list or `all`; source is the immediately preceding environment's GitOps values | Every selected service has a valid source digest and a destination entry. Already-current digests count as satisfied; all remaining copies must verify and succeed before the GitOps PR |

An artifact is `digest-NAME/NAME.json`. Its service must match both names, its digest must be a non-placeholder SHA-256, and its tag must match the seven-character commit prefix emitted by the signing build. Artifact sets cannot be empty. An empty change detection in CI skips build/promotion; a Git promotion where all selected digests are already pinned succeeds without copying or changing Git. A blank manual selection is an error, not shorthand for `all`.

## Recover from the inventory/frontend partial run

1. After the inventory fix **and this guard** are on `main`, confirm the intended commit in GitHub. Start a **new** `images` run on `main` with `services=inventory,frontend`. Do not re-run jobs of the historical failed run: they use its old commit/workflow. This is a publish request, not permission to start dev or deploy.
2. Verify the run SHA, green status for both builds and `record`, and both immutable digest rows in the summary/branch (or the explicit no-change result). On any failure, stop. Investigate the failed job or the `missing` / `unexpected` names and repeat with a fresh run of the intended set after the fix.
3. Review both dev values in the comparison branch before separately authorizing its PR/merge. Do not use any partial branch produced by the old workflow. For an intentional one-service release, request just that service in a new run; it does not certify the other service.
4. When a later promotion is authorized, select the same services in `promote`. Staging reads dev, prod reads staging. Cosign verifies the source digest against this repository's main build-workflow identity. ORAS copies by digest with referrers and the workflow checks the destination tag resolves to the same digest. GitOps remains digest-pinned; registry side effects from failed attempts do not constitute a release.

Run the offline regression suite with `python3 scripts/tests/test_release_integrity.py` or `bats scripts/tests/release_integrity.bats`. No Azure identity or live cluster is required.
