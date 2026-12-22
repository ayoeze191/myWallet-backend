# The deploy pipeline reads these with `terraform output`, so infra and
# deploy never disagree about names.

output "resource_group_name" {
  value = azurerm_resource_group.main.name
}

output "location" {
  value = azurerm_resource_group.main.location
}

output "aks_name" {
  value = azurerm_kubernetes_cluster.main.name
}

output "acr_name" {
  value = azurerm_container_registry.main.name
}

output "acr_login_server" {
  value = azurerm_container_registry.main.login_server
}

output "api_dns_label" {
  description = "Applied to the API's LoadBalancer Service as an annotation."
  value       = local.api_dns_label
}

output "api_url" {
  description = "Public URL of the API once deployed. Plain HTTP (no TLS yet)."
  value       = "http://${local.api_dns_label}.${azurerm_resource_group.main.location}.cloudapp.azure.com"
}

output "log_analytics_workspace_id" {
  value = azurerm_log_analytics_workspace.main.id
}

output "get_credentials_command" {
  description = "Run this locally to point kubectl at the cluster."
  value       = "az aks get-credentials -g ${azurerm_resource_group.main.name} -n ${azurerm_kubernetes_cluster.main.name} && kubelogin convert-kubeconfig -l azurecli"
}
