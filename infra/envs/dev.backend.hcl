# Where Terraform keeps its state. Create these once by hand (see README,
# "One-time setup"), then replace the placeholders. These are names, not
# secrets — it's fine to commit them.
resource_group_name  = "<STATE_RESOURCE_GROUP>"  # e.g. rg-tfstate
storage_account_name = "<STATE_STORAGE_ACCOUNT>" # e.g. sttfstatewallet123
container_name       = "tfstate"
key                  = "wallet/dev.terraform.tfstate"

# Authenticate to the storage account with Entra ID (OIDC in CI, az login
# locally) instead of a storage access key.
use_azuread_auth = true
