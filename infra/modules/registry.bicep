@minLength(5)
@maxLength(50)
param name string
param location string
param tags object

@description('Principal IDs of the managed identities that pull images.')
param pullPrincipalIds array

// Built-in role: AcrPull
var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'

resource registry 'Microsoft.ContainerRegistry/registries@2023-07-01' = {
  name: name
  location: location
  tags: tags
  sku: {
    name: 'Basic'
  }
  properties: {
    // No admin user: every caller authenticates with Microsoft Entra ID (the
    // workload identity or the pipeline's OIDC login). Anonymous pull is off by
    // default; this API version has no property for it, so none is set.
    adminUserEnabled: false
  }
}

resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for principalId in pullPrincipalIds: {
  name: guid(registry.id, principalId, acrPullRoleId)
  scope: registry
  properties: {
    principalId: principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
  }
}]

output name string = registry.name
output loginServer string = registry.properties.loginServer
