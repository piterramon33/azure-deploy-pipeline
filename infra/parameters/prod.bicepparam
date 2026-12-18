using '../main.bicep'

// Production: still scales to zero (this is a cost-first template), but can
// fan out to more replicas, and Key Vault purge protection is switched on.
// No subscription, tenant or e-mail lives in this file: deployment-specific
// values come from environment variables set by the pipeline.

param environmentName = 'prod'

// Where the resources run (the resource group's own region is only metadata).
// Not every region offers every service to every subscription; free-trial
// subscriptions, for example, may lack PostgreSQL Flexible Server in some
// regions and allow one Container Apps environment per region.
param location = 'westus3'

param containerImage = readEnvironmentVariable('CONTAINER_IMAGE', '')
// The pipeline sets DEPLOY_APP=false to deploy and run the migration job first.
param deployApp = bool(readEnvironmentVariable('DEPLOY_APP', 'true'))

param minReplicas = 0
param maxReplicas = 3
param containerCpu = '0.5'
param containerMemory = '1Gi'

param postgresSkuName = 'Standard_B1ms'
param postgresStorageGb = 32

param logRetentionDays = 30
param keyVaultPurgeProtection = true

param monthlyBudget = 60
param budgetStartDate = '2026-12-01'
param budgetContactEmail = readEnvironmentVariable('BUDGET_CONTACT_EMAIL', '')

param alertContactEmail = readEnvironmentVariable('ALERT_CONTACT_EMAIL', '')
param serverErrorThreshold = 5
