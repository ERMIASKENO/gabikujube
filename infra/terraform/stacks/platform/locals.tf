# Everything derived from the inputs lives here: names, tags, which components
# are switched on and the values components hand to each other.
locals {
  name = "${var.project}-${var.env}"

  # Container registry and Key Vault names are global and length-limited.
  compact       = replace(local.name, "-", "")
  global_unique = "${local.compact}${var.unique_suffix}"

  tags = merge({
    app         = var.project
    env         = var.env
    owner       = var.owner
    managed_by  = "terraform"
    repo        = var.repository
    cost_center = var.cost_center
  }, var.extra_tags)

  enabled = var.components

  # ------------------------------------------------------------------ Key Vault
  # Who may write secrets. Without a list it is whoever runs Terraform, and a
  # second operator or a pipeline then wants to move the right on every plan
  # (checks.tf warns about it).
  secret_writer_principal_ids = (
    length(var.secret_writer_principal_ids) > 0 ? var.secret_writer_principal_ids :
    tomap({ deployer = data.azurerm_client_config.current.object_id })
  )

  # ------------------------------------------------------------------------ AKS
  # A limited API server must still admit the nodes of its own cluster: they
  # reach it from the egress address of the environment (the NAT gateway), so
  # that address is added to whatever the environment lists. An empty list
  # stays empty: the API server then accepts any address.
  api_authorized_ip_ranges = (
    length(var.aks.api_authorized_ip_ranges) == 0 ? var.aks.api_authorized_ip_ranges :
    distinct(concat(var.aks.api_authorized_ip_ranges, [for ip in module.network[*].nat_public_ip : "${ip}/32"]))
  )

  # ----------------------------------------------------------------- monitoring
  create_workspace = local.enabled.monitoring && var.monitoring.existing_log_analytics_workspace_id == null

  log_analytics_workspace_id = (
    !local.enabled.monitoring ? null :
    local.create_workspace ? azurerm_log_analytics_workspace.this[0].id :
    var.monitoring.existing_log_analytics_workspace_id
  )

  # The Container insights data collection rule must live in the workspace's region.
  log_analytics_workspace_location = coalesce(var.monitoring.existing_log_analytics_workspace_location, var.location)

  # --------------------------------------------------------- workload identities
  # One managed identity per workload, federated to one Kubernetes ServiceAccount.
  # Each group only exists while the component that owns its scope is enabled.
  data_workloads = {
    order = {
      namespace       = "shop"
      service_account = "order"
      roles           = [{ role = "Azure Service Bus Data Sender", scope = one(module.data[*].order_events_topic_id) }]
    }
    notification = {
      namespace       = "shop"
      service_account = "notification"
      roles           = [{ role = "Azure Service Bus Data Receiver", scope = one(module.data[*].order_events_topic_id) }]
    }
    # KEDA add-on reads the subscription backlog to scale notification 0..N
    keda = {
      namespace       = "kube-system"
      service_account = "keda-operator"
      roles           = [{ role = "Azure Service Bus Data Owner", scope = one(module.data[*].servicebus_id) }]
    }
  }

  keyvault_workloads = {
    external-secrets = {
      namespace       = "external-secrets"
      service_account = "external-secrets"
      roles           = [{ role = "Key Vault Secrets User", scope = one(module.keyvault[*].id) }]
    }
  }

  dns_workloads = {
    cert-manager = {
      namespace       = "cert-manager"
      service_account = "cert-manager"
      roles           = [{ role = "DNS Zone Contributor", scope = var.public_dns_zone_id }]
    }
  }

  workloads = merge(
    { for name, workload in local.data_workloads : name => workload if local.enabled.data },
    { for name, workload in local.keyvault_workloads : name => workload if local.enabled.keyvault },
    { for name, workload in local.dns_workloads : name => workload if var.public_dns_zone_id != "" },
  )
}
