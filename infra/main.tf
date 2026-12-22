# Who is running Terraform: the GitHub Actions identity in CI, or you
# locally. Used to give that identity access to the cluster it creates.
data "azurerm_client_config" "current" {}

# ACR names and DNS labels must be unique across all of Azure, so they get a
# random suffix. It is generated once and then remembered in the state file.
resource "random_string" "suffix" {
  length  = 5
  upper   = false
  special = false
}

locals {
  name = "${var.project}-${var.environment}"

  # Every resource gets these, so cost reports can be filtered by project
  # and nobody has to guess who owns a resource.
  tags = merge({
    project     = var.project
    environment = var.environment
    owner       = var.owner
    managed_by  = "terraform"
  }, var.extra_tags)

  # The API's public hostname becomes
  # <label>.<location>.cloudapp.azure.com — a free Azure DNS name.
  api_dns_label = "${local.name}-api-${random_string.suffix.result}"
}

resource "azurerm_resource_group" "main" {
  name     = "rg-${local.name}"
  location = var.location
  tags     = local.tags
}

# ---- Container registry -----------------------------------------------------

resource "azurerm_container_registry" "main" {
  # Alphanumeric only, 5-50 chars, globally unique.
  name                = "acr${var.project}${var.environment}${random_string.suffix.result}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "Basic"

  # No shared username/password. Pushes authenticate with Entra ID (the CI
  # identity) and pulls with the AKS kubelet identity (see role assignment
  # below).
  admin_enabled = false

  tags = local.tags
}

# ---- Logging ------------------------------------------------------------------

resource "azurerm_log_analytics_workspace" "main" {
  name                = "log-${local.name}"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  sku                 = "PerGB2018"
  retention_in_days   = var.log_analytics_retention_days

  # The cost guard-rail: once this much is ingested in a day, Azure stops
  # collecting until the next day instead of billing more.
  daily_quota_gb = var.log_analytics_daily_quota_gb

  tags = local.tags
}
