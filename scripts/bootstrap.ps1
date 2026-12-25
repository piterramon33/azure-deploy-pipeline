<#
.SYNOPSIS
    One-time setup that lets GitHub Actions deploy this project to Azure
    without any long-lived secret.

.DESCRIPTION
    Automates docs/setup.md. The script:
      1. registers the resource providers the template needs;
      2. creates one resource group per environment (staging and prod);
      3. creates two Microsoft Entra app registrations: one that deploys, and a
         read-only one for pull-request what-ifs;
      4. adds federated credentials (OIDC) for the GitHub repository;
      5. grants both identities access to the two resource groups only
         (the pull-request identity through a read-only custom role);
      6. optionally stores the IDs as GitHub secrets and creates the
         "staging" and "production" environments, both restricted to the main
         branch (needs the GitHub CLI).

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

    # Read-only identity used by pull requests.
    [string]$PullRequestAppRegistrationName = 'github-azure-deploy-pipeline-pr',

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

function Get-OrCreateApplication {
    # Returns @{ ClientId; PrincipalId } for an app registration and its
    # service principal, creating either one if it does not exist yet.
    param([string]$DisplayName)
    $appId = az ad app list --display-name $DisplayName --query '[0].appId' --output tsv
    Assert-LastExitCode "query app registration $DisplayName"
    if ([string]::IsNullOrWhiteSpace($appId)) {
        $appId = az ad app create --display-name $DisplayName --query appId --output tsv
        Assert-LastExitCode "create app registration $DisplayName"
        Write-Host "  created $DisplayName"
    }
    else {
        Write-Host "  reusing existing $DisplayName"
    }
    $objectId = az ad sp list --filter "appId eq '$appId'" --query '[0].id' --output tsv
    Assert-LastExitCode "query the service principal of $DisplayName"
    if ([string]::IsNullOrWhiteSpace($objectId)) {
        $objectId = az ad sp create --id $appId --query id --output tsv
        Assert-LastExitCode "create the service principal of $DisplayName"
    }
    return @{ ClientId = $appId; PrincipalId = $objectId }
}

function Add-FederatedCredential {
    param([string]$ClientId, [string]$Name, [string]$Subject)
    $existingRaw = az ad app federated-credential list --id $ClientId --query '[].name' --output tsv
    Assert-LastExitCode 'list federated credentials'
    if (@($existingRaw | Where-Object { $_ }) -contains $Name) {
        Write-Host "  $Name already exists"
        return
    }
    $file = Join-Path ([System.IO.Path]::GetTempPath()) "federated-credential-$Name.json"
    Write-JsonFile -Path $file -Value @{
        name        = $Name
        issuer      = 'https://token.actions.githubusercontent.com'
        subject     = $Subject
        description = 'GitHub Actions OIDC for azure-deploy-pipeline'
        audiences   = @('api://AzureADTokenExchange')
    }
    try {
        az ad app federated-credential create --id $ClientId --parameters "@$file" --only-show-errors | Out-Null
        Assert-LastExitCode "create federated credential $Name"
    }
    finally {
        Remove-Item -Path $file -ErrorAction SilentlyContinue
    }
    Write-Host "  $Subject"
}

