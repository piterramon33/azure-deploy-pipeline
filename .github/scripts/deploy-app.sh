#!/usr/bin/env bash
# Deploys an API image with Bicep (pass 3), checks that the new revision is the
# one answering, and rolls back to the previous image if it is not.
#
# Used by the Deploy workflow (new releases) and the Rollback workflow
# (redeploying an older image). Never runs the migration job: an older image
# must keep working against the current schema, which is why migrations have
# to stay backward compatible (expand, then contract).
#
# Required environment:
#   RESOURCE_GROUP   target resource group
#   PARAMETERS       .bicepparam file of the environment
#   APP_NAME         Container App name (the main.bicep output containerAppName)
#   CONTAINER_IMAGE  image to deploy; its tag is the git commit it was built from
#   DEPLOYMENT_NAME  name of the ARM deployment
# Writes fqdn=<host> to $GITHUB_OUTPUT on success.
set -euo pipefail

: "${RESOURCE_GROUP:?}" "${PARAMETERS:?}" "${APP_NAME:?}" "${CONTAINER_IMAGE:?}" "${DEPLOYMENT_NAME:?}"

az config set extension.use_dynamic_install=yes_without_prompt --only-show-errors

# Image currently running, empty on the very first deployment.
previous=$(az containerapp show --name "$APP_NAME" --resource-group "$RESOURCE_GROUP" \
  --query "properties.template.containers[0].image" --output tsv 2>/dev/null || true)
echo "Running image: ${previous:-<none>}"
echo "New image:     $CONTAINER_IMAGE"

deploy() { # $1 image, $2 deployment name -> prints the FQDN
  CONTAINER_IMAGE="$1" DEPLOY_APP=true az deployment group create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$2" \
    --parameters "$PARAMETERS" \
    --query properties.outputs.containerAppFqdn.value --output tsv
}

# Waits until /health reports the expected revision (in single-revision mode
# the old revision keeps answering until the new one is ready) and
# /health/ready succeeds, then runs the smoke test against the new revision
# (SMOKE_MODE: read-only by default, full in staging). An empty revision
# skips the revision check and the smoke test, for images built before
# /health reported it.
verify() { # $1 fqdn, $2 expected revision
  local answered=""
  # VERIFY_ATTEMPTS and VERIFY_INTERVAL only exist so the tests can shorten
  # the wait; the defaults give a new revision five minutes to answer.
  for _ in $(seq 1 "${VERIFY_ATTEMPTS:-30}"); do
    answered=$(curl --silent --max-time 10 "https://$1/health" | jq -r '.revision // empty' 2>/dev/null || true)
    if [ -z "$2" ] || [ "$answered" = "$2" ]; then
      if ! curl --fail --silent --show-error --retry 6 --retry-delay 10 --retry-all-errors \
        "https://$1/health/ready"; then
        return 1
      fi
      echo
      if [ -z "$2" ]; then
        return 0
      fi
      EXPECTED_REVISION="$2" SMOKE_WAIT_SECONDS=60 bash "$(dirname "$0")/smoke-test.sh" "https://$1"
      return
    fi
    sleep "${VERIFY_INTERVAL:-10}"
  done
  echo "::error::/health still reports revision '${answered:-<none>}', expected '$2'"
  return 1
}

fqdn=""
if fqdn=$(deploy "$CONTAINER_IMAGE" "$DEPLOYMENT_NAME") && verify "$fqdn" "${CONTAINER_IMAGE##*:}"; then
  echo "fqdn=$fqdn" >> "$GITHUB_OUTPUT"
  exit 0
fi

echo "::error::Deployment of $CONTAINER_IMAGE failed its checks."
if [ -z "$previous" ] || [ "$previous" = "$CONTAINER_IMAGE" ]; then
  echo "::error::No previous image to roll back to."
  exit 1
fi

echo "::warning::Rolling back to $previous"
if fqdn=$(deploy "$previous" "${DEPLOYMENT_NAME}-rollback") && verify "$fqdn" ""; then
  echo "::warning::Rolled back to $previous; the failed release still fails this job."
else
  echo "::error::Rollback to $previous failed as well. Investigate now."
fi
exit 1
