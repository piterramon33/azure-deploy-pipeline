@description('Name of the user-assigned managed identity.')
param name string
param location string
param tags object

// One identity is shared by everything the workload needs to reach:
// the registry (image pull), Key Vault (secrets) and PostgreSQL (data).
resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: name
  location: location
  tags: tags
}

output id string = identity.id
output name string = identity.name
output principalId string = identity.properties.principalId
output clientId string = identity.properties.clientId
