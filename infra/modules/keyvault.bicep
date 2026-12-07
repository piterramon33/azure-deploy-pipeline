@minLength(3)
@maxLength(24)
param name string
param location string
param tags object

@description('Principal ID of the managed identity that reads secrets.')
param readerPrincipalId string

@description('Application Insights component whose connection string is stored as a secret.')
param appInsightsName string

@description('Purge protection cannot be turned off once enabled. Keep it on for production.')
param enablePurgeProtection bool

// Built-in role: Key Vault Secrets User (read secret values only)
var secretsUserRoleId = '4633458b-17de-408a-b874-0445c86b69e6'

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: appInsightsName
}

resource vault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: name
  location: location
  tags: tags
  properties: {
    tenantId: subscription().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    // Azure RBAC instead of legacy access policies.
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 7
    // The API only accepts "true" or an omitted value.
    enablePurgeProtection: enablePurgeProtection ? true : null
    // Reachable over the internet but every request needs an Entra token and
    // an RBAC role. See the README for the private-networking upgrade path.
    publicNetworkAccess: 'Enabled'
  }
}

// The secret is written by the deployment itself (control plane), so nobody,
// not even the pipeline, needs data-plane write access to the vault.
resource appInsightsSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: vault
  name: 'appinsights-connection-string'
  tags: tags
  properties: {
    value: appInsights.properties.ConnectionString
    contentType: 'text/plain'
  }
}

resource secretsUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(vault.id, readerPrincipalId, secretsUserRoleId)
  scope: vault
  properties: {
    principalId: readerPrincipalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', secretsUserRoleId)
  }
}

output name string = vault.name
@description('Version-less URI, so the Container App always resolves the latest version.')
output appInsightsSecretUri string = '${vault.properties.vaultUri}secrets/${appInsightsSecret.name}'
