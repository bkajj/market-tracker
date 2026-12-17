resource "azurerm_databricks_access_connector" "main" {
  name                = "ac-market-tracker-tf"
  resource_group_name = azurerm_resource_group.main.name
  location            = azurerm_resource_group.main.location
  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_databricks_workspace" "main" {
  name                        = "dbw-market-tracker-tf"
  resource_group_name         = azurerm_resource_group.main.name
  managed_resource_group_name = "mrg-dbw-market-tracker-tf"
  location                    = azurerm_resource_group.main.location
  sku                         = "premium"
  custom_parameters {
    no_public_ip             = false
    storage_account_sku_name = "Standard_LRS"
  }
}