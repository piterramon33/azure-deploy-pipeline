<#
.SYNOPSIS
    One-time setup that lets GitHub Actions deploy this project to Azure
    without any long-lived secret.

.DESCRIPTION
    Automates docs/setup.md. The script:
      1. registers the resource providers the template needs;
      2. creates one resource group per environment (staging and prod);
      3. creates a Microsoft Entra app registration + service principal;
      4. adds federated credentials (OIDC) for the GitHub repository;
      5. grants that identity access to the two resource groups only;
      6. optionally stores the IDs as GitHub secrets and creates the
         "staging" and "production" environments (needs the GitHub CLI).

    It does NOT deploy the application. The first deployment happens when
    the Deploy workflow runs after the secrets exist.

    Written for Windows PowerShell 5.1 and PowerShell 7. Safe to re-run.

.EXAMPLE
    .\scripts\bootstrap.ps1 -SubscriptionId <subscription-guid> -GitHubRepo <owner>/<repo>

.EXAMPLE
    .\scripts\bootstrap.ps1 -SubscriptionId <subscription-guid> -GitHubRepo <owner>/<repo> `
        -Location westeurope -BudgetContactEmail <you@example.com> -ConfigureGitHub
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$SubscriptionId,

    # GitHub repository in "owner/name" form.
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[^/\s]+/[^/\s]+$')]
    [string]$GitHubRepo,

    [string]$Location = 'eastus2',

    # Must match the projectName parameter of infra/main.bicep.
    [ValidatePattern('^[a-z0-9]{2,8}$')]
    [string]$ProjectName = 'adp',

    [string]$AppRegistrationName = 'github-azure-deploy-pipeline',

    # Receives the budget alerts. Leave empty to skip the budget.
    [string]$BudgetContactEmail = '',

    # Also write the GitHub secrets and create the GitHub environments.
    [switch]$ConfigureGitHub
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-Step {
    param([string]$Message)
    Write-Host ''
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Assert-LastExitCode {
    param([string]$Action)
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to $Action (exit code $LASTEXITCODE)."
    }
}

function Write-JsonFile {
    # Writes UTF-8 without a BOM: the Azure CLI rejects a BOM in @file input.
    param([string]$Path, [object]$Value)
    $json = $Value | ConvertTo-Json -Depth 10
    $encoding = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $json, $encoding)
}

# --- 0. Prerequisites -------------------------------------------------------

Write-Step 'Checking prerequisites'

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI (az) was not found. Install it from https://aka.ms/installazurecliwindows'
}
if ($ConfigureGitHub -and -not (Get-Command gh -ErrorAction SilentlyContinue)) {
    throw 'GitHub CLI (gh) was not found. Install it from https://cli.github.com or omit -ConfigureGitHub.'
}

az account set --subscription $SubscriptionId --only-show-errors
Assert-LastExitCode 'select the subscription (run "az login" first)'

$tenantId = az account show --query tenantId --output tsv
Assert-LastExitCode 'read the tenant ID'
Write-Host "Subscription selected. Tenant: $tenantId"

$environments = @(
    @{ Name = 'staging'; ResourceGroup = "rg-$ProjectName-staging"; GitHubEnvironment = 'staging' },
    @{ Name = 'prod'; ResourceGroup = "rg-$ProjectName-prod"; GitHubEnvironment = 'production' }
)

# --- 1. Resource providers --------------------------------------------------

Write-Step 'Registering resource providers'

$providers = @(
    'Microsoft.App',
    'Microsoft.ContainerRegistry',
    'Microsoft.DBforPostgreSQL',
    'Microsoft.KeyVault',
    'Microsoft.OperationalInsights',
    'Microsoft.Insights',
    'Microsoft.ManagedIdentity',
    'Microsoft.Consumption'
)
foreach ($provider in $providers) {
    az provider register --namespace $provider --only-show-errors | Out-Null
    Assert-LastExitCode "register provider $provider"
    Write-Host "  $provider"
}

# --- 2. Resource groups -----------------------------------------------------

Write-Step 'Creating resource groups'

foreach ($environment in $environments) {
    az group create `
        --name $environment.ResourceGroup `
        --location $Location `
        --tags project=azure-deploy-pipeline environment=$($environment.Name) managedBy=bootstrap `
        --only-show-errors | Out-Null
    Assert-LastExitCode "create resource group $($environment.ResourceGroup)"
    Write-Host "  $($environment.ResourceGroup) ($Location)"
}

# --- 3. App registration and service principal ------------------------------

Write-Step 'Creating the Microsoft Entra app registration'

$clientId = az ad app list --display-name $AppRegistrationName --query '[0].appId' --output tsv
Assert-LastExitCode 'query app registrations'
if ([string]::IsNullOrWhiteSpace($clientId)) {
    $clientId = az ad app create --display-name $AppRegistrationName --query appId --output tsv
    Assert-LastExitCode 'create the app registration'
    Write-Host "  created $AppRegistrationName"
}
else {
    Write-Host "  reusing existing $AppRegistrationName"
}

$principalId = az ad sp list --filter "appId eq '$clientId'" --query '[0].id' --output tsv
Assert-LastExitCode 'query service principals'
if ([string]::IsNullOrWhiteSpace($principalId)) {
    $principalId = az ad sp create --id $clientId --query id --output tsv
    Assert-LastExitCode 'create the service principal'
}

# --- 4. Federated credentials (OIDC) ----------------------------------------

Write-Step 'Adding federated credentials'

# Each subject is one exact situation in which GitHub may obtain a token.
$subjects = @(
    @{ Name = 'github-env-staging'; Subject = "repo:${GitHubRepo}:environment:staging" },
    @{ Name = 'github-env-production'; Subject = "repo:${GitHubRepo}:environment:production" },
    @{ Name = 'github-pull-request'; Subject = "repo:${GitHubRepo}:pull_request" }
)

$existingRaw = az ad app federated-credential list --id $clientId --query '[].name' --output tsv
Assert-LastExitCode 'list federated credentials'
$existing = @($existingRaw | Where-Object { $_ })

foreach ($entry in $subjects) {
    if ($existing -contains $entry.Name) {
        Write-Host "  $($entry.Name) already exists"
        continue
    }
    $file = Join-Path ([System.IO.Path]::GetTempPath()) "federated-credential-$($entry.Name).json"
    Write-JsonFile -Path $file -Value @{
        name        = $entry.Name
        issuer      = 'https://token.actions.githubusercontent.com'
        subject     = $entry.Subject
        description = 'GitHub Actions OIDC for azure-deploy-pipeline'
        audiences   = @('api://AzureADTokenExchange')
    }
    try {
        az ad app federated-credential create --id $clientId --parameters "@$file" --only-show-errors | Out-Null
        Assert-LastExitCode "create federated credential $($entry.Name)"
    }
    finally {
        Remove-Item -Path $file -ErrorAction SilentlyContinue
    }
    Write-Host "  $($entry.Subject)"
}

# --- 5. Role assignments (resource-group scope only) ------------------------

Write-Step 'Granting access to the resource groups'

# Contributor deploys resources. "Role Based Access Control Administrator" is
# needed because the template assigns AcrPull and Key Vault Secrets User to the
# workload's managed identity. Neither role is granted on the subscription.
$roles = @('Contributor', 'Role Based Access Control Administrator')

foreach ($environment in $environments) {
    $scope = "/subscriptions/$SubscriptionId/resourceGroups/$($environment.ResourceGroup)"
    foreach ($role in $roles) {
        az role assignment create `
            --assignee-object-id $principalId `
            --assignee-principal-type ServicePrincipal `
            --role $role `
            --scope $scope `
            --only-show-errors | Out-Null
        Assert-LastExitCode "assign $role on $($environment.ResourceGroup)"
        Write-Host "  $role -> $($environment.ResourceGroup)"
    }
}

