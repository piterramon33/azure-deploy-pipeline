param name string
param location string
param tags object

param environmentId string

@description('Full image reference, for example myacr.azurecr.io/api:<git sha>.')
param image string
param registryLoginServer string

@description('Resource ID and client ID of the user-assigned managed identity.')
param identityId string
param identityClientId string

param environmentName string

@description('Build identifier reported by /health; the pipeline waits for it after a deployment.')
param revision string
param databaseHost string
param databaseName string
param databaseUser string

@description('Version-less Key Vault secret URI holding the App Insights connection string.')
param appInsightsSecretUri string

@minValue(0)
param minReplicas int = 0
@minValue(1)
param maxReplicas int = 1

param cpu string = '0.25'
param memory string = '0.5Gi'

var containerPort = 8000

resource app 'Microsoft.App/containerApps@2024-03-01' = {
  name: name
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identityId}': {}
    }
  }
  properties: {
    environmentId: environmentId
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: containerPort
        transport: 'auto'
        allowInsecure: false
      }
      // Image pull with the managed identity: no registry username/password.
      registries: [
        {
          server: registryLoginServer
          identity: identityId
        }
      ]
      // Resolved from Key Vault at runtime with the managed identity; the
      // value never appears in the template, the pipeline or the repository.
      secrets: [
        {
          name: 'appinsights-connection-string'
          keyVaultUrl: appInsightsSecretUri
          identity: identityId
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'api'
          image: image
          resources: {
            cpu: json(cpu)
            memory: memory
          }
          env: [
            { name: 'ENVIRONMENT', value: environmentName }
            { name: 'APP_REVISION', value: revision }
            { name: 'DB_HOST', value: databaseHost }
            { name: 'DB_NAME', value: databaseName }
            { name: 'DB_USER', value: databaseUser }
            { name: 'DB_AUTH_MODE', value: 'entra' }
            { name: 'DB_SSLMODE', value: 'require' }
            // Tells the Azure SDK which user-assigned identity to use.
            { name: 'AZURE_CLIENT_ID', value: identityClientId }
            { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', secretRef: 'appinsights-connection-string' }
          ]
          probes: [
            {
              type: 'Startup'
              httpGet: { path: '/health', port: containerPort }
              periodSeconds: 5
              failureThreshold: 24
            }
            {
              type: 'Liveness'
              httpGet: { path: '/health', port: containerPort }
              periodSeconds: 30
            }
            {
              type: 'Readiness'
              httpGet: { path: '/health/ready', port: containerPort }
              periodSeconds: 15
            }
          ]
        }
      ]
      scale: {
        // minReplicas = 0 means the app costs nothing while idle.
        minReplicas: minReplicas
        maxReplicas: maxReplicas
        rules: [
          {
            name: 'http-concurrency'
            http: {
              metadata: {
                concurrentRequests: '50'
              }
            }
          }
        ]
      }
    }
  }
}

output id string = app.id
output name string = app.name
output fqdn string = app.properties.configuration.ingress.fqdn
