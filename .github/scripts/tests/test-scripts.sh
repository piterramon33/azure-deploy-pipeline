#!/usr/bin/env bash
# Tests for azure-preflight.sh and explain-deployment-failure.sh.
#
# A fake `az` on PATH answers each call with canned data, shaped like the real
# responses (the fixtures reproduce errors the first deployments really hit),
# so the scripts' logic runs without an Azure subscription.
#
# Usage: bash .github/scripts/tests/test-scripts.sh     (needs bash and jq)
set -uo pipefail

scripts="$(cd "$(dirname "$0")/.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/fixtures"
export FIXTURES="$work/fixtures"

cat > "$work/bin/az" << 'FAKE'
#!/usr/bin/env bash
# Fake Azure CLI: behaviour comes from FAKE_* variables and $FIXTURES.
args="$*"
case "$args" in
  "account show --query id --output tsv") echo "00000000-0000-0000-0000-000000000000" ;;
  "account show --query state --output tsv") echo "${FAKE_STATE:-Enabled}" ;;
  "rest --method get --url /subscriptions/"*"?api-version=2022-12-01 --query state --output tsv")
    echo "${FAKE_STATE:-Enabled}" ;;
  "rest --method get --url /subscriptions/"*"?api-version=2022-12-01 --query subscriptionPolicies.quotaId --output tsv")
    echo "${FAKE_QUOTA_ID:-PayAsYouGo_2014-09-01}" ;;
  "group show --name "*" --output none") [ "${FAKE_RG_EXISTS:-yes}" = yes ] ;;
  "group show --name "*" --query location --output tsv") echo "eastus2" ;;
  "resource list --resource-group "*"--resource-type Microsoft.App/managedEnvironments --query length(@) --output tsv")
    echo "${FAKE_ENVS_IN_RG:-0}" ;;
  "rest --method get --url /subscriptions/"*"/providers/Microsoft.App/locations/"*"/usages"*)
    [ "${FAKE_USAGE:-}" = forbidden ] && { echo "AuthorizationFailed" >&2; exit 1; }
    printf '%s\n' "${FAKE_USAGE:-0	1}" ;;
  "resource list --resource-type Microsoft.App/managedEnvironments "*) echo "${FAKE_ENVS_ELSEWHERE:-0}" ;;
  "deployment group show --resource-group "*) [ "${FAKE_DEPLOYMENT_EXISTS:-yes}" = yes ] ;;
  "deployment operation group list --resource-group "*" --name "*" --output json")
    name=$(sed -E 's/.* --name ([^ ]+) .*/\1/' <<< "$args")
    if [ -f "$FIXTURES/ops-$name.json" ]; then cat "$FIXTURES/ops-$name.json"; else echo "[]"; fi ;;
  *) echo "fake az: unexpected call: az $args" >&2; exit 99 ;;
esac
FAKE
chmod +x "$work/bin/az"
export PATH="$work/bin:$PATH"

export RESOURCE_GROUP=rg-test
params="$work/staging.bicepparam"
printf "using '../main.bicep'\nparam environmentName = 'staging'\nparam location = 'centralus'\n" > "$params"
export PARAMETERS="$params"

failures=0
# check NAME EXPECTED_EXIT EXPECTED_TEXT COMMAND...
check() {
  local name=$1 want_rc=$2 want_text=$3 out rc
  shift 3
  out=$("$@" 2>&1)
  rc=$?
  if [ "$rc" -eq "$want_rc" ] && grep -qF -- "$want_text" <<< "$out"; then
    echo "PASS $name"
  else
    echo "FAIL $name (exit $rc, wanted $want_rc; wanted text: $want_text)"
    while IFS= read -r line; do printf '     | %s\n' "$line"; done <<< "$out"
    failures=$((failures + 1))
  fi
}
reset() { unset FAKE_STATE FAKE_RG_EXISTS FAKE_ENVS_IN_RG FAKE_USAGE FAKE_ENVS_ELSEWHERE FAKE_QUOTA_ID FAKE_DEPLOYMENT_EXISTS; }

# --- azure-preflight.sh ----------------------------------------------------
reset
check "preflight stops on a Warned subscription" 1 \
  "rejects deployments with ReadOnlyDisabledSubscription" env FAKE_STATE=Warned bash "$scripts/azure-preflight.sh"
