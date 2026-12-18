using '../main.bicep'

// Staging: smallest footprint, a single replica that scales to zero.
// No subscription, tenant or e-mail lives in this file: deployment-specific
// values come from environment variables set by the pipeline.

param environmentName = 'staging'

// Where the resources run (the resource group's own region is only metadata).
// Not every region offers every service to every subscription; free-trial
// subscriptions, for example, may lack PostgreSQL Flexible Server in some
// regions and allow one Container Apps environment per region.
param location = 'centralus'

param containerImage = readEnvironmentVariable('CONTAINER_IMAGE', '')
// The pipeline sets DEPLOY_APP=false to deploy and run the migration job first.
param deployApp = bool(readEnvironmentVariable('DEPLOY_APP', 'true'))

param minReplicas = 0
param maxReplicas = 1
param containerCpu = '0.25'
param containerMemory = '0.5Gi'

param postgresSkuName = 'Standard_B1ms'
param postgresStorageGb = 32

param logRetentionDays = 30
param keyVaultPurgeProtection = false

param monthlyBudget = 30
param budgetStartDate = '2026-12-01'
param budgetContactEmail = readEnvironmentVariable('BUDGET_CONTACT_EMAIL', '')

param alertContactEmail = readEnvironmentVariable('ALERT_CONTACT_EMAIL', '')
param serverErrorThreshold = 10