function Add-RoleAssignment {
    # Retries: a custom role that was just created takes a little while to
    # become assignable.
    param([string]$PrincipalId, [string]$Role, [string]$Scope)
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        az role assignment create `
            --assignee-object-id $PrincipalId `
            --assignee-principal-type ServicePrincipal `
            --role $Role `
            --scope $Scope `
            --only-show-errors | Out-Null
        if ($LASTEXITCODE -eq 0) {
            return
        }
        Start-Sleep -Seconds 15
    }
    throw "Failed to assign $Role on $Scope."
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

# --- 3. App registrations and service principals ----------------------------

Write-Step 'Creating the Microsoft Entra app registrations'

$deployApp = Get-OrCreateApplication -DisplayName $AppRegistrationName
$clientId = $deployApp.ClientId
$principalId = $deployApp.PrincipalId

$pullRequestApp = Get-OrCreateApplication -DisplayName $PullRequestAppRegistrationName
$pullRequestClientId = $pullRequestApp.ClientId
$pullRequestPrincipalId = $pullRequestApp.PrincipalId

# --- 4. Federated credentials (OIDC) ----------------------------------------

Write-Step 'Adding federated credentials'

# Each subject is one exact situation in which GitHub may obtain a token.
# Deployments: only jobs running in a GitHub environment, which step 6
# restricts to the main branch.
Add-FederatedCredential -ClientId $clientId -Name 'github-env-staging' `
    -Subject "repo:${GitHubRepo}:environment:staging"
Add-FederatedCredential -ClientId $clientId -Name 'github-env-production' `
    -Subject "repo:${GitHubRepo}:environment:production"

# Pull requests: only the read-only identity.
Add-FederatedCredential -ClientId $pullRequestClientId -Name 'github-pull-request' `
    -Subject "repo:${GitHubRepo}:pull_request"

# GitHub may present the subject with the owner's and repository's numeric IDs
# ("repo:owner@123/name@456:..."), which survive renames. Trust that form too,
# so the login works whichever format the repository uses.
if (Get-Command gh -ErrorAction SilentlyContinue) {
    $repository = gh api "repos/$GitHubRepo" | ConvertFrom-Json
    Assert-LastExitCode "read the IDs of $GitHubRepo"
    $ownerId = $repository.owner.id
    $repoId = $repository.id
    $owner, $repo = $GitHubRepo.Split('/')
    $idPrefix = "repo:$owner@$ownerId/$repo@$repoId"
    Add-FederatedCredential -ClientId $clientId -Name 'github-env-staging-ids' `
        -Subject "${idPrefix}:environment:staging"
    Add-FederatedCredential -ClientId $clientId -Name 'github-env-production-ids' `
        -Subject "${idPrefix}:environment:production"
    Add-FederatedCredential -ClientId $pullRequestClientId -Name 'github-pull-request-ids' `
        -Subject "${idPrefix}:pull_request"
}
else {
    Write-Warning 'GitHub CLI not found: only the name-based subjects were added. See docs/setup.md, step 6.'
}

# Earlier versions of this script gave pull requests the deploying identity.
$legacyRaw = az ad app federated-credential list --id $clientId --query "[?name=='github-pull-request'].id" --output tsv
Assert-LastExitCode 'list federated credentials'
foreach ($legacyId in @($legacyRaw | Where-Object { $_ })) {
    az ad app federated-credential delete --id $clientId --federated-credential-id $legacyId --only-show-errors
    Assert-LastExitCode 'remove the pull-request credential from the deploying identity'
    Write-Host '  removed the old pull-request credential from the deploying identity'
}

# --- 5. Role assignments (resource-group scope only) ------------------------

Write-Step 'Granting access to the resource groups'

$scopes = @($environments | ForEach-Object { "/subscriptions/$SubscriptionId/resourceGroups/$($_.ResourceGroup)" })

# Contributor deploys resources. "Role Based Access Control Administrator" is
# needed because the template assigns AcrPull and Key Vault Secrets User to the
# workload's managed identities. Neither role is granted on the subscription.
foreach ($scope in $scopes) {
    foreach ($role in @('Contributor', 'Role Based Access Control Administrator')) {
        Add-RoleAssignment -PrincipalId $principalId -Role $role -Scope $scope
        Write-Host "  deploy: $role -> $($scope.Split('/')[-1])"
    }
}

# Pull requests: read everything, run what-if and validate, change nothing.
# Reading control-plane metadata does not reveal Key Vault secrets (data plane)
# or Container App secrets (a separate "list" action).
$whatIfRole = "What-If Reader ($ProjectName)"
$existingRole = az role definition list --name $whatIfRole --custom-role-only true --query '[0].roleName' --output tsv
Assert-LastExitCode 'query custom roles'
if ([string]::IsNullOrWhiteSpace($existingRole)) {
    $file = Join-Path ([System.IO.Path]::GetTempPath()) 'what-if-reader-role.json'
    Write-JsonFile -Path $file -Value @{
        Name             = $whatIfRole
        IsCustom         = $true
        Description      = 'Reads resources and previews Bicep deployments (what-if) without write access.'
        Actions          = @(
            '*/read',
            'Microsoft.Resources/deployments/whatIf/action',
            'Microsoft.Resources/deployments/validate/action'
        )
        NotActions       = @()
        # Subscription scope keeps the role findable and deletable by name;
        # it is still only assigned on the two resource groups below.
        AssignableScopes = @("/subscriptions/$SubscriptionId")
    }
    try {
        az role definition create --role-definition "@$file" --only-show-errors | Out-Null
        Assert-LastExitCode "create custom role $whatIfRole"
    }
    finally {
        Remove-Item -Path $file -ErrorAction SilentlyContinue
    }
    Write-Host "  created custom role $whatIfRole"
}
foreach ($scope in $scopes) {
    Add-RoleAssignment -PrincipalId $pullRequestPrincipalId -Role $whatIfRole -Scope $scope
    Write-Host "  pull requests: $whatIfRole -> $($scope.Split('/')[-1])"
}

# --- 6. GitHub configuration (optional) -------------------------------------

if ($ConfigureGitHub) {
    Write-Step "Configuring GitHub repository $GitHubRepo"

    $secrets = [ordered]@{
        AZURE_CLIENT_ID       = $clientId
        AZURE_PR_CLIENT_ID    = $pullRequestClientId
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

    # Both environments accept deployments from main only. Without this, a
    # pull request could declare "environment: staging" in a workflow it
    # modifies and obtain a token for the deploying identity.
    $reviewerId = gh api user --jq '.id'
    Assert-LastExitCode 'read the current GitHub user'
    foreach ($environmentName in @('staging', 'production')) {
        $settings = @{
            deployment_branch_policy = @{ protected_branches = $false; custom_branch_policies = $true }
        }
        if ($environmentName -eq 'production') {
            # Production also waits for the person running this script.
            $settings['reviewers'] = @(@{ type = 'User'; id = [int64]$reviewerId })
        }
        $file = Join-Path ([System.IO.Path]::GetTempPath()) "github-environment-$environmentName.json"
        Write-JsonFile -Path $file -Value $settings
        try {
            gh api --method PUT "repos/$GitHubRepo/environments/$environmentName" --input $file --silent
            Assert-LastExitCode "configure the $environmentName environment"
        }
        finally {
            Remove-Item -Path $file -ErrorAction SilentlyContinue
        }

        $policies = gh api "repos/$GitHubRepo/environments/$environmentName/deployment-branch-policies" | ConvertFrom-Json
        Assert-LastExitCode "read the branch policies of $environmentName"
        if (-not (@($policies.branch_policies) | Where-Object { $_.name -eq 'main' })) {
            gh api --method POST "repos/$GitHubRepo/environments/$environmentName/deployment-branch-policies" `
                -f name=main -f type=branch --silent
            Assert-LastExitCode "restrict $environmentName to main"
        }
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
    Write-Host "  AZURE_PR_CLIENT_ID     $pullRequestClientId"
    Write-Host "  AZURE_TENANT_ID        $tenantId"
    Write-Host "  AZURE_SUBSCRIPTION_ID  $SubscriptionId"
    Write-Host '  BUDGET_CONTACT_EMAIL   <address for budget alerts, optional>'
    Write-Host '  ALERT_CONTACT_EMAIL    <address for health alerts, optional; defaults to the budget address>'
    Write-Host ''
    Write-Host 'Then create the "staging" and "production" environments, limit both to the'
    Write-Host 'main branch and add yourself as a required reviewer on "production".'
    Write-Host 'See docs/setup.md, step 8.'
}
