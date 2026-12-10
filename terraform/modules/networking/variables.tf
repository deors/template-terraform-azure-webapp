variable "name" {
  description = "Base name for all resources"
  type        = string
}

variable "resource_group_name" {
  description = "Name of the resource group"
  type        = string
}

variable "location" {
  description = "Azure region"
  type        = string
}

variable "environment" {
  description = "Environment name: dev, staging, prod"
  type        = string
  validation {
    condition     = contains(["dev", "staging", "prod"], var.environment)
    error_message = "Environment must be one of: dev, staging, prod."
  }
}

variable "tags" {
  description = "Tags to apply to all resources"
  type        = map(string)
  default     = {}
}

variable "vnet_address_space" {
  description = "Address space for the VNet (list of CIDRs)"
  type        = list(string)
  default     = ["10.0.0.0/16"]
}

variable "webapp_integration_subnet_cidr" {
  description = "CIDR for the App Service VNet integration subnet (outbound)"
  type        = string
  default     = "10.0.1.0/24"
}

variable "private_endpoint_subnet_cidr" {
  description = "CIDR for the private endpoint subnet (inbound)"
  type        = string
  default     = "10.0.2.0/24"
}

variable "flow_log_retention_days" {
  description = "Retention period in days for VNet flow logs in the dedicated storage account"
  type        = number
  default     = 90
}

variable "main_domain" {
  description = "Root domain of an existing public Azure DNS zone (e.g. example.com). Empty disables the custom hostname."
  type        = string
  default     = ""
}

variable "dns_zone_resource_group_name" {
  description = "Resource group of the public zone for main_domain. Empty looks the zone up by name across the subscription."
  type        = string
  default     = ""
}

variable "app_dns_zone_private" {
  description = "Publish the custom hostname in a private DNS zone linked to this VNet instead of the public zone (Private Endpoint–only environments)"
  type        = bool
  default     = false
}
