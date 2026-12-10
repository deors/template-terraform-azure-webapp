output "web_app_name" {
  description = "Name of the provisioned Web App, used as the resource identifier in az commands"
  value       = module.webapp.web_app_name
}

output "default_hostname" {
  description = "Azure-assigned hostname (app-<name>-<env>.azurewebsites.net) for the Web App"
  value       = module.webapp.default_hostname
}

output "app_fqdn" {
  description = "Custom hostname <app_name>.<env>.<main_domain> (empty without main_domain)"
  value       = module.webapp.app_fqdn
}

output "app_url" {
  description = "Primary application URL: https://<app_fqdn> with main_domain, otherwise the default hostname URL"
  value       = module.webapp.app_url
}

output "staging_slot_hostname" {
  description = "Hostname of the staging deployment slot, the pre-swap validation target"
  value       = module.webapp.staging_slot_hostname
}

output "managed_identity_client_id" {
  description = "Client ID of the user-assigned managed identity, for granting the app access to Azure services"
  value       = module.webapp.managed_identity_client_id
}

output "private_endpoint_ip" {
  description = "Private IP address the Private Endpoint resolves to inside the VNet"
  value       = module.webapp.private_endpoint_ip
}

output "key_vault_name" {
  description = "Name of the environment's Key Vault, holding the authentication and end-to-end test credentials"
  value       = module.keyvault.name
}

output "auth_client_id" {
  description = "Client ID of the Entra app registration users sign in to; assign users or groups to its enterprise application to grant access"
  value       = module.webapp.auth_client_id
}

output "e2e_client_id" {
  description = "Client ID of the end-to-end test client; its secret and scope are in the Key Vault (e2e-client-secret, e2e-scope)"
  value       = module.webapp.e2e_client_id
}
