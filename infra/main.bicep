// azure-deploy-pipeline - one environment (staging or prod) in one resource group.
//
// The template is deployed twice by the pipeline:
//   1. with containerImage = ''  -> everything except the Container App
//      (the registry must exist before an image can be pushed to it);
//   2. with containerImage set   -> the same resources plus the Container App.
// Deployments are incremental, so pass 1 never removes an app that already runs.

targetScope = 'resourceGroup'

@description('Environment name. Drives resource names and the "environment" tag.')
@allowed([
  'staging'
  'prod'
])
param environmentName string

@description('Short lowercase alphanumeric prefix used in every resource name.')
@minLength(2)
@maxLength(8)
param projectName string = 'adp'

param location string = resourceGroup().location

@description('Image to run, e.g. myacr.azurecr.io/api:<sha>. Empty skips the Container App.')
param containerImage string = ''

@description('0 lets the app scale to zero when idle.')
@minValue(0)
param minReplicas int = 0

@minValue(1)
param maxReplicas int = 1

param containerCpu string = '0.25'
param containerMemory string = '0.5Gi'

param postgresSkuName string = 'Standard_B1ms'
param postgresStorageGb int = 32
param postgresVersion string = '16'
param databaseName string = 'appdb'

param logRetentionDays int = 30

@description('Purge protection for Key Vault. Irreversible once enabled.')
param keyVaultPurgeProtection bool = false

@description('Monthly budget for this resource group, in the subscription billing currency.')
param monthlyBudget int

@description('Budget start, first day of a month (yyyy-MM-01). Do not change after the first deployment.')
param budgetStartDate string

@description('E-mail that receives budget alerts. Empty skips the budget (some offer types do not support budgets).')
param budgetContactEmail string = ''

@description('Additional tags merged into the default set.')
param extraTags object = {}

// ---------------------------------------------------------------------------

var tags = union({
  project: 'azure-deploy-pipeline'
  environment: environmentName
  managedBy: 'bicep'
  costCenter: projectName
}, extraTags)

var baseName = '${projectName}-${environmentName}'
// Deterministic per resource group: globally unique names without hardcoding.
var suffix = take(uniqueString(resourceGroup().id), 8)

module identity 'modules/identity.bicep' = {
  name: 'identity'
  params: {
    name: 'id-${baseName}'
    location: location
    tags: tags
  }
}

module monitoring 'modules/monitoring.bicep' = {
  name: 'monitoring'
  params: {
    logAnalyticsName: 'log-${baseName}'
    appInsightsName: 'appi-${baseName}'
    location: location
    tags: tags
    retentionInDays: logRetentionDays
  }
}

module registry 'modules/registry.bicep' = {
  name: 'registry'
  params: {
    name: 'acr${projectName}${environmentName}${suffix}'
    location: location
    tags: tags
    pullPrincipalId: identity.outputs.principalId
  }
}

module keyVault 'modules/keyvault.bicep' = {
  name: 'keyvault'
  params: {
    name: 'kv-${baseName}-${suffix}'
    location: location
    tags: tags
    readerPrincipalId: identity.outputs.principalId
    appInsightsName: monitoring.outputs.appInsightsName
    enablePurgeProtection: keyVaultPurgeProtection
  }
}

module postgres 'modules/postgres.bicep' = {
  name: 'postgres'
  params: {
    name: 'psql-${baseName}-${suffix}'
    location: location
    tags: tags
    skuName: postgresSkuName
    storageSizeGb: postgresStorageGb
    version: postgresVersion
    databaseName: databaseName
    adminPrincipalId: identity.outputs.principalId
    adminPrincipalName: identity.outputs.name
  }
}

module containerEnvironment 'modules/containerapp-environment.bicep' = {
  name: 'containerapp-environment'
  params: {
    name: 'cae-${baseName}'
    location: location
    tags: tags
    logAnalyticsWorkspaceId: monitoring.outputs.workspaceId
  }
}

module containerApp 'modules/containerapp.bicep' = if (!empty(containerImage)) {
  name: 'containerapp'
  params: {
    name: 'ca-${baseName}'
    location: location
    tags: tags
    environmentId: containerEnvironment.outputs.id
    image: containerImage
    registryLoginServer: registry.outputs.loginServer
    identityId: identity.outputs.id
    identityClientId: identity.outputs.clientId
    environmentName: environmentName
    databaseHost: postgres.outputs.fqdn
    databaseName: postgres.outputs.databaseName
    // With Entra authentication the PostgreSQL role is named after the identity.
    databaseUser: identity.outputs.name
    appInsightsSecretUri: keyVault.outputs.appInsightsSecretUri
    minReplicas: minReplicas
    maxReplicas: maxReplicas
    cpu: containerCpu
    memory: containerMemory
  }
}

module budget 'modules/budget.bicep' = if (!empty(budgetContactEmail)) {
  name: 'budget'
  params: {
    name: 'budget-${baseName}'
    amount: monthlyBudget
    startDate: budgetStartDate
    contactEmails: [
      budgetContactEmail
    ]
  }
}

output registryName string = registry.outputs.name
output registryLoginServer string = registry.outputs.loginServer
output keyVaultName string = keyVault.outputs.name
output postgresServerName string = postgres.outputs.name
output containerAppName string = 'ca-${baseName}'
output containerAppFqdn string = !empty(containerImage) ? containerApp!.outputs.fqdn : ''