reset
check "preflight stops on a Disabled subscription" 1 \
  "running services are stopped" env FAKE_STATE=Disabled bash "$scripts/azure-preflight.sh"
reset
check "preflight stops when the resource group is missing" 1 \
  "Resource group missing" env FAKE_RG_EXISTS=no bash "$scripts/azure-preflight.sh"
reset
check "preflight passes when the environment already exists" 0 \
  "already exists in rg-test" env FAKE_ENVS_IN_RG=1 bash "$scripts/azure-preflight.sh"
reset
check "preflight stops when the regional quota is used up" 1 \
  "centralus already has 1 of 1" env FAKE_USAGE="1	1" bash "$scripts/azure-preflight.sh"
reset
check "preflight passes with quota left" 0 \
  "centralus: 0 of 1 used" env FAKE_USAGE="0	1" bash "$scripts/azure-preflight.sh"
reset
check "preflight only warns when quota cannot be read" 0 \
  "Could not read the Container Apps quota" env FAKE_USAGE=forbidden bash "$scripts/azure-preflight.sh"
reset
check "preflight warns about environments elsewhere on a paid subscription" 0 \
  "subscription-wide limit" env FAKE_ENVS_ELSEWHERE=1 bash "$scripts/azure-preflight.sh"
reset
check "preflight stops on a free trial that already has an environment" 1 \
  "allows ONE Container Apps environment" \
  env FAKE_ENVS_ELSEWHERE=1 FAKE_QUOTA_ID=FreeTrial_2014-09-01 bash "$scripts/azure-preflight.sh"

# --- explain-deployment-failure.sh -----------------------------------------
# Shaped like the real failure of infra-d164a2c on 2026-12-19.
cat > "$FIXTURES/ops-infra-env.json" << 'JSON'
[
  {"properties": {"provisioningState": "Succeeded",
    "targetResource": {"resourceType": "Microsoft.Resources/deployments", "resourceName": "registry"}}},
  {"properties": {"provisioningState": "Failed",
    "targetResource": {"resourceType": "Microsoft.Resources/deployments", "resourceName": "containerapp-environment"},
    "statusMessage": {"error": {"code": "InvalidTemplateDeployment",
      "message": "The template deployment 'containerapp-environment' is not valid according to the validation procedure.",
      "details": [{"code": "ValidationForResourceFailed", "message": "Validation failed for a resource.",
        "details": [{"code": "MaxNumberOfGlobalEnvironmentsInSubExceeded",
          "message": "The subscription cannot have more than 1 Container App Environments."}]}]}}}}
]
JSON
# Shaped like the PostgreSQL failure of infra-55df385 in East US 2.
cat > "$FIXTURES/ops-infra-pg.json" << 'JSON'
[
  {"properties": {"provisioningState": "Failed",
    "targetResource": {"resourceType": "Microsoft.Resources/deployments", "resourceName": "postgres"},
    "statusMessage": {"error": {"code": "ResourceDeploymentFailure",
      "message": "The resource write operation failed to complete successfully."}}}}
]
JSON
cat > "$FIXTURES/ops-postgres.json" << 'JSON'
[
  {"properties": {"provisioningState": "Failed",
    "targetResource": {"resourceType": "Microsoft.DBforPostgreSQL/flexibleServers", "resourceName": "psql-adp-staging"},
    "statusMessage": {"status": "Failed", "error": {"code": "ParameterOutOfRange",
      "message": "The value of parameter 'Version' is out of range. 'Version' should be in: []"}}}}
]
JSON

reset
check "explain names the Container Apps environment limit" 0 \
  "::error title=MaxNumberOfGlobalEnvironmentsInSubExceeded::" bash "$scripts/explain-deployment-failure.sh" infra-env
check "explain prints the innermost message" 0 \
  "cannot have more than 1 Container App Environments" bash "$scripts/explain-deployment-failure.sh" infra-env
check "explain follows nested deployments to PostgreSQL" 0 \
  "az postgres flexible-server list-skus" bash "$scripts/explain-deployment-failure.sh" infra-pg
check "explain handles a deployment Azure never created" 0 \
  "rejected it before it" env FAKE_DEPLOYMENT_EXISTS=no bash "$scripts/explain-deployment-failure.sh" infra-missing
check "explain falls back when no code is known" 0 \
  "No known fix" bash "$scripts/explain-deployment-failure.sh" infra-unknown

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures test(s) failed"
  exit 1
fi
echo "All script tests passed"
