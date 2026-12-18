variable "subscription_id" {
  description = "Azure Subscription ID"
  type        = string
}

variable "azure_region" {
  description = "Azure region for all resources (e.g. westeurope). No default — must be set explicitly to avoid accidental cross-region deployments."
  type        = string
}

variable "app_name" {
  description = "Application name (short, lowercase, no spaces)"
  type        = string
}

variable "container_image" {
  description = "Container image reference (repository/image:tag)"
  type        = string
}

variable "container_registry_url" {
  description = "Container registry URL (e.g. myregistry.azurecr.io). Leave empty for public Docker Hub images."
  type        = string
  default     = ""
}

variable "container_registry_resource_group_name" {
  description = "Resource group holding the Azure Container Registry (ACR path only). Defaults to the environment's own resource group when empty — set it for any pre-existing ACR, which will live elsewhere."
  type        = string
  default     = ""
}

variable "registry_username_secret_id" {
  description = "Resource ID of a Key Vault secret holding the registry username, for registries that authenticate with username + token (private GHCR, private Docker Hub). Set together with registry_password_secret_id, in the same vault; empty for public registries and for ACR (managed identity)."
  type        = string
  default     = ""
}

variable "registry_password_secret_id" {
  description = "Resource ID of a Key Vault secret holding the registry token, set together with registry_username_secret_id. The vault is pre-existing, in this subscription, and uses access policies; only the references enter Terraform. Empty for public registries and for ACR."
  type        = string
  default     = ""
}

variable "health_check_path" {
  description = "Path the App Service health check polls. Defaults to /health. Set to / when using a placeholder container image that has no dedicated health endpoint."
  type        = string
  default     = "/health"
}

variable "container_port" {
  description = "TCP port the application container listens on. Default 8080; use 80 for plain placeholder images."
  type        = number
  default     = 8080
}

variable "app_settings" {
  description = "Additional application settings / environment variables"
  type        = map(string)
  default     = {}
}

variable "key_vault_secrets" {
  description = "App settings resolved from the environment's Key Vault, setting name => secret name. The secrets themselves are created outside Terraform (portal, az cli, pipeline)."
  type        = map(string)
  default     = {}
}

variable "auth_admins" {
  description = "Owners of this environment's enterprise application (user principal names or object IDs); they assign and remove users in the portal. Empty means directory administrators only."
  type        = list(string)
  default     = []
}

variable "auth_enabled" {
  description = "Enforce Microsoft Entra ID sign-in on the Web App (App Service authentication). On by default; only assigned users, groups and the end-to-end test client can access the app."
  type        = bool
  default     = true
}

variable "main_domain" {
  description = "Root domain of an existing public Azure DNS zone (e.g. example.com). When set, the app is also served at <app_name>.staging.<main_domain>, resolvable only inside the VNet, with a Let's Encrypt certificate. Empty for the default *.azurewebsites.net hostname only."
  type        = string
  default     = ""
}

variable "dns_zone_resource_group_name" {
  description = "Resource group of the public DNS zone of main_domain. Empty looks the zone up by name across the subscription; set it only when that name is ambiguous."
  type        = string
  default     = ""
}

variable "acme_server_url" {
  description = "ACME directory issuing the custom hostname certificate. Defaults to Let's Encrypt production; point tests at https://acme-staging-v02.api.letsencrypt.org/directory to stay clear of production rate limits (its certificates are not publicly trusted). Changing it on an existing environment needs the acme resources replaced."
  type        = string
  default     = "https://acme-v02.api.letsencrypt.org/directory"
}
