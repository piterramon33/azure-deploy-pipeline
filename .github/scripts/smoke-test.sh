#!/usr/bin/env bash
# Exercises a running API over HTTP, end to end: health, database readiness,
# validation, and (in full mode) a complete create/read/update/delete cycle.
#
# Usage: smoke-test.sh BASE_URL        e.g. http://localhost:8000
#
# Optional environment:
#   SMOKE_MODE          read-only (default): no writes, safe for production.
#                       full: also creates, changes and deletes one item.
#   EXPECTED_REVISION   fail unless /health reports this revision.
#   SMOKE_WAIT_SECONDS  how long to wait for /health to answer at all, for a
#                       cold start or a container still booting (default 120).
#
# Used by CI (against docker compose) and by deploy-app.sh after a release.
set -euo pipefail

base="${1:?usage: smoke-test.sh BASE_URL}"
base="${base%/}"
mode="${SMOKE_MODE:-read-only}"
wait_seconds="${SMOKE_WAIT_SECONDS:-120}"

case "$mode" in
  read-only | full) ;;
  *)
    echo "::error::SMOKE_MODE must be 'read-only' or 'full', got '$mode'"
    exit 2
    ;;
esac

tmp=$(mktemp)
item_id=""
status=""
body=""

# Removes the test item if a check failed after creating it.
cleanup() {
  if [ -n "$item_id" ]; then
    curl --silent --max-time 20 --output /dev/null -X DELETE "$base/items/$item_id" || true
  fi
  rm -f "$tmp"
}
trap cleanup EXIT

fail() {
  echo "::error::Smoke test failed: $*"
  exit 1
}

# request METHOD PATH [JSON] -> sets $status and $body
request() {
  local args=(--silent --max-time 20 --output "$tmp" --write-out '%{http_code}' -X "$1")
  if [ -n "${3:-}" ]; then
    args+=(--header 'content-type: application/json' --data "$3")
  fi
  status=$(curl "${args[@]}" "$base$2" 2> /dev/null) || status="000"
  body=$(cat "$tmp" 2> /dev/null || true)
}

# expect STATUS DESCRIPTION
expect() {
  [ "$status" = "$1" ] || fail "$2: expected HTTP $1, got $status ${body:0:300}"
  echo "ok   $2 (HTTP $status)"
}

# field FILTER -> prints the jq result for the last response body
field() { jq -r "$1" <<< "$body"; }

echo "Smoke test of $base ($mode)"

# 1. Liveness. Retried: a service scaled to zero or still booting may refuse
#    connections for a while before it answers.
deadline=$((SECONDS + wait_seconds))
while :; do
  request GET /health
  [ "$status" = "200" ] && break
  [ "$SECONDS" -ge "$deadline" ] && break
  sleep 5
done
expect 200 "GET /health"
[ "$(field .status)" = "ok" ] || fail "/health status is '$(field .status)', expected 'ok'"
revision=$(field '.revision // ""')
if [ -n "${EXPECTED_REVISION:-}" ] && [ "$revision" != "$EXPECTED_REVISION" ]; then
  fail "/health reports revision '$revision', expected '$EXPECTED_REVISION'"
fi
echo "     revision ${revision:-<unset>}, environment $(field '.environment // "<unset>"')"

# 2. Readiness: the database answers.
request GET /health/ready
expect 200 "GET /health/ready"

# 3. Reads, including a query that must reach the items table.
request GET "/items?limit=1"
expect 200 "GET /items"
[ "$(field 'type')" = "array" ] || fail "GET /items did not return a JSON array: ${body:0:300}"

request GET /items/0
expect 404 "GET /items/0 (missing item)"

# 4. Validation rejects a bad payload before anything is written.
request POST /items '{"name": "", "price": -1}'
expect 422 "POST /items with an invalid payload"

if [ "$mode" = "read-only" ]; then
  echo "Smoke test passed (read-only)."
  exit 0
fi

# 5. Full cycle on one throwaway item. The trap deletes it if a check fails.
name="smoke-test-${GITHUB_RUN_ID:-local}-$$"
request POST /items "{\"name\": \"$name\", \"description\": \"created by smoke-test.sh\", \"price\": 1.5}"
expect 201 "POST /items"
item_id=$(field '.id')
[[ "$item_id" =~ ^[0-9]+$ ]] || fail "POST /items returned no numeric id: ${body:0:300}"

request GET "/items/$item_id"
expect 200 "GET /items/$item_id"
[ "$(field .name)" = "$name" ] || fail "read back name '$(field .name)', expected '$name'"

request PATCH "/items/$item_id" '{"price": 2}'
expect 200 "PATCH /items/$item_id"
[ "$(field '.price == 2')" = "true" ] || fail "price after PATCH is '$(field .price)', expected 2"
[ "$(field .name)" = "$name" ] || fail "PATCH changed a field it was not sent"

request DELETE "/items/$item_id"
expect 204 "DELETE /items/$item_id"
deleted_id="$item_id"
item_id=""

request GET "/items/$deleted_id"
expect 404 "GET /items/$deleted_id after delete"

echo "Smoke test passed (full)."
