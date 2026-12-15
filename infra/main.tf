resource "azurerm_resource_group" "main" {
  name     = "rg-market-tracker-tf"
  location = var.location
}

resource "azurerm_storage_account" "main" {
  name                     = "stmarkettrackertf"
  resource_group_name      = azurerm_resource_group.main.name
  location                 = azurerm_resource_group.main.location
  account_tier             = "Standard"
  account_replication_type = "LRS"
  is_hns_enabled           = true
}

resource "azurerm_storage_container" "raw" {
  name                  = "raw"
  storage_account_id    = azurerm_storage_account.main.id
  container_access_type = "private"
}

resource "azurerm_storage_container" "lakehouse" {
  name                  = "lakehouse"
  storage_account_id    = azurerm_storage_account.main.id
  container_access_type = "private"
}