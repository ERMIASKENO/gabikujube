# Continuous validation: evaluated on every plan/apply (and the nightly drift
# job). A failed check is a warning, not an error - it tells you the
# infrastructure applied fine but something it relies on is not as expected.
check "aks_has_workload_identity" {
  assert {
    condition     = !local.enabled.aks || startswith(coalesce(one(module.aks[*].oidc_issuer_url), "missing"), "https://")
    error_message = "AKS OIDC issuer missing: workload identity federation will fail."
  }
}

# The app chart schedules pods onto nodes labelled shopsphere.io/pool=apps.
check "a_pool_carries_the_app_label" {
  assert {
    condition = !local.enabled.aks || anytrue([
      for pool in values(var.aks.user_node_pools) : lookup(pool.node_labels, "shopsphere.io/pool", "") == "apps"
    ])
    error_message = "No user node pool has the label shopsphere.io/pool=apps, so the shop services would stay Pending."
  }
}

# Revisions go out of support roughly every quarter; two revisions at once is
# the canary-upgrade state and should not last.
check "mesh_upgrade_is_not_left_half_way" {
  assert {
    condition     = !var.service_mesh.enabled || length(var.service_mesh.revisions) < 2
    error_message = "Two Istio revisions are installed (canary upgrade in progress). Move the namespaces to the new revision, then remove the old one from service_mesh.revisions."
  }
}
