#!/usr/bin/env bash
# Tests for deploy-app.sh: release checks and automatic rollback.
#
# Runs the real script against a real running API (the docker compose stack in
# CI). A fake `az` stands in for Azure: every deployment "succeeds" with the
# host app.test, and a curl wrapper sends https://app.test to the local API, so
# the revision check, the smoke test and the rollback path all run for real.
#
# Usage: bash .github/scripts/tests/test-deploy-app.sh http://localhost:8000
#        (needs bash, curl and jq; the API must already be up)
set -uo pipefail

base_url=${1:?usage: test-deploy-app.sh BASE_URL}
scripts="$(cd "$(dirname "$0")/.." && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
real_curl=$(command -v curl)

cat > "$work/bin/az" << 'FAKE'
#!/usr/bin/env bash
# Fake Azure CLI. FAKE_PREVIOUS: image currently running (empty: none).
# FAKE_FAIL: space-separated deployment names that fail.
echo "az $* [image=${CONTAINER_IMAGE:-}]" >> "$AZ_LOG"
case "$*" in
  "config set "*) ;;
  "containerapp show "*)
    if [ -z "${FAKE_PREVIOUS:-}" ]; then echo "ResourceNotFound" >&2; exit 3; fi
    echo "$FAKE_PREVIOUS" ;;
  "deployment group create "*)
    name=$(sed -E 's/.* --name ([^ ]+) .*/\1/' <<< "$*")
    for f in ${FAKE_FAIL:-}; do [ "$f" = "$name" ] && { echo "DeploymentFailed" >&2; exit 1; }; done
    echo "app.test" ;;
  *) echo "fake az: unexpected call: az $*" >&2; exit 99 ;;
esac
FAKE
cat > "$work/bin/curl" << FAKE
#!/usr/bin/env bash
args=()
for a in "\$@"; do args+=("\${a//https:\/\/app.test/$base_url}"); done
exec "$real_curl" "\${args[@]}"
FAKE
chmod +x "$work/bin/az" "$work/bin/curl"
export PATH="$work/bin:$PATH"

revision=$("$real_curl" --silent --fail --max-time 10 "$base_url/health" | jq -r '.revision // empty')
if [ -z "$revision" ]; then
  echo "No API answering at $base_url (or /health reports no revision)." >&2
  exit 1
fi
echo "API at $base_url reports revision '$revision'"

failures=0
# expect NAME COMMAND...: an extra assertion on the last check's side effects.
expect() {
  local name=$1; shift
  if "$@"; then
    echo "PASS $name"
  else
    echo "FAIL $name"
    failures=$((failures + 1))
  fi
}

# check NAME WANT_EXIT WANT_DEPLOYMENTS WANT_TEXT [ENV=VALUE ...]
# WANT_DEPLOYMENTS: how many "deployment group create" calls (2 = rolled back).
check() {
  local name=$1 want_exit=$2 want_deploys=$3 want_text=$4; shift 4
  export AZ_LOG="$work/az.log" GITHUB_OUTPUT="$work/github-output"
  : > "$AZ_LOG"; : > "$GITHUB_OUTPUT"
  local out rc deploys
  out=$(env RESOURCE_GROUP=rg-test PARAMETERS=test.bicepparam APP_NAME=ca-test \
    DEPLOYMENT_NAME=app-test FAKE_PREVIOUS=registry.test/api:previous \
    CONTAINER_IMAGE="registry.test/api:$revision" VERIFY_INTERVAL=0 "$@" \
    bash "$scripts/deploy-app.sh" 2>&1)
  rc=$?
  deploys=$(grep -c '^az deployment group create' "$AZ_LOG")
  if [ "$rc" = "$want_exit" ] && [ "$deploys" = "$want_deploys" ] && grep -qF -- "$want_text" <<< "$out"; then
    echo "PASS $name"
  else
    echo "FAIL $name (exit $rc, wanted $want_exit; deployments $deploys, wanted $want_deploys; wanted text: $want_text)"
    while IFS= read -r line; do printf '     | %s\n' "$line"; done <<< "$out"
    while IFS= read -r line; do printf '     az %s\n' "$line"; done < "$AZ_LOG"
    failures=$((failures + 1))
  fi
}

check "a healthy release stays live and reports its host" 0 1 "Smoke test passed"
expect "the release writes fqdn=app.test to GITHUB_OUTPUT" \
  grep -qx 'fqdn=app.test' "$work/github-output"

check "a failing smoke test rolls back to the previous image" 1 2 \
  "Rolled back to registry.test/api:previous" SMOKE_MODE=not-a-mode
expect "the rollback redeploys the previous image" \
  grep -q 'app-test-rollback .*\[image=registry.test/api:previous\]' "$work/az.log"
expect "a rolled-back release writes no fqdn" test ! -s "$work/github-output"

check "a revision that never answers rolls back" 1 2 \
  "expected 'not-this-commit'" CONTAINER_IMAGE=registry.test/api:not-this-commit VERIFY_ATTEMPTS=2

check "a failed deployment rolls back" 1 2 \
  "Rolled back to registry.test/api:previous" FAKE_FAIL=app-test

check "the first deployment has nothing to roll back to" 1 1 \
  "No previous image to roll back to" FAKE_PREVIOUS= FAKE_FAIL=app-test

check "redeploying the running image does not roll back onto itself" 1 1 \
  "No previous image to roll back to" FAKE_PREVIOUS="registry.test/api:$revision" SMOKE_MODE=not-a-mode

check "a failed rollback is reported" 1 2 \
  "Rollback to registry.test/api:previous failed as well" FAKE_FAIL="app-test app-test-rollback"

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures test(s) failed"
  exit 1
fi
echo "All deploy-app.sh tests passed."
