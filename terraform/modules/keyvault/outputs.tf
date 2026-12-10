output "id" {
  description = "Resource ID of the Key Vault. Depends on the access policies so secret and certificate use in other modules never races them."
  value       = azurerm_key_vault.this.id

  depends_on = [azurerm_key_vault_access_policy.deployer, azurerm_key_vault_access_policy.app_service]
}

output "name" {
  description = "Name of the Key Vault"
  value       = azurerm_key_vault.this.name
}

output "vault_uri" {
  description = "Data-plane URI of the Key Vault"
  value       = azurerm_key_vault.this.vault_uri
}
