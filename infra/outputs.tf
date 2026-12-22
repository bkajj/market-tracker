output "databricks_workspace_url" {
  value = azurerm_databricks_workspace.main.workspace_url
}

output "azure_adls_url" {
  value = azurerm_storage_account.main.primary_dfs_endpoint
}

output "databricks_ac_id" {
  value = azurerm_databricks_access_connector.main.id
}

output "airflow_sp_application_id" {
  value = var.airflow_sp_application_id
}