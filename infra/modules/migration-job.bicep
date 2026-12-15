// Container Apps job that prepares the database before each release:
// runs "python -m app.migrate" from the same image as the API.
//
// It runs as the migrator identity, the server's Microsoft Entra administrator.
// That identity creates the application's PostgreSQL role, applies the Alembic
// migrations and grants the application data access only.

param name string
param location string
param tags object

param environmentId string

@description('Same image as the API; only the command differs.')
param image string
param registryLoginServer string

@description('The migrator identity: resource ID, client ID and name (= its PostgreSQL role).')
param migratorIdentityId string
param migratorClientId string
param migratorName string

@description('The application identity: name (= its PostgreSQL role) and Entra object ID.')
param appRoleName string
param appPrincipalId string

param databaseHost string
param databaseName string

resource job 'Microsoft.App/jobs@2024-03-01' = {
  name: name
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${migratorIdentityId}': {}
    }
  }
  properties: {
    environmentId: environmentId
    workloadProfileName: 'Consumption'
    configuration: {
      // Started by the pipeline (az containerapp job start), never on a schedule.
      triggerType: 'Manual'
      manualTriggerConfig: {
        parallelism: 1
        replicaCompletionCount: 1
      }
      replicaTimeout: 600
      // A failed migration is rolled back; retrying it blindly would not help.
      replicaRetryLimit: 0
      registries: [
        {
          server: registryLoginServer
          identity: migratorIdentityId
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'migrate'
          image: image
          command: [
            'python'
            '-m'
            'app.migrate'
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          env: [
            { name: 'DB_HOST', value: databaseHost }
            { name: 'DB_NAME', value: databaseName }
            { name: 'DB_USER', value: migratorName }
            { name: 'DB_AUTH_MODE', value: 'entra' }
            { name: 'DB_SSLMODE', value: 'require' }
            { name: 'AZURE_CLIENT_ID', value: migratorClientId }
            { name: 'APP_DB_ROLE', value: appRoleName }
            { name: 'APP_DB_ROLE_OBJECT_ID', value: appPrincipalId }
          ]
        }
      ]
    }
  }
}

output name string = job.name
