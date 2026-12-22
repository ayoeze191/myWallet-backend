project     = "wallet"
environment = "dev"
location    = "uksouth"
owner       = "olabode-ezekiel"

node_vm_size         = "Standard_B2s"
node_count           = 1
node_os_disk_size_gb = 30

log_analytics_daily_quota_gb = 0.15
log_analytics_retention_days = 30

# Add your own Entra ID object ID to run kubectl from your laptop:
#   az ad signed-in-user show --query id -o tsv
cluster_admin_object_ids = []
