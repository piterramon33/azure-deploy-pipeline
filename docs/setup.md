# Setup: connect GitHub Actions to Azure with OIDC

This guide creates the identity that the pipeline uses to deploy, **without
storing any password, client secret or certificate anywhere**. GitHub proves who
it is with a short-lived OpenID Connect (OIDC) token, and Microsoft Entra ID
exchanges that token for an Azure access token only when the request comes from
this repository, in one of the situations you explicitly allow.

All commands are for **Windows PowerShell** (5.1 or 7). Run them in one session,
top to bottom, because later steps reuse variables defined in earlier ones.

> **Shortcut.** `scripts\bootstrap.ps1` performs steps 2 to 8 for you:
>
> ```powershell
> .\scripts\bootstrap.ps1 -SubscriptionId <subscription-guid> -GitHubRepo <owner>/<repo> -ConfigureGitHub
> ```
>
> Read on if you prefer to understand and run each step yourself.

## Contents

1. [Prerequisites](#1-prerequisites)
2. [Sign in and set variables](#2-sign-in-and-set-variables)
3. [Register resource providers](#3-register-resource-providers)
4. [Create the resource groups](#4-create-the-resource-groups)
5. [Create the app registration](#5-create-the-app-registration)
6. [Add the federated credentials](#6-add-the-federated-credentials)
7. [Grant access to the resource groups](#7-grant-access-to-the-resource-groups)
8. [Configure the GitHub repository](#8-configure-the-github-repository)
9. [Run the first deployment](#9-run-the-first-deployment)
10. [Troubleshooting](#10-troubleshooting)

## 1. Prerequisites

| Requirement | Why |
| --- | --- |
| An Azure subscription where you are **Owner** (or Contributor plus User Access Administrator) | You create resource groups and role assignments. |
| Permission to create app registrations in Microsoft Entra ID | Allowed for every user by default; some organizations restrict it. |
| [Azure CLI](https://aka.ms/installazurecliwindows) 2.60 or later | Runs every `az` command below. |
| [GitHub CLI](https://cli.github.com) (optional) | Sets the secrets from the terminal. You can use the website instead. |
| Admin access to the GitHub repository | Needed to add secrets and environments. |

Check the tools:

```powershell
az version
gh --version
```

## 2. Sign in and set variables

Replace the placeholder values. Nothing here is written to the repository.

```powershell
$SubscriptionId = "<subscription-guid>"
$GitHubRepo     = "<owner>/<repo>"      # for example: octocat/azure-deploy-pipeline
$Location       = "eastus2"             # resource groups only; resources use `location` in infra/parameters/
$ProjectName    = "adp"                 # must match projectName in infra/main.bicep
$AppName        = "github-azure-deploy-pipeline"
```

```powershell
az login
az account set --subscription $SubscriptionId
$TenantId = az account show --query tenantId --output tsv
```

## 3. Register resource providers

A subscription has to opt in to each Azure service once. Registration is free.

```powershell
$providers = "Microsoft.App", "Microsoft.ContainerRegistry", "Microsoft.DBforPostgreSQL",
             "Microsoft.KeyVault", "Microsoft.OperationalInsights", "Microsoft.Insights",
             "Microsoft.ManagedIdentity", "Microsoft.Consumption"

foreach ($provider in $providers) {
    az provider register --namespace $provider
}
```

## 4. Create the resource groups

One resource group per environment. The pipeline is only ever given access to
these two groups, never to the whole subscription.

```powershell
az group create --name "rg-$ProjectName-staging" --location $Location --tags project=azure-deploy-pipeline environment=staging
az group create --name "rg-$ProjectName-prod"    --location $Location --tags project=azure-deploy-pipeline environment=prod
```

If you choose other names, store them later as the repository **variables**
`STAGING_RESOURCE_GROUP` and `PROD_RESOURCE_GROUP`.

## 5. Create the app registrations

An app registration is an identity of the pipeline; its service principal is
its presence in your tenant, the thing that roles are assigned to. There are
two: one that deploys, and a read-only one for pull requests, which run code
nobody has reviewed yet.

```powershell
$ClientId    = az ad app create --display-name $AppName --query appId --output tsv
$PrincipalId = az ad sp create --id $ClientId --query id --output tsv

$PrClientId    = az ad app create --display-name "$AppName-pr" --query appId --output tsv
$PrPrincipalId = az ad sp create --id $PrClientId --query id --output tsv
```

Do **not** create a client secret. None is needed.

## 6. Add the federated credentials

A federated credential tells Entra ID: "trust tokens issued by GitHub whose
`subject` is exactly this". The workflows produce three different subjects:

| Credential | App registration | Subject | Used by |
| --- | --- | --- | --- |
| `github-env-staging` | deploying | `repo:<owner>/<repo>:environment:staging` | Deploy and Rollback, staging |
| `github-env-production` | deploying | `repo:<owner>/<repo>:environment:production` | Deploy and Rollback, production |
| `github-pull-request` | read-only (`-pr`) | `repo:<owner>/<repo>:pull_request` | What-if on pull requests |

A job that declares `environment: staging` always gets the `environment:staging`
subject, regardless of the branch. That is why both environments are limited to
the `main` branch in step 8: otherwise a pull request could edit a workflow to
declare the environment and obtain a token for the deploying identity.

The JSON is written to a temporary file because inline JSON quoting is fragile
in Windows PowerShell.

```powershell
$credentials = @(
    @{ app = $ClientId;   name = "github-env-staging";    subject = "repo:${GitHubRepo}:environment:staging" },
    @{ app = $ClientId;   name = "github-env-production"; subject = "repo:${GitHubRepo}:environment:production" },
    @{ app = $PrClientId; name = "github-pull-request";   subject = "repo:${GitHubRepo}:pull_request" }
)

foreach ($credential in $credentials) {
    $file = Join-Path $env:TEMP "federated-credential.json"

    @{
        name      = $credential.name
        issuer    = "https://token.actions.githubusercontent.com"
        subject   = $credential.subject
        audiences = @("api://AzureADTokenExchange")
    } | ConvertTo-Json | Set-Content -Path $file -Encoding ascii

    az ad app federated-credential create --id $credential.app --parameters "@$file"
    Remove-Item $file
}
```

Verify:

```powershell
az ad app federated-credential list --id $ClientId --query "[].{name:name, subject:subject}" --output table
az ad app federated-credential list --id $PrClientId --query "[].{name:name, subject:subject}" --output table
```

GitHub can also present the subject with the owner's and repository's numeric
IDs, for example `repo:<owner>@<owner-id>/<repo>@<repo-id>:environment:staging`.
The failed login step prints the subject it presented. Add the same three
credentials in that form as well (names ending in `-ids`); `bootstrap.ps1` does
it automatically when the GitHub CLI is installed:

```powershell
$Repository = gh api "repos/$GitHubRepo" | ConvertFrom-Json
$Owner, $Repo = $GitHubRepo.Split("/")
$IdPrefix = "repo:$Owner@$($Repository.owner.id)/$Repo@$($Repository.id)"
# Repeat the loop above with these subjects:
#   github-env-staging-ids     "${IdPrefix}:environment:staging"     on $ClientId
#   github-env-production-ids  "${IdPrefix}:environment:production"  on $ClientId
#   github-pull-request-ids    "${IdPrefix}:pull_request"            on $PrClientId
```

If an earlier setup added `github-pull-request` to the deploying app
registration, delete it there:
`az ad app federated-credential delete --id $ClientId --federated-credential-id github-pull-request`.

## 7. Grant access to the resource groups

Two roles, both scoped to the two resource groups only:

- **Contributor** creates and updates the resources.
- **Role Based Access Control Administrator** is required because the Bicep
  template itself assigns roles (`AcrPull`, `Key Vault Secrets User`) to the
  application's managed identity.

```powershell
$Scopes = "staging", "prod" | ForEach-Object { "/subscriptions/$SubscriptionId/resourceGroups/rg-$ProjectName-$_" }

foreach ($scope in $Scopes) {
    foreach ($role in "Contributor", "Role Based Access Control Administrator") {
        az role assignment create --assignee-object-id $PrincipalId --assignee-principal-type ServicePrincipal --role $role --scope $scope
    }
}
```

The read-only identity gets a custom role: everything `Reader` has, plus the
two actions what-if needs. It cannot change anything, and reading resource
configuration does not reveal Key Vault or Container App secrets. The role is
defined at subscription level, so it can be found and removed by name, but it is
assigned only on the two resource groups.

```powershell
$RoleName = "What-If Reader ($ProjectName)"
$file = Join-Path $env:TEMP "what-if-reader-role.json"

@{
    Name             = $RoleName
    IsCustom         = $true
    Description      = "Reads resources and previews Bicep deployments (what-if) without write access."
    Actions          = @("*/read", "Microsoft.Resources/deployments/whatIf/action", "Microsoft.Resources/deployments/validate/action")
    NotActions       = @()
    AssignableScopes = @("/subscriptions/$SubscriptionId")
} | ConvertTo-Json | Set-Content -Path $file -Encoding ascii

az role definition create --role-definition "@$file"
Remove-Item $file

foreach ($scope in $Scopes) {
    az role assignment create --assignee-object-id $PrPrincipalId --assignee-principal-type ServicePrincipal --role $RoleName --scope $scope
}
```

A new custom role can take a minute to become assignable; if the assignment
says the role does not exist, wait and run the loop again.

## 8. Configure the GitHub repository

### Secrets

The three IDs are identifiers, not credentials: on their own they grant nothing.
They are still stored as secrets so they stay out of the repository and are
masked in logs.

```powershell
gh secret set AZURE_CLIENT_ID       --repo $GitHubRepo --body $ClientId
gh secret set AZURE_PR_CLIENT_ID    --repo $GitHubRepo --body $PrClientId
gh secret set AZURE_TENANT_ID       --repo $GitHubRepo --body $TenantId
gh secret set AZURE_SUBSCRIPTION_ID --repo $GitHubRepo --body $SubscriptionId
```

Optional, enables the budget and its e-mail alerts. Before the first deployment,
set `budgetStartDate` in both files under `infra/parameters/` to the first day
of the current month (Azure may reject a start date in a past month), and do
not change it afterwards:

```powershell
gh secret set BUDGET_CONTACT_EMAIL --repo $GitHubRepo --body "<you@example.com>"
```

Optional, sends the health alerts (HTTP 5xx, restarts) to a different address.
Without it they go to `BUDGET_CONTACT_EMAIL`:

```powershell
gh secret set ALERT_CONTACT_EMAIL --repo $GitHubRepo --body "<oncall@example.com>"
```

Without the GitHub CLI, add them under **Settings > Secrets and variables >
Actions > New repository secret**. Print the values to copy with:

```powershell
$ClientId, $PrClientId, $TenantId, $SubscriptionId
```

Until `AZURE_CLIENT_ID`, `AZURE_TENANT_ID` and `AZURE_SUBSCRIPTION_ID` all
exist, the deploy jobs are skipped on purpose; the what-if step also needs
`AZURE_PR_CLIENT_ID`.

### Environments and the manual approval

Create both environments and limit each one to the `main` branch. That limit
is what keeps the deploying identity out of reach of pull requests (step 6):

```powershell
foreach ($environment in "staging", "production") {
    gh api --method PUT "repos/$GitHubRepo/environments/$environment" `
        -F "deployment_branch_policy[protected_branches]=false" `
        -F "deployment_branch_policy[custom_branch_policies]=true"
    gh api --method POST "repos/$GitHubRepo/environments/$environment/deployment-branch-policies" `
        -f name=main -f type=branch
}
```

Then make production wait for a person. This protection rule **is** the manual
approval; without it production deploys right after staging.

1. Open **Settings > Environments > production**.
2. Enable **Required reviewers** and add yourself (and/or your team).
3. Optionally enable **Prevent self-review**.
4. Save the protection rules.

Check both under **Deployment branches and tags**: each must list `main` only.

Environment names are part of the federated credential subjects. If you rename
an environment, update the credential from step 6 too.

## 9. Run the first deployment

```powershell
gh workflow run deploy.yml --repo $GitHubRepo
gh run watch --repo $GitHubRepo
```

Or push a change to `main` that touches something other than documentation
(pushes that only change `*.md`, `docs/` or `LICENSE` are ignored on purpose).
The run:

1. repeats the CI checks;
2. deploys the infrastructure to staging, builds and pushes the image, runs
   the database migration job (which also creates the application's database
   role), deploys the app and calls `/health/ready`;
3. pauses at **Deploy to production** until a reviewer approves it.

The first run takes around 10 to 15 minutes per environment, mostly PostgreSQL.

## 10. Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| `AADSTS70021` / `AADSTS700213`: no matching federated identity record | The token subject does not match any credential. Compare the subject printed in the failed login step with step 6: repository name, environment name and letter case must match exactly. A subject with `@<number>` after the owner and repository needs the `-ids` credentials. |
| Deploy jobs show as **skipped** | One of the three `AZURE_*` secrets is missing. This is the intended safe default. |
| `AuthorizationFailed` on `Microsoft.Authorization/roleAssignments/write` | The *Role Based Access Control Administrator* assignment from step 7 is missing, or has not propagated yet (wait a minute and re-run). |
| Production deploys without asking | The `production` environment has no required reviewers (step 8). |
| `LocationIsOfferRestricted` for PostgreSQL | The region is not available to your subscription type. Recreate the resource groups in another region. |
| PostgreSQL fails with `ParameterOutOfRange`: `'Version' should be in: []` | The region offers no Flexible Server to this subscription. Set another `location` in `infra/parameters/<env>.bicepparam` (check with `az postgres flexible-server list-skus --location <region>`). |
| `MaxNumberOfGlobalEnvironmentsInSubExceeded` or `MaxNumberOfRegionalEnvironmentsInSubExceeded` | No Container Apps environment is left. Free trial subscriptions allow **one environment in the whole subscription**, so staging and production cannot both exist there. Delete an environment you no longer need (`az containerapp env list --output table`) or upgrade the subscription. **Azure preflight** stops a free-trial deployment when the other environment is in a resource group the deploying identity can read (production after staging); one in another project's resource group is invisible to it, and then only the failed deployment shows this code. |
| `ReadOnlyDisabledSubscription`, or **Azure preflight** reports the subscription is not `Enabled` | The subscription is disabled (a free trial ended or a spending limit was reached). It is read-only and its running services are stopped: a Container App can end up `Failed` with `ContainerAppNotFoundInCluster`. Reactivate the subscription in the portal, then redeploy. |
| Provisioning fails with only `DeploymentFailed` | Read the **Explain provisioning failure** step that runs after it: it walks the nested module deployments and prints the real error code, with a fix for the known ones. |
| Budget deployment fails | Some offer types (certain credit-based or sponsored subscriptions) do not support budgets. Remove the `BUDGET_CONTACT_EMAIL` secret to skip it. |
| Container App cannot pull the image or read the Key Vault secret on the very first run | Role assignments can take a few minutes to propagate. Re-run the failed job. |
| What-if on a pull request fails with `AuthorizationFailed` | The read-only identity is missing the `What-If Reader` role on that resource group, or the assignment has not propagated yet (step 7). |
| **Deploy application** reports a rollback | The new revision never reported its commit on `/health` or failed `/health/ready`, so the previous image was redeployed. Read the failed revision's console logs (Container App > Revisions, or the Log Analytics workspace), fix, and release again. |
| **Run database migrations** fails | Open the job `caj-adp-<env>-migrate` in the Azure portal, go to **Execution history** and read the console logs of the failed execution (they are also in the environment's Log Analytics workspace). A failed migration is rolled back and the running API is not changed. |
| Vault name already in use after `destroy.ps1` | The vault is soft-deleted. Purge it (`az keyvault purge --name <name>`), or for a purge-protected vault recover it with `az keyvault recover --name <name>`. |
