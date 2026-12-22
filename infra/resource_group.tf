resource "azurerm_resource_group" "main" {
  name     = "rg-market-tracker-tf"
  location = var.location
}