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

resource "azurerm_role_assignment" "ac_raw_reader" {
  scope                = azurerm_storage_container.raw.id
  role_definition_name = "Storage Blob Data Reader"
  principal_id         = azurerm_databricks_access_connector.main.identity[0].principal_id
}

resource "azurerm_role_assignment" "ac_lakehouse_contributor" {
  scope                = azurerm_storage_container.lakehouse.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_databricks_access_connector.main.identity[0].principal_id
}

resource "azurerm_role_assignment" "ac_storage_delegator" {
  scope                = azurerm_storage_account.main.id
  role_definition_name = "Storage Blob Delegator"
  principal_id         = azurerm_databricks_access_connector.main.identity[0].principal_id
}

resource "azurerm_role_assignment" "airflow_raw_contributor" {
  scope                = azurerm_storage_container.raw.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = var.airflow_sp_object_id
}