# --- 6. GitHub configuration (optional) -------------------------------------

if ($ConfigureGitHub) {
    Write-Step "Configuring GitHub repository $GitHubRepo"

    $secrets = [ordered]@{
        AZURE_CLIENT_ID       = $clientId
        AZURE_TENANT_ID       = $tenantId
        AZURE_SUBSCRIPTION_ID = $SubscriptionId
    }
    if (-not [string]::IsNullOrWhiteSpace($BudgetContactEmail)) {
        $secrets['BUDGET_CONTACT_EMAIL'] = $BudgetContactEmail
    }
    foreach ($name in $secrets.Keys) {
        gh secret set $name --repo $GitHubRepo --body $secrets[$name]
        Assert-LastExitCode "set GitHub secret $name"
    }

    gh api --method PUT "repos/$GitHubRepo/environments/staging" --silent
    Assert-LastExitCode 'create the staging environment'

    # Production requires an approval from the person running this script.
    $reviewerId = gh api user --jq '.id'
    Assert-LastExitCode 'read the current GitHub user'
    $file = Join-Path ([System.IO.Path]::GetTempPath()) 'github-environment-production.json'
    Write-JsonFile -Path $file -Value @{
        reviewers = @(@{ type = 'User'; id = [int64]$reviewerId })
    }
    try {
        gh api --method PUT "repos/$GitHubRepo/environments/production" --input $file --silent
        Assert-LastExitCode 'create the production environment'
    }
    finally {
        Remove-Item -Path $file -ErrorAction SilentlyContinue
    }
    Write-Host '  secrets stored; environments "staging" and "production" ready'
}

# --- Summary ----------------------------------------------------------------

Write-Step 'Done'

if ($ConfigureGitHub) {
    Write-Host 'GitHub is configured. Push to main (or run the Deploy workflow) to deploy.'
}
else {
    Write-Host 'Add these as repository secrets (Settings > Secrets and variables > Actions):'
    Write-Host ''
    Write-Host "  AZURE_CLIENT_ID        $clientId"
    Write-Host "  AZURE_TENANT_ID        $tenantId"
    Write-Host "  AZURE_SUBSCRIPTION_ID  $SubscriptionId"
    Write-Host '  BUDGET_CONTACT_EMAIL   <address for budget alerts, optional>'
    Write-Host ''
    Write-Host 'Then create the "staging" and "production" environments and add yourself as a'
    Write-Host 'required reviewer on "production". See docs/setup.md, steps 6 and 7.'
}
