resource "azurerm_kubernetes_cluster" "main" {
  name                = "aks-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  dns_prefix          = local.name
  kubernetes_version  = var.kubernetes_version

  # Free tier: no charge for the control plane (no uptime SLA, which is
  # fine for a dev cluster). You pay only for the node VM, its disk, and the
  # load balancer.
  sku_tier = "Free"

  default_node_pool {
    name            = "system"
    vm_size         = var.node_vm_size
    node_count      = var.node_count
    os_disk_size_gb = var.node_os_disk_size_gb
    os_disk_type    = "Managed"

    # Lets Terraform change node pool settings that would otherwise force a
    # whole-cluster rebuild: AKS swaps in a temporary pool with this name.
    temporary_name_for_rotation = "systemtmp"

    upgrade_settings {
      # During an AKS upgrade, add one extra node (billed only while the
      # upgrade runs) so workloads have somewhere to go.
      max_surge = "1"
    }

    tags = local.tags
  }

  # "Auto" would let AKS create extra node pools by itself (Karpenter-style)
  # whenever pods don't fit — and bill every one of them. Manual keeps the
  # node count exactly what's written above. This is a cost guard-rail.
  node_provisioning_profile {
    mode = "Manual"
  }

  # The cluster's own Azure identity, managed by Azure: no service principal
  # secret to store or rotate.
  identity {
    type = "SystemAssigned"
  }

  # Who can use kubectl is decided by Azure role assignments (see below),
  # not by a kubeconfig file holding a static admin certificate. Turning off
  # local accounts removes that certificate entirely.
  local_account_disabled = true
  azure_active_directory_role_based_access_control {
    azure_rbac_enabled = true
    tenant_id          = data.azurerm_client_config.current.tenant_id
  }

  network_profile {
    # Azure CNI Overlay: pods get IPs from a private overlay range instead
    # of consuming VNet addresses. The current recommended default.
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    load_balancer_sku   = "standard"
  }

  # Container Insights: ships container logs and node/pod metrics to the
  # Log Analytics workspace, viewable under "Insights" in the portal.
  oms_agent {
    log_analytics_workspace_id      = azurerm_log_analytics_workspace.main.id
    msi_auth_for_monitoring_enabled = true
  }

  tags = local.tags
}

# ---- Role assignments ---------------------------------------------------------

# Lets the nodes pull images from our private registry. The kubelet identity
# is what the node uses when it downloads an image for a pod.
resource "azurerm_role_assignment" "aks_acr_pull" {
  scope                            = azurerm_container_registry.main.id
  role_definition_name             = "AcrPull"
  principal_id                     = azurerm_kubernetes_cluster.main.kubelet_identity[0].object_id
  skip_service_principal_aad_check = true
}

# Lets whoever runs Terraform (the GitHub Actions identity) deploy to the
# cluster — the deploy pipeline needs this for kubectl and helm.
resource "azurerm_role_assignment" "deployer_cluster_admin" {
  scope                = azurerm_kubernetes_cluster.main.id
  role_definition_name = "Azure Kubernetes Service RBAC Cluster Admin"
  principal_id         = data.azurerm_client_config.current.object_id
}

# Optional: you, from your laptop.
resource "azurerm_role_assignment" "extra_cluster_admins" {
  for_each = toset(var.cluster_admin_object_ids)

  scope                = azurerm_kubernetes_cluster.main.id
  role_definition_name = "Azure Kubernetes Service RBAC Cluster Admin"
  principal_id         = each.value
}
