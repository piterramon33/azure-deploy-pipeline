#!/usr/bin/env bash
# Prints the real cause of a failed ARM deployment.
#
# `az deployment group create` only reports the outer error, usually
# "DeploymentFailed: At least one resource deployment operation failed". The
# cause sits in the failed operations of the nested module deployments. This
# script walks them, prints every error code and message, adds a fix for the
# codes this template is known to hit, and raises them as annotations so they
# show on the run's summary page.
#
# Usage: explain-deployment-failure.sh DEPLOYMENT_NAME
# Required environment:
#   RESOURCE_GROUP   the resource group the deployment ran in
#
# Never fails itself: it only runs after a step has already failed.
set -uo pipefail

name="${1:?usage: explain-deployment-failure.sh DEPLOYMENT_NAME}"
: "${RESOURCE_GROUP:?}"

declare -A hinted=()

# hint CODE MESSAGE -> prints the known fix for an error code, once per code.
hint() {
  local text=""
  case "$1" in
    MaxNumberOfGlobalEnvironmentsInSubExceeded | MaxNumberOfRegionalEnvironmentsInSubExceeded)
      text="The subscription has no free Container Apps environment. Free trial subscriptions allow ONE environment in the whole subscription, so staging and production cannot both exist there. Delete an environment you no longer need (az containerapp env list --output table), or upgrade the subscription and request more quota." ;;
    ReadOnlyDisabledSubscription | SubscriptionNotRegistered | DisabledSubscription)
      text="The subscription is disabled and read-only, typically because a free trial ended or a spending limit was reached. Reactivate it in the Azure portal (Subscriptions > your subscription). Running services stop while it is disabled." ;;
    LocationIsOfferRestricted | LocationNotAvailableForResourceType)
      text="The service is not offered in this region for this subscription type. Change 'location' in infra/parameters/<env>.bicepparam." ;;
    ParameterOutOfRange)
      if [[ "$2" == *"Version"* ]]; then
        text="PostgreSQL reports no valid versions in this region ('should be in: []'): the region offers no Flexible Server to this subscription. Pick another 'location' in infra/parameters/<env>.bicepparam; check with: az postgres flexible-server list-skus --location <region>."
      else
        text="A parameter value is outside the range the service accepts here. Read the message above for the parameter and its allowed values."
      fi ;;
    SkuNotAvailable | NotAvailableForSubscription)
      text="That size or tier is not offered to this subscription in this region. Choose another region or SKU." ;;
    AuthorizationFailed | LinkedAuthorizationFailed)
      text="The deploying identity lacks a role it needs. Check the assignments of docs/setup.md step 7; new assignments can take a few minutes to apply." ;;
    RequestDisallowedByPolicy)
      text="An Azure Policy assignment blocks this resource. Ask the subscription owner which policy, or change the resource to comply." ;;
    VaultAlreadyExists | ConflictError)
      if [[ "$2" == *"soft"* || "$2" == *"deleted"* ]]; then
        text="A soft-deleted Key Vault still holds this name. Purge it (az keyvault purge --name <name>) or recover it (az keyvault recover --name <name>)."
      fi ;;
  esac
  if [ -n "$text" ] && [ -z "${hinted[$1]:-}" ]; then
    hinted[$1]=1
    echo "::error title=$1::$text"
  fi
}

# explain DEPLOYMENT DEPTH
explain() {
  local ops
  if ! ops=$(az deployment operation group list --resource-group "$RESOURCE_GROUP" \
    --name "$1" --output json 2> /dev/null); then
    echo "Could not list the operations of deployment '$1'."
    return
  fi

  local op type resource codes message code
  while IFS= read -r op; do
    type=$(jq -r '.type // "?"' <<< "$op")
    resource=$(jq -r '.name // "?"' <<< "$op")
    # Every code anywhere in the nested error, wrappers first.
    codes=$(jq -r '[.error | .. | objects | select(has("code")) | .code] | unique | join(" ")' <<< "$op")
    # The innermost message is the useful one.
    message=$(jq -r '[.error | .. | objects | select(has("message")) | .message] | last // "(no message)"' <<< "$op")
    echo "Failed: $type '$resource' (in deployment '$1')"
    echo "  codes:   ${codes:-<none>}"
    echo "  message: $message"
    for code in $codes; do
      hint "$code" "$message"
    done
    if [ "$type" = "Microsoft.Resources/deployments" ] && [ "$2" -lt 4 ]; then
      explain "$resource" $(($2 + 1))
    fi
  done < <(jq -c '.[] | select(.properties.provisioningState == "Failed")
      | {type: .properties.targetResource.resourceType,
         name: .properties.targetResource.resourceName,
         error: (.properties.statusMessage // {})}' <<< "$ops")
}

if ! az deployment group show --resource-group "$RESOURCE_GROUP" --name "$name" \
  --query name --output none 2> /dev/null; then
  echo "Deployment '$name' does not exist in $RESOURCE_GROUP: Azure rejected it before it"
  echo "started (validation, permissions or a disabled subscription). The error is in the"
  echo "output of the failed step above."
  exit 0
fi

echo "Failed operations of deployment '$name':"
explain "$name" 1
if [ "${#hinted[@]}" -eq 0 ]; then
  echo "No known fix for these codes; see the messages above and docs/setup.md (Troubleshooting)."
fi
exit 0
