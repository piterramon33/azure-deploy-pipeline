// azure-deploy-pipeline - one environment (staging or prod) in one resource group.
//
// The template is deployed three times per release by the pipeline:
//   1. containerImage = ''                    -> infrastructure only (the
//      registry must exist before an image can be pushed to it);
//   2. containerImage set, deployApp = false  -> adds the migration job, which
//      the pipeline then runs to bring the database up to date;
//   3. containerImage set, deployApp = true   -> adds the new API revision.
// Deployments are incremental, so earlier passes never remove what runs today.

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

@description('Image to run, e.g. myacr.azurecr.io/api:<sha>. Empty skips the migration job and the Container App.')
param containerImage string = ''

@description('Deploy the Container App. false deploys only the migration job, so it can run first.')
param deployApp bool = true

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

@description('E-mail that receives health alerts (HTTP 5xx, restarts). Empty: alerts fire in the portal only.')
param alertContactEmail string = ''

@description('HTTP 5xx responses in 5 minutes above which an alert fires.')
@minValue(0)
param serverErrorThreshold int = 5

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

// The API runs as this identity. In PostgreSQL it only reads and writes rows.
module identity 'modules/identity.bicep' = {
  name: 'identity'
  params: {
    name: 'id-${baseName}'
    location: location
    tags: tags
  }
}

// The migration job runs as this identity: the server's Entra administrator,
// owner of the schema. Nothing that serves traffic ever uses it.
module migratorIdentity 'modules/identity.bicep' = {
  name: 'identity-migrator'
  params: {
    name: 'id-${baseName}-migrator'
    location: location
    tags: tags
  }
}

var deployImage = !empty(containerImage)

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
    pullPrincipalIds: [
      identity.outputs.principalId
      migratorIdentity.outputs.principalId
    ]
  }
}

module keyVault 'modules/keyvault.bicep' = {
  name: 'keyvault'
  params: {
    // Key Vault names allow 24 characters: 3 + 12 + 1 + 8. The cap only
    // shortens long project names; the defaults are unchanged.
    name: 'kv-${take(baseName, 12)}-${suffix}'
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
    adminPrincipalId: migratorIdentity.outputs.principalId
    adminPrincipalName: migratorIdentity.outputs.name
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

module migrationJob 'modules/migration-job.bicep' = if (deployImage) {
  name: 'migration-job'
  params: {
    name: 'caj-${baseName}-migrate'
    location: location
    tags: tags
    environmentId: containerEnvironment.outputs.id
    image: containerImage
    registryLoginServer: registry.outputs.loginServer
    migratorIdentityId: migratorIdentity.outputs.id
    migratorClientId: migratorIdentity.outputs.clientId
    migratorName: migratorIdentity.outputs.name
    appRoleName: identity.outputs.name
    appPrincipalId: identity.outputs.principalId
    databaseHost: postgres.outputs.fqdn
    databaseName: postgres.outputs.databaseName
  }
}

module containerApp 'modules/containerapp.bicep' = if (deployImage && deployApp) {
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
    // The image tag is the git commit; /health reports it after the rollout.
    revision: last(split(containerImage, ':'))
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

module alerts 'modules/alerts.bicep' = if (deployImage && deployApp) {
  name: 'alerts'
  params: {
    namePrefix: baseName
    tags: tags
    containerAppId: containerApp!.outputs.id
    contactEmail: alertContactEmail
    serverErrorThreshold: serverErrorThreshold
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
output migrationJobName string = 'caj-${baseName}-migrate'
output containerAppFqdn string = deployImage && deployApp ? containerApp!.outputs.fqdn : ''
