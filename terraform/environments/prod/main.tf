locals {
  environment = "prod"

  common_tags = {
    application = var.app_name
    environment = local.environment
    managed-by  = "opentofu"
    platform    = "platform-engineering"
  }
}

# ──────────────────────────────────────────────────────────────────────────────
# Resource Group
# ──────────────────────────────────────────────────────────────────────────────
resource "azurerm_resource_group" "this" {
  name     = "rg-${var.app_name}-${local.environment}"
  location = var.azure_region
  tags     = local.common_tags
}

# ──────────────────────────────────────────────────────────────────────────────
# Monitoring (Log Analytics, metric alerts)
# ──────────────────────────────────────────────────────────────────────────────
module "monitoring" {
  source = "../../modules/monitoring"

  name                         = var.app_name
  resource_group_name          = azurerm_resource_group.this.name
  location                     = var.azure_region
  environment                  = local.environment
  tags                         = local.common_tags
  log_analytics_retention_days = 90

  # Metric alerts (CPU high, memory high, no healthy instance) target the
  # resources the webapp module creates. Not circular: the webapp consumes
  # only the workspace ID, the alerts consume only webapp outputs.
  app_service_plan_id = module.webapp.service_plan_id
  web_app_id          = module.webapp.web_app_id
}

# ──────────────────────────────────────────────────────────────────────────────
# Networking
# ──────────────────────────────────────────────────────────────────────────────
module "networking" {
  source = "../../modules/networking"

  name                           = var.app_name
  resource_group_name            = azurerm_resource_group.this.name
  location                       = var.azure_region
  environment                    = local.environment
  tags                           = local.common_tags
  vnet_address_space             = ["10.30.0.0/16"]
  webapp_integration_subnet_cidr = "10.30.1.0/24"
  private_endpoint_subnet_cidr   = "10.30.2.0/24"

  # Flow-log retention follows the same 30/60/90 ladder as Log Analytics
  flow_log_retention_days = 90

  # Custom hostname: public zone lookup, plus a VNet-private zone that resolves
  # the hostname to the Private Endpoint (no public address record).
  main_domain                  = var.main_domain
  dns_zone_resource_group_name = var.dns_zone_resource_group_name
  app_dns_zone_private         = true
}

# ──────────────────────────────────────────────────────────────────────────────
# Key Vault (application secrets, authentication credentials)
# ──────────────────────────────────────────────────────────────────────────────
module "keyvault" {
  source = "../../modules/keyvault"

  name                = var.app_name
  resource_group_name = azurerm_resource_group.this.name
  location            = var.azure_region
  environment         = local.environment
  tags                = local.common_tags

  purge_protection_enabled = true

  # The custom hostname certificate is imported into this vault.
  certificate_import_enabled = var.main_domain != ""
}

# ──────────────────────────────────────────────────────────────────────────────
# Web App
# ──────────────────────────────────────────────────────────────────────────────
module "webapp" {
  source = "../../modules/webapp"

  name                = var.app_name
  resource_group_name = azurerm_resource_group.this.name
  location            = var.azure_region
  environment         = local.environment
  tags                = local.common_tags

  # Prod: zone-redundant P2v3 (minimum 3 instances for AZ redundancy)
  sku_name               = "P2v3"
  zone_balancing_enabled = true
  worker_count           = 3 # min 3 for zone redundancy and failover baseline

  container_image        = var.container_image
  container_registry_url = var.container_registry_url
  # Registry auth is selected by what the caller provides: an *.azurecr.io URL
  # with no registry secrets pulls via the managed identity (AcrPull granted
  # by the module); Key Vault secrets holding a username and its token
  # (private GHCR, Docker Hub) pull with those credentials; anything else —
  # public registries — pulls anonymously.
  container_registry_use_managed_identity = endswith(var.container_registry_url, ".azurecr.io") && var.registry_username_secret_id == "" && var.registry_password_secret_id == ""
  registry_username_secret_id             = var.registry_username_secret_id
  registry_password_secret_id             = var.registry_password_secret_id
  container_registry_resource_group_name  = var.container_registry_resource_group_name

  container_port = var.container_port
  app_settings   = var.app_settings

  # Secrets: the environment's own vault; key_vault_secrets maps settings to it.
  key_vault_enabled = true
  key_vault_id      = module.keyvault.id
  key_vault_secrets = var.key_vault_secrets

  # Authentication: Entra ID sign-in enforced by App Service; access by
  # assignment, managed by the app's owners; plus a non-interactive client
  # for end-to-end tests.
  auth_enabled = var.auth_enabled
  auth_admins  = var.auth_admins

  # Networking – VNet integration + private endpoint, public endpoint closed.
  # Production is never publicly reachable; all ingress arrives through the
  # Private Endpoint.
  virtual_network_subnet_id     = module.networking.webapp_integration_subnet_id
  private_endpoint_subnet_id    = module.networking.private_endpoint_subnet_id
  private_dns_zone_id           = module.networking.webapp_private_dns_zone_id
  public_network_access_enabled = false

  # Observability
  log_analytics_workspace_id = module.monitoring.log_analytics_workspace_id

  autoscale_enabled       = true
  autoscale_min_count     = 3 # min 3 for zone redundancy
  autoscale_default_count = 3
  autoscale_max_count     = 10

  # Scale out when either metric crosses its high threshold; scale in only
  # when CPU and memory are both below their low thresholds (Azure AND-s
  # scale-in rules).
  autoscale_cpu_high_threshold    = 70
  autoscale_cpu_low_threshold     = 30
  autoscale_memory_high_threshold = 80
  autoscale_memory_low_threshold  = 50

  # Staging slot mandatory in production for zero-downtime blue/green swaps
  deployment_slot_enabled = true

  minimum_tls_version = "1.3"
  health_check_path   = var.health_check_path

  # Custom hostname <app>.<env>.<main_domain>, resolvable only inside the VNet.
  main_domain               = var.main_domain
  public_dns_zone_id        = module.networking.public_dns_zone_id
  app_private_dns_zone_name = module.networking.app_private_dns_zone_name
}
