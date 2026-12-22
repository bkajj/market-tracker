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

resource "databricks_storage_credential" "main" {
  name = "cred_market_tracker"
  azure_managed_identity {
    access_connector_id = azurerm_databricks_access_connector.main.id
  }
}

resource "databricks_external_location" "raw" {
  name            = "raw_external"
  url             = "abfss://${azurerm_storage_container.raw.name}@${azurerm_storage_account.main.name}.dfs.core.windows.net/"
  credential_name = databricks_storage_credential.main.name
  read_only       = true
  enable_file_events = false
}

resource "databricks_external_location" "lakehouse" {
  name            = "lakehouse_external"
  url             = "abfss://${azurerm_storage_container.lakehouse.name}@${azurerm_storage_account.main.name}.dfs.core.windows.net/"
  credential_name = databricks_storage_credential.main.name
  enable_file_events = false
}

resource "databricks_service_principal" "airflow" {
  application_id        = var.airflow_sp_application_id
  display_name          = "sp-market-tracker-airflow"
  databricks_sql_access = false
  workspace_access      = true
}





resource "databricks_catalog" "market_tracker" {
  name         = "market_tracker"
  storage_root = databricks_external_location.lakehouse.url
}

resource "databricks_schema" "schemas" {
  for_each     = toset(["bronze", "silver", "gold"])
  name         = each.key
  catalog_name = databricks_catalog.market_tracker.name
  storage_root = "${databricks_catalog.market_tracker.storage_root}${each.key}"
}

resource "databricks_volume" "raw" {
  name             = "raw"
  catalog_name     = databricks_catalog.market_tracker.name
  schema_name      = databricks_schema.schemas["bronze"].name
  volume_type      = "EXTERNAL"
  storage_location = databricks_external_location.raw.url
}