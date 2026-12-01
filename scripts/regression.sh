#!/usr/bin/env bash
set -Eeuo pipefail

# TD4 regression for the running Compose stack: release identity, application,
# isolation and persistence. Every check runs; the exit status is nonzero if any failed.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
. "$SCRIPT_DIR/course-env.sh"
# release.env supplies the immutable API digest; compose.yaml requires it.
if [[ -z "${DELIVERY_API_IMAGE:-}" ]]; then
  set -a; . "$APP_ROOT/release.env"; set +a
fi

PROJECT="${PROJECT:-docker-delivery}"
BASE_URL="${BASE_URL:-http://127.0.0.1:${COURSE_PROXY_PORT:-8080}}"
EXPECTED_APPLICATION="${EXPECTED_APPLICATION:-delivery-api}"
ITEM_NAME="${ITEM_NAME:-td03-api-synthetic}"

# ---- required inputs (usage errors exit 2, checks exit 1) ----
if [[ -z "${EXPECTED_GIT_SHA:-}" && -r "$APP_ROOT/evidence/TD02/git-sha.txt" ]]; then
  EXPECTED_GIT_SHA="$(tr -d '[:space:]' < "$APP_ROOT/evidence/TD02/git-sha.txt")"
fi
: "${EXPECTED_GIT_SHA:?set EXPECTED_GIT_SHA to the full 40-character release SHA}"
[[ "$EXPECTED_GIT_SHA" =~ ^[a-f0-9]{40}$ ]] \
  || { echo "EXPECTED_GIT_SHA must be a full lowercase 40-character Git SHA" >&2; exit 2; }
[[ "$DELIVERY_API_IMAGE" == ghcr.io/*@sha256:* ]] \
  || { echo "DELIVERY_API_IMAGE must be a ghcr.io/...@sha256:... reference" >&2; exit 2; }
if [[ -z "${ITEM_ID:-}" && -r "$APP_ROOT/evidence/TD03/step3-ids.txt" ]]; then
  ITEM_ID="$(sed -n 's/^api_id=//p' "$APP_ROOT/evidence/TD03/step3-ids.txt")"
fi
: "${ITEM_ID:?set ITEM_ID to the API item created in TD3}"
[[ "$ITEM_ID" =~ ^[0-9]+$ ]] || { echo "ITEM_ID must be an integer" >&2; exit 2; }

failures=0
check() {
  local name="$1"; shift
  local out
  if out="$("$@" 2>&1)"; then
    echo "PASS: $name"
  else
    echo "FAIL: $name${out:+ -- $out}" >&2
    failures=$((failures + 1))
  fi
}

# ---- helpers ----
service_id() {
  local id
  id="$(docker ps -q \
    --filter "label=com.docker.compose.project=$PROJECT" \
    --filter "label=com.docker.compose.service=$1")"
  if [[ -z "$id" || "$id" == *$'\n'* ]]; then
    echo "service $1: expected exactly one running container"
    return 1
  fi
  printf '%s\n' "$id"
}

get_json() {
  curl --fail --silent --show-error --max-time 5 "$BASE_URL$1"
}

# ---- release identity ----
api_runs_release_digest() {
  local id image
  id="$(service_id delivery-api)" || return 1
  image="$(docker inspect --format '{{.Config.Image}}' "$id")" || return 1
  [[ "$image" == "$DELIVERY_API_IMAGE" ]] \
    || { echo "running image '$image' differs from release.env '$DELIVERY_API_IMAGE'"; return 1; }
}

image_revision_label_matches() {
  local id rev
  id="$(service_id delivery-api)" || return 1
  rev="$(docker inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$id")" || return 1
  [[ "$rev" == "$EXPECTED_GIT_SHA" ]] \
    || { echo "OCI revision label '$rev' differs from expected '$EXPECTED_GIT_SHA'"; return 1; }
}

version_endpoint_matches() {
  local body
  body="$(get_json /version)" || return 1
  jq -e --arg app "$EXPECTED_APPLICATION" --arg sha "$EXPECTED_GIT_SHA" \
    '.application == $app and .git_sha == $sha' <<<"$body" >/dev/null \
    || { echo "unexpected /version body: $body"; return 1; }
}

# ---- application ----
field_equals() {   # endpoint field expected
  local body
  body="$(get_json "$1")" || return 1
  jq -e --arg f "$2" --arg v "$3" '.[$f] == $v' <<<"$body" >/dev/null \
    || { echo "$1: field $2 expected '$3', body: $body"; return 1; }
}

# ---- persistence (TD3 item, by ID and name) ----
td3_item_persisted() {
  local body
  body="$(get_json "/api/items/$ITEM_ID")" || return 1
  jq -e --arg n "$ITEM_NAME" --argjson id "$ITEM_ID" \
    '.id == $id and .name == $n' <<<"$body" >/dev/null \
    || { echo "TD3 item $ITEM_ID with name '$ITEM_NAME' not found, body: $body"; return 1; }
}

# ---- isolation ----
proxy_published_on_loopback_only() {
  local id bindings
  id="$(service_id proxy)" || return 1
  bindings="$(docker inspect --format '{{json .HostConfig.PortBindings}}' "$id")" || return 1
  jq -e '(keys == ["8080/tcp"]) and all(.["8080/tcp"][]; .HostIp == "127.0.0.1")' \
    <<<"$bindings" >/dev/null \
    || { echo "proxy bindings: $bindings"; return 1; }
}

no_host_ports() {   # service
  local id bindings
  id="$(service_id "$1")" || return 1
  bindings="$(docker inspect --format '{{json .HostConfig.PortBindings}}' "$id")" || return 1
  jq -e 'length == 0' <<<"$bindings" >/dev/null \
    || { echo "$1 publishes host ports: $bindings"; return 1; }
}

postgres_only_on_data_network() {
  local id nets
  id="$(service_id postgres)" || return 1
  nets="$(docker inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$id")" || return 1
  [[ "$nets" == "${PROJECT}_data " ]] \
    || { echo "postgres networks: '$nets' (expected only ${PROJECT}_data)"; return 1; }
}

data_network_is_internal() {
  local internal
  internal="$(docker network inspect "${PROJECT}_data" --format '{{.Internal}}')" || return 1
  [[ "$internal" == "true" ]] || { echo "network ${PROJECT}_data is not internal"; return 1; }
}

echo "==> Release identity"
check "API runs the digest from release.env" api_runs_release_digest
check "image OCI revision label equals expected SHA" image_revision_label_matches
check "/version reports expected application and git_sha" version_endpoint_matches

echo "==> Application"
check "/healthz status ok" field_equals /healthz status ok
check "/readyz status ready (PostgreSQL reachable)" field_equals /readyz status ready

echo "==> Persistence"
check "TD3 item $ITEM_ID ('$ITEM_NAME') still present" td3_item_persisted

echo "==> Isolation"
check "proxy is the only published port, on 127.0.0.1" proxy_published_on_loopback_only
check "delivery-api publishes no host port" no_host_ports delivery-api
check "postgres publishes no host port" no_host_ports postgres
check "postgres is attached only to the data network" postgres_only_on_data_network
check "data network is internal (no outside route)" data_network_is_internal

if (( failures > 0 )); then
  echo "FAIL: $failures regression check(s) failed" >&2
  exit 1
fi
echo "PASS: regression checks succeeded"
