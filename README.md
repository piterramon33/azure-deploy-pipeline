# azure-deploy-pipeline

A reference template that takes a containerized application to production on
Azure the way a careful team would: infrastructure as code, two environments,
passwordless authentication end to end, a gated CI/CD pipeline, a cost ceiling
and a one-command teardown.

The sample workload is deliberately small, a FastAPI service with a health
endpoint and a CRUD over PostgreSQL, so the interesting part stays in focus:
**everything around the app**.

| | |
| --- | --- |
| **App** | FastAPI, SQLAlchemy 2, PostgreSQL, pytest |
| **Runtime** | Azure Container Apps (consumption, scale to zero) |
| **Infrastructure** | Bicep, modular, one parameter file per environment |
| **Pipeline** | GitHub Actions, OIDC federation, manual approval for production |
| **Secrets in this repository** | None. No passwords, keys, tenant or subscription IDs |

## Contents

- [Architecture](#architecture)
- [Pipeline](#pipeline)
- [Repository layout](#repository-layout)
- [Run it locally](#run-it-locally)
- [Deploy it to Azure](#deploy-it-to-azure)
- [Operating it](#operating-it)
- [Security decisions](#security-decisions)
- [Estimated monthly cost](#estimated-monthly-cost)
- [Destroy everything](#destroy-everything)
- [Known trade-offs](#known-trade-offs)

## Architecture

Each environment (staging, prod) is an identical, independent copy of this
diagram in its own resource group.

```mermaid
flowchart LR
    user([Client]) -->|HTTPS| app

    subgraph rg["Resource group (one per environment)"]
        subgraph cae["Container Apps environment"]
            app["Container App<br/>FastAPI, 0..N replicas"]
            job["Migration job<br/>runs before each release"]
        end

        id{{"App identity"}}
        mid{{"Migrator identity"}}
        acr[("Container Registry<br/>Basic")]
        kv["Key Vault<br/>RBAC"]
        pg[("PostgreSQL Flexible Server<br/>Burstable B1ms, Entra auth only")]
        appi["Application Insights"]
        law[("Log Analytics<br/>workspace")]
        budget["Budget + e-mail alerts"]
    end

    app -. runs as .-> id
    id -->|AcrPull| acr
    id -->|Key Vault Secrets User| kv
    id -->|"Entra token: read/write rows only"| pg
    job -. runs as .-> mid
    mid -->|AcrPull| acr
    mid -->|"Entra admin: owns the schema"| pg
    app -->|traces, metrics, logs| appi
    appi --> law
    cae -->|console and system logs| law
    budget -. watches cost of .-> rg
    alerts["Metric alerts<br/>5xx, restarts"] -. watch .-> app
```

What each piece is for:

| Resource | Role | Notable configuration |
| --- | --- | --- |
| Container App | Runs the API | `minReplicas: 0`, HTTP autoscaling, HTTPS only, startup/liveness/readiness probes |
| Migration job | Prepares the database | Container Apps job started by the pipeline before each release; runs `python -m app.migrate` from the API image |
| App identity | The API's only credential | User-assigned; image pull, secrets, and a PostgreSQL role limited to reading and writing rows |
| Migrator identity | The migration job's credential | User-assigned; image pull and Entra administrator of PostgreSQL. Nothing that serves traffic uses it |
| Container Registry | Stores images | Admin user disabled, anonymous pull disabled |
| PostgreSQL Flexible Server | Data | Cheapest SKU (B1ms, 32 GB); password authentication disabled |
| Key Vault | Secrets | RBAC authorization; holds the Application Insights connection string |
| Log Analytics + App Insights | Observability | 30-day retention, 1 GB/day ingestion cap |
| Metric alerts + action group | Health | E-mail when the API returns HTTP 5xx or a replica keeps restarting |
| Budget | Cost guardrail | Alerts at 80 % actual and 100 % forecast |

Every taggable resource carries `project`, `environment`, `managedBy` and
`costCenter` tags, defined once in [`infra/main.bicep`](infra/main.bicep).

## Pipeline

```mermaid
flowchart TD
    pr([Pull request]) --> ci

    subgraph ci["CI (ci.yml)"]
        direction LR
        lint["Lint<br/>ruff"]
        test["Tests<br/>SQLite + PostgreSQL"]
        img["Docker build<br/>+ Trivy scan"]
        bicep["Bicep lint + build"]
        whatif["What-if<br/>staging and prod"]
        bicep --> whatif
    end

    merge([Merge to main]) --> checks["Same CI checks"]
    checks --> gate{"Azure secrets<br/>configured?"}
    gate -- no --> skip([Deploy jobs skipped])
    gate -- yes --> s1

    subgraph staging["Deploy to staging"]
        s1["OIDC login"] --> s2["Bicep: infrastructure"]
        s2 --> s3["Build image, push to ACR"]
        s3 --> s3a["Bicep: migration job"]
        s3a --> s3b["Run migrations<br/>(job must succeed)"]
        s3b --> s4["Bicep: Container App"]
        s4 --> s5["Wait for the new revision,<br/>/health/ready; else roll back"]
    end

    s5 --> approval{{"Manual approval<br/>(required reviewers)"}}
    approval --> p1

    subgraph production["Deploy to production"]
        p1["OIDC login"] --> p2["Bicep: infrastructure"]
        p2 --> p3["Promote the staging image<br/>(az acr import, no rebuild)"]
        p3 --> p3a["Bicep: migration job"]
        p3a --> p3b["Run migrations<br/>(job must succeed)"]
        p3b --> p4["Bicep: Container App"]
        p4 --> p5["Wait for the new revision,<br/>/health/ready; else roll back"]
    end
```

| Trigger | What runs |
| --- | --- |
| Pull request | Lint, tests, Docker build with a Trivy vulnerability scan, `bicep lint` + `bicep build`, and a `what-if` against both environments posted to the job summary, run with a read-only identity. CodeQL analyzes the Python code and the workflows in a separate workflow |
| Push to `main` | The same checks, then build, push and deploy to staging |
| After staging succeeds | Production waits for an approval, then receives the *same image* that passed staging |
| Manual: **Rollback** | Redeploys an earlier release to staging or production (production still needs an approval) |

**Safe by default.** Until the repository secrets exist, a `gate` job reports
"not configured" and both deploy jobs are *skipped*, not failed. The what-if
step skips the same way, so lint, tests and `bicep build` work on a fresh fork.

**Why Bicep runs three times per environment.** A registry has to exist before
an image can be pushed to it, and the database has to be migrated before the new
API version starts. So each release deploys the same template in three passes:

1. infrastructure only (`containerImage` empty);
2. the migration job (`deployApp = false`), which the pipeline then starts and
   waits for. If it fails, the release stops and the running API is untouched;
3. the new API revision (`deployApp = true`).

Deployments are incremental, so earlier passes never touch what is already
running. A useful side effect: role assignments have minutes to propagate before
anything needs them.

## Repository layout

```text
app/                    FastAPI service (config, database, models, routes)
  migrate.py            Migration entry point: role, Alembic upgrade, grants
  migrations/           Alembic environment and versioned migrations
alembic.ini             Alembic CLI settings, for writing new migrations
tests/                  pytest suite; SQLite by default, PostgreSQL in CI
Dockerfile              Multi-stage build, non-root runtime image
docker-compose.yml      PostgreSQL, a one-shot migration step and the API
infra/
  main.bicep            Composition root for one environment
  modules/              identity, monitoring, registry, keyvault, postgres,
                        containerapp-environment, containerapp,
                        migration-job, alerts, budget
  parameters/           staging.bicepparam, prod.bicepparam
requirements*.in        Direct dependencies; requirements*.txt are the generated lockfiles
.github/workflows/      ci.yml (PR checks), deploy.yml (staging -> production),
                        rollback.yml (manual), codeql.yml (static analysis)
.github/scripts/        deploy-app.sh: deploy, verify and roll back the API
                        smoke-test.sh: end-to-end HTTP checks of a running API
                        azure-preflight.sh, explain-deployment-failure.sh
                        tests/test-scripts.sh: tests for both, with a fake az
                        tests/test-deploy-app.sh: release and rollback tests
.github/dependabot.yml  Automated dependency updates
scripts/                bootstrap.ps1, destroy.ps1 (Windows PowerShell)
docs/setup.md           OIDC and federated credential walkthrough
```

## Run it locally

Requirements: Docker Desktop. All commands are for Windows PowerShell.

```powershell
Copy-Item .env.example .env
docker compose up --build
```

Compose starts PostgreSQL, then a one-shot `migrate` service that applies the
Alembic migrations, and only when it succeeds the API.

```powershell
Invoke-RestMethod http://localhost:8000/health

Invoke-RestMethod http://localhost:8000/items -Method Post -ContentType "application/json" `
    -Body '{"name": "Widget", "description": "First item", "price": 9.99}'

Invoke-RestMethod http://localhost:8000/items
```

Interactive API documentation is served at <http://localhost:8000/docs>.

| Method | Path | Description |
| --- | --- | --- |
| `GET` | `/health` | Liveness; does not touch the database |
| `GET` | `/health/ready` | Readiness; runs `SELECT 1` |
| `POST` | `/items` | Create an item |
| `GET` | `/items?limit=&offset=` | List items |
| `GET` | `/items/{id}` | Read one item |
| `PATCH` | `/items/{id}` | Partial update |
| `DELETE` | `/items/{id}` | Delete |

### Tests and lint

By default the tests use in-memory SQLite, so they need neither Docker nor
PostgreSQL. The schema is always built by the real Alembic migrations.

```powershell
python -m venv .venv
.\.venv\Scripts\Activate.ps1
pip install -r requirements-dev.txt

pytest
ruff check .
ruff format --check .
```

CI runs the suite a second time against PostgreSQL 16, the same major version
as Azure. To do the same locally, point `TEST_DATABASE_URL` at an empty database
you can throw away:

```powershell
$env:TEST_DATABASE_URL = "postgresql+psycopg://<user>:<password>@localhost:5432/<database>"
pytest
```

Against PostgreSQL the suite also checks that the models match the migrations,
that migrations downgrade and upgrade cleanly, and it sends every API request
as a role holding only the grants the application gets in Azure. Tests confirm
that role cannot create, alter or drop tables.

The password in `.env.example` belongs to the throwaway local PostgreSQL
container only. Nothing in Azure uses it, or any other password.

### Changing the database schema

Change the models in `app/models.py`, then generate a migration against a
database that is at the latest revision (the compose stack works), review it,
and commit it:

```powershell
docker compose up -d db migrate
$env:DB_PASSWORD = "<POSTGRES_PASSWORD from .env>"
alembic revision --autogenerate -m "describe the change"
```

The next release applies it automatically through the migration job.
CI fails if a model changes without a migration.

### Updating dependencies

`requirements.in` and `requirements-dev.in` list the direct dependencies as
version ranges. `requirements.txt` and `requirements-dev.txt` are generated
from them and pin every package, including transitive ones, so the image and
CI install exactly the same versions every time. Do not edit the `.txt` files
by hand; Dependabot opens pull requests to keep them current.

To regenerate them after changing a `.in` file:

```powershell
pip install uv
uv pip compile --universal --python-version 3.13 requirements.in -o requirements.txt
uv pip compile --universal --python-version 3.13 requirements-dev.in -c requirements.txt -o requirements-dev.txt
```

## Deploy it to Azure

1. Fork or clone this repository.
2. Follow [docs/setup.md](docs/setup.md), or run the script that automates it:

   ```powershell
   az login
   .\scripts\bootstrap.ps1 -SubscriptionId <subscription-guid> -GitHubRepo <owner>/<repo> -ConfigureGitHub
   ```

3. Confirm that the `production` environment has **required reviewers**
   (Settings > Environments). That rule is the manual approval. Both
   environments should also be limited to the `main` branch.
4. Push to `main`, or start the **Deploy** workflow manually.

`bootstrap.ps1` creates the resource groups, the two app registrations
(deploying and read-only), the federated credentials and the role assignments.
It never deploys the app.

Configuration the pipeline reads:

| Name | Kind | Required | Purpose |
| --- | --- | --- | --- |
| `AZURE_CLIENT_ID` | Secret | Yes | Client ID of the deploying app registration |
| `AZURE_PR_CLIENT_ID` | Secret | No | Client ID of the read-only app registration; enables what-if on pull requests |
| `AZURE_TENANT_ID` | Secret | Yes | Microsoft Entra tenant ID |
| `AZURE_SUBSCRIPTION_ID` | Secret | Yes | Target subscription |
| `BUDGET_CONTACT_EMAIL` | Secret | No | Enables the budget and receives its alerts |
| `ALERT_CONTACT_EMAIL` | Secret | No | Receives the health alerts; defaults to `BUDGET_CONTACT_EMAIL` |
| `STAGING_RESOURCE_GROUP` | Variable | No | Defaults to `rg-adp-staging` |
| `PROD_RESOURCE_GROUP` | Variable | No | Defaults to `rg-adp-prod` |

Per-environment settings live in
[`infra/parameters/`](infra/parameters): region (staging in Central US,
production in West US 3), replicas, CPU and memory, database SKU, log
retention, purge protection and the budget amount. Not every region offers
PostgreSQL Flexible Server to every subscription: list what a region offers with
`az postgres flexible-server list-skus --location <region>` before changing it.

## Operating it

### Health alerts

Two metric alerts watch the Container App, on platform metrics that cost
nothing to collect ([`infra/modules/alerts.bicep`](infra/modules/alerts.bicep)):

| Alert | Fires when | Severity |
| --- | --- | --- |
| `alert-adp-<env>-5xx` | More HTTP 5xx responses in 5 minutes than `serverErrorThreshold` (10 in staging, 5 in prod) | 1 |
| `alert-adp-<env>-restarts` | A live replica has restarted more than twice since it started: a crash loop or a failing liveness probe. The metric is cumulative per replica, so the alert stays active until that replica is replaced (next revision or scale-in) | 2 |

They e-mail `ALERT_CONTACT_EMAIL`, or the budget address when that is not set.
Without either, the alerts still fire and show under **Monitor > Alerts**. An
app scaled to zero sends no metrics, so idle periods never alert. Both resolve
by themselves once the condition clears.

### Automatic rollback

In single-revision mode the previous revision keeps answering until the new one
is ready, so a plain smoke test could pass against the old version. The deploy
step ([`.github/scripts/deploy-app.sh`](.github/scripts/deploy-app.sh)) waits
until `/health` reports the commit being released, then calls `/health/ready`
and runs the smoke test
([`.github/scripts/smoke-test.sh`](.github/scripts/smoke-test.sh)) against
that revision: reads, a rejected invalid payload, and in staging a full
create/read/update/delete cycle on one throwaway item (production only reads).
If the deployment or any check fails, it redeploys the image that was running
before and still fails the job, so a broken release never stays live and never
goes unnoticed. CI runs the same smoke test against the `docker compose` stack,
then runs `deploy-app.sh` itself against that stack with a fake `az`
([`tests/test-deploy-app.sh`](.github/scripts/tests/test-deploy-app.sh)): a
healthy release, and a rollback after a failed deployment, a failed smoke test
or a revision that never answers.

### Before and after provisioning

Two failure modes only show up half way through a first deployment, so the
pipeline checks for them up front.
[`azure-preflight.sh`](.github/scripts/azure-preflight.sh) stops the job before
anything is created when the subscription is not `Enabled` (an ended free trial
makes it read-only and stops what is running) or the resource group is
missing. The Container Apps environment limit (a free trial allows one in the
whole subscription) is checked on a best-effort basis: the deploying identity
only sees its own resource groups, so it catches production-after-staging but
not an environment owned by another project. When provisioning still fails,
[`explain-deployment-failure.sh`](.github/scripts/explain-deployment-failure.sh)
replaces the generic `DeploymentFailed` with the error code of the module that
failed and the fix for the known ones. Both are tested in CI against a fake
`az` ([`tests/test-scripts.sh`](.github/scripts/tests/test-scripts.sh)).

### Manual rollback

To go back to an earlier release, for example after a bug that the health
checks did not catch, run the **Rollback** workflow from `main`
(Actions > Rollback > Run workflow) with the environment and the full commit
SHA of the release, or from the terminal:

```powershell
gh workflow run rollback.yml --repo <owner>/<repo> -f environment=production -f revision=<full-commit-sha>
```

The image must already be in that environment's registry: every release tag is
kept. The rollback redeploys the API only and **never runs migrations**, so the
database stays at the newer schema. That is safe only because migrations are
backward compatible (expand first, contract in a later release). A rollback to
production needs the same approval as a deployment.

Rollback shares the Deploy workflow's concurrency group, so the two never run
at the same time. A Deploy run that is waiting for the production approval
holds that group: reject or cancel it first, or the rollback waits behind it.

## Security decisions

**No long-lived credentials anywhere.**

- *GitHub to Azure*: OpenID Connect with federated credentials. There is no
  client secret to leak or rotate; tokens live for minutes and are only issued
  to this repository for the `staging` environment, the `production`
  environment or a pull request.
- *App to registry*: the managed identity holds `AcrPull`. The registry's admin
  user is disabled.
- *App to database*: PostgreSQL has password authentication **disabled**. The
  app requests a Microsoft Entra token with its managed identity and presents
  it as the password on each new connection
  ([`app/database.py`](app/database.py)). The server has no admin password.
- *Two database identities*: the Entra administrator of PostgreSQL is a
  separate *migrator* identity, used only by the migration job. It owns the
  schema, creates the application's role and grants it `SELECT`, `INSERT`,
  `UPDATE` and `DELETE` ([`app/migrate.py`](app/migrate.py)). The API's
  identity cannot create, alter or drop tables, or read the migration history,
  so a compromised API cannot change the schema.
- *App to Key Vault*: Container Apps resolves the secret reference with the
  managed identity, which holds `Key Vault Secrets User` (read-only).

**Least privilege.**

- The pipeline identity has `Contributor` and `Role Based Access Control
  Administrator` on the two resource groups, and nothing on the subscription.
- Pull requests use a second, read-only identity: a custom role with `*/read`
  plus `deployments/whatIf` and `deployments/validate`, and what-if runs with
  `--validation-level ProviderNoRbac`. Code under review can preview changes
  but cannot deploy or modify anything (see *Known trade-offs* for what it can
  read).
- The deploying identity trusts only jobs in the `staging` and `production`
  GitHub environments, and both environments accept the `main` branch only.
  A pull request that edits a workflow to claim an environment is refused.
- Key Vault uses Azure RBAC rather than access policies. Secrets are written by
  the ARM deployment, so not even the pipeline has data-plane write access.
- Workflows declare `permissions: contents: read`; only the jobs that log in to
  Azure add `id-token: write`.
- The container runs as a non-root user from a multi-stage image with no build
  tooling in the final layer.

**Controlled promotion.**

- Production is a GitHub environment protected by required reviewers.
- Production does not rebuild: it imports the exact image that passed staging.
- Deployments are serialized (`concurrency`) and never cancelled midway.
- Pull requests from forks receive no secrets, so they cannot reach Azure.

**Supply chain.**

- Python dependencies are fully pinned in generated lockfiles, so a build
  never picks up an unreviewed release.
- Every GitHub Action is pinned to a commit SHA rather than a mutable tag.
- Dependabot proposes updates for Python packages, actions and base images.
- CI scans the built image with Trivy and fails on fixable HIGH or CRITICAL
  vulnerabilities; CodeQL analyzes the Python code and the workflows.
- Secret scanning with push protection is enabled on the repository, and
  `main` only accepts changes through pull requests that pass CI.

**Nothing sensitive in Git.**

- No subscription, tenant or client IDs, and no e-mail addresses. Parameter
  files read deployment-specific values from environment variables. The only
  GUIDs in the repository are the public IDs of Azure built-in roles.
- `.gitignore` excludes `.env` files, keys and compiled templates.

**Guardrails.**

- HTTPS-only ingress and TLS-only database connections (`sslmode=require`).
- Key Vault soft delete everywhere, purge protection in production.
- A daily ingestion cap on Log Analytics and a budget with alerts per
  environment.

## Estimated monthly cost

Approximate pay-as-you-go prices in USD for East US 2 as of December 2026, with
light traffic. Prices change and vary by region: confirm with the
[Azure pricing calculator](https://azure.microsoft.com/pricing/calculator/).

| Resource | Basis | Per environment |
| --- | --- | --- |
| PostgreSQL Flexible Server, Burstable B1ms | Compute, always on | ~$12.50 |
| PostgreSQL storage | 32 GB | ~$3.70 |
| Container Registry, Basic | Flat daily rate | ~$5.00 |
| Container Apps, consumption | Scale to zero; the monthly free grant covers light use | ~$0 |
| Log Analytics + Application Insights | First 5 GB per month are free | ~$0 |
| Key Vault, standard | Per 10,000 operations | < $0.10 |
| Metric alerts | 2 alerts, ~$0.10 each | ~$0.20 |
| Managed identity, budget, action group e-mails | Free | $0 |
| **Total** | | **~$21** |

Both environments together: **roughly $42 per month**. The budgets are set
slightly above that, at $30 (staging) and $60 (prod).

Ways to spend less:

- **PostgreSQL does not scale to zero** and is about 75 % of the bill. Stop it
  when idle; compute billing pauses, storage continues, and Azure restarts it
  automatically after 7 days:

  ```powershell
  az postgres flexible-server stop --resource-group rg-adp-staging --name <server-name>
  ```

- New Azure accounts include 750 hours per month of B1ms and 32 GB of storage
  free for 12 months, which covers one environment.
- Run staging only, and create prod when you actually need it.
- Destroy everything when you are done (next section).

## Destroy everything

```powershell
az login
.\scripts\destroy.ps1 -SubscriptionId <subscription-guid> -Environment all -RemoveIdentity
```

The script asks you to type `destroy`, then:

1. deletes the resource groups, and with them every resource and budget;
2. purges the soft-deleted Key Vaults so their names are released;
3. with `-RemoveIdentity`, deletes both app registrations and therefore their
   federated credentials, and with `-Environment all` also the
   `What-If Reader` custom role.

Options: `-Environment staging` or `-Environment prod` removes one environment;
`-Force` skips the confirmation.

Afterwards:

- Delete the `AZURE_*` secrets from the repository settings.
- The **production** vault has purge protection, so it cannot be purged. It
  stays soft-deleted, at no cost, for 7 days and then disappears. To redeploy
  prod sooner, recover it first: `az keyvault recover --name <vault-name>`.
- Verify that nothing is left:

  ```powershell
  az group list --query "[?tags.project=='azure-deploy-pipeline'].name" --output tsv
  ```

## Known trade-offs

This is a template that favours low cost and readability. Before using it for a
real system, consider:

- **Public endpoints.** PostgreSQL and Key Vault are reachable over the
  internet; access is protected by Entra authentication, and the database
  firewall only admits traffic originating inside Azure. The stricter design is
  a VNet-integrated Container Apps environment with private endpoints, which
  adds cost and complexity.
- **Read access for pull requests.** The what-if identity has `*/read` on both
  groups: resource configuration, deployment parameters (which include the
  alert and budget e-mail addresses), Log Analytics queries and registry pulls.
  It cannot read Key Vault secrets or change anything. Anyone who can push a
  branch to this repository can use it; forks cannot.
- **Migrations must stay backward compatible.** The migration job runs while
  the previous API version is still serving. Changes such as dropping or
  renaming a column need two releases (expand, then contract).
- **No zone redundancy or high availability**, and 7-day local backups only.
- **Cold starts.** With `minReplicas: 0` the first request after an idle period
  waits a few seconds. Set `minReplicas = 1` in `prod.bicepparam` to avoid it.

## License

[MIT](LICENSE)
