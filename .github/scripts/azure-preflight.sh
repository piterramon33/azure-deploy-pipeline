#!/usr/bin/env bash
# Checks the target subscription before a deployment creates anything, so that
# conditions which can only fail half way through stop the job at once, with
# the fix in the message.
#
# Required environment (set by the Deploy workflow, after azure/login):
#   RESOURCE_GROUP   target resource group
#   PARAMETERS       .bicepparam file of the environment
set -euo pipefail

: "${RESOURCE_GROUP:?}" "${PARAMETERS:?}"

subscription=$(az account show --query id --output tsv)

# 1. The subscription accepts writes. A disabled subscription (ended trial,
#    reached spending limit) is read-only: every write fails with
#    ReadOnlyDisabledSubscription, and running services are stopped.
state=$(az rest --method get --url "/subscriptions/$subscription?api-version=2022-12-01" \
  --query state --output tsv 2> /dev/null || az account show --query state --output tsv)
if [ "$state" != "Enabled" ]; then
  case "$state" in
    Warned) why="Azure has flagged it (a free trial that ended, a reached spending limit or an unpaid bill) and rejects deployments with ReadOnlyDisabledSubscription until it is fixed" ;;
    Disabled) why="it is read-only and its running services are stopped (a free trial that ended or a reached spending limit)" ;;
    PastDue) why="a payment is overdue" ;;
    *) why="Azure only accepts deployments to an Enabled subscription" ;;
  esac
  echo "::error title=Subscription not enabled::The subscription is '$state', not 'Enabled': $why. Fix it in the Azure portal (Subscriptions), then run this workflow again."
  exit 1
fi
echo "ok   subscription is Enabled"

# 2. The resource group exists (bootstrap.ps1 creates it).
if ! az group show --name "$RESOURCE_GROUP" --output none 2> /dev/null; then
  echo "::error title=Resource group missing::$RESOURCE_GROUP does not exist or this identity cannot read it. Run bootstrap.ps1 (docs/setup.md, steps 4 and 7)."
  exit 1
fi
echo "ok   resource group $RESOURCE_GROUP exists"

# 3. A Container Apps environment can be created, unless one already exists.
existing=$(az resource list --resource-group "$RESOURCE_GROUP" \
  --resource-type Microsoft.App/managedEnvironments --query "length(@)" --output tsv)
if [ "$existing" -gt 0 ]; then
  echo "ok   Container Apps environment already exists in $RESOURCE_GROUP"
  exit 0
fi

location=$(sed -n "s/^param location = '\([a-z0-9]*\)'.*/\1/p" "$PARAMETERS")
if [ -z "$location" ]; then
  location=$(az group show --name "$RESOURCE_GROUP" --query location --output tsv)
fi

# Reading quota needs read access at subscription scope, which the deploying
# identity may not have; that only downgrades the check to a warning.
if usage=$(az rest --method get \
  --url "/subscriptions/$subscription/providers/Microsoft.App/locations/$location/usages?api-version=2024-03-01" \
  --query "value[?name.value=='ManagedEnvironmentCount'] | [0].[currentValue, limit]" \
  --output tsv 2> /dev/null) && [ -n "$usage" ]; then
  read -r used limit <<< "$(tr '\n\t' '  ' <<< "$usage")"
  if [ "$used" -ge "$limit" ]; then
    echo "::error title=No Container Apps environment left::$location already has $used of $limit Container Apps environments for this subscription. Delete one you no longer need (az containerapp env list --output table) or request a quota increase."
    exit 1
  fi
  echo "ok   Container Apps environments in $location: $used of $limit used"
else
  echo "::warning::Could not read the Container Apps quota for $location (the deploying identity may lack subscription-level read). Continuing."
fi

# The regional figure does not show the subscription-wide limit: a free trial
# allows one environment in total, wherever it is. This identity only sees the
# resource groups it has roles on (staging and production), so an environment
# of another project stays invisible; this catches production-after-staging.
others=$(az resource list --resource-type Microsoft.App/managedEnvironments \
  --query "[?resourceGroup!='$RESOURCE_GROUP'] | length(@)" --output tsv 2> /dev/null || echo 0)
if [ "${others:-0}" -gt 0 ]; then
  quota_id=$(az rest --method get --url "/subscriptions/$subscription?api-version=2022-12-01" \
    --query subscriptionPolicies.quotaId --output tsv 2> /dev/null || true)
  if [[ "$quota_id" == FreeTrial* ]]; then
    echo "::error title=No Container Apps environment left::This is a free trial subscription ($quota_id), which allows ONE Container Apps environment in total, and $others already exist(s) in another resource group. Delete it or upgrade the subscription."
    exit 1
  fi
  echo "::warning::This identity sees $others Container Apps environment(s) in other resource groups. If this deployment fails with MaxNumberOfGlobalEnvironmentsInSubExceeded, the subscription-wide limit is the reason."
fi
