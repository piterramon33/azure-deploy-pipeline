<#
.SYNOPSIS
    Deletes everything this project created in Azure.

.DESCRIPTION
    For each selected environment the script:
      1. deletes the resource group (and with it every resource and the budget);
      2. purges the soft-deleted Key Vault so that it stops existing and its
         name can be reused (not possible when purge protection is enabled,
         which is the default for prod: that vault disappears by itself after
         the 7-day retention period).

    With -RemoveIdentity it also deletes the two app registrations used by
    GitHub Actions, which invalidates the federated credentials, and, with
    -Environment all, the "What-If Reader" custom role.

    Written for Windows PowerShell 5.1 and PowerShell 7.

.EXAMPLE
    .\scripts\destroy.ps1 -SubscriptionId <subscription-guid> -Environment staging

.EXAMPLE
    .\scripts\destroy.ps1 -SubscriptionId <subscription-guid> -Environment all -RemoveIdentity
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$SubscriptionId,

    [Parameter(Mandatory = $true)]
    [ValidateSet('staging', 'prod', 'all')]
    [string]$Environment,

    [ValidatePattern('^[a-z0-9]{2,8}$')]
    [string]$ProjectName = 'adp',

    [string]$AppRegistrationName = 'github-azure-deploy-pipeline',

    [string]$PullRequestAppRegistrationName = 'github-azure-deploy-pipeline-pr',

    # Also delete the Entra app registrations (and custom role) created by bootstrap.ps1.
    [switch]$RemoveIdentity,

    # Skip the interactive confirmation.
    [switch]$Force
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

if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw 'Azure CLI (az) was not found. Install it from https://aka.ms/installazurecliwindows'
}

az account set --subscription $SubscriptionId --only-show-errors
Assert-LastExitCode 'select the subscription (run "az login" first)'

if ($Environment -eq 'all') {
    $targets = @('staging', 'prod')
}
else {
    $targets = @($Environment)
}
$resourceGroups = @($targets | ForEach-Object { "rg-$ProjectName-$_" })

# --- Confirmation -----------------------------------------------------------

Write-Host ''
Write-Host 'This will permanently delete:' -ForegroundColor Yellow
foreach ($resourceGroup in $resourceGroups) {
    Write-Host "  - resource group $resourceGroup and everything in it (database included)"
}
if ($RemoveIdentity) {
    Write-Host "  - app registrations $AppRegistrationName and $PullRequestAppRegistrationName"
    if ($Environment -eq 'all') {
        Write-Host "  - custom role What-If Reader ($ProjectName)"
    }
}

if (-not $Force) {
    $answer = Read-Host 'Type "destroy" to continue'
    if ($answer -ne 'destroy') {
        Write-Host 'Cancelled. Nothing was deleted.'
        return
    }
}

# --- Resource groups and Key Vault purge ------------------------------------

foreach ($resourceGroup in $resourceGroups) {
    Write-Step "Deleting $resourceGroup"

    $exists = az group exists --name $resourceGroup
    Assert-LastExitCode "check resource group $resourceGroup"
    if ($exists -ne 'true') {
        Write-Host '  not found, skipping'
        continue
    }

    # Remember the vaults first: once the group is gone they can only be
    # found by name in the soft-deleted list.
    $vaultsRaw = az keyvault list --resource-group $resourceGroup --query '[].name' --output tsv
    Assert-LastExitCode "list key vaults in $resourceGroup"
    $vaults = @($vaultsRaw | Where-Object { $_ })

    az group delete --name $resourceGroup --yes --only-show-errors
    Assert-LastExitCode "delete resource group $resourceGroup"
    Write-Host '  resource group deleted'

    foreach ($vault in $vaults) {
        az keyvault purge --name $vault --only-show-errors
        if ($LASTEXITCODE -eq 0) {
            Write-Host "  purged key vault $vault"
        }
        else {
            Write-Warning "Could not purge key vault $vault (purge protection?). It is removed automatically after the retention period."
        }
    }
}

# --- Identity (optional) ----------------------------------------------------

if ($RemoveIdentity) {
    foreach ($name in @($AppRegistrationName, $PullRequestAppRegistrationName)) {
        Write-Step "Deleting app registration $name"

        $clientId = az ad app list --display-name $name --query '[0].appId' --output tsv
        Assert-LastExitCode 'query app registrations'
        if ([string]::IsNullOrWhiteSpace($clientId)) {
            Write-Host '  not found, skipping'
        }
        else {
            az ad app delete --id $clientId --only-show-errors
            Assert-LastExitCode "delete the app registration $name"
            Write-Host '  deleted (role assignments on deleted resource groups went with them)'
        }
    }

    # The role is assignable to both resource groups, so it goes only when both do.
    $whatIfRole = "What-If Reader ($ProjectName)"
    if ($Environment -eq 'all') {
        Write-Step "Deleting custom role $whatIfRole"
        $roleId = az role definition list --name $whatIfRole --custom-role-only true --query '[0].name' --output tsv
        Assert-LastExitCode 'query custom roles'
        if ([string]::IsNullOrWhiteSpace($roleId)) {
            Write-Host '  not found, skipping'
        }
        else {
            az role definition delete --name $whatIfRole --custom-role-only true --only-show-errors
            Assert-LastExitCode "delete custom role $whatIfRole"
            Write-Host '  deleted'
        }
    }
    else {
        Write-Host "Custom role $whatIfRole kept: the other environment may still use it."
    }
}

Write-Step 'Done'
Write-Host 'Check that nothing is left:  az group list --query "[?tags.project==''azure-deploy-pipeline''].name" -o tsv'
if ($RemoveIdentity) {
    Write-Host 'Remember to delete the AZURE_* secrets from the GitHub repository settings.'
}
