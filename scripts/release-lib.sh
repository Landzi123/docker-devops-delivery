#!/usr/bin/env bash
# Shared helpers for deploy.sh and rollback.sh. Sourced, never executed directly.
# Both scripts read and write the SAME state format, so they cannot drift apart:
#   deploy/state/current-image       exactly one immutable digest, nothing else
#   deploy/state/previous-image      exactly one immutable digest, nothing else
#   deploy/state/pending-operation   present only while an operation is unfinished

LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
. "$LIB_DIR/course-env.sh"   # sets APP_ROOT and the course pins; release.env is NOT sourced
cd "$APP_ROOT"

PROJECT="${PROJECT:-docker-delivery}"
STATE_DIR="$APP_ROOT/deploy/state"
CURRENT="$STATE_DIR/current-image"
PREVIOUS="$STATE_DIR/previous-image"
PENDING="$STATE_DIR/pending-operation"
BASE_URL="${BASE_URL:-http://127.0.0.1:${COURSE_HTTP_PORT:-8080}}"

die() { echo "ERROR: $*" >&2; exit 1; }

validate_digest() {   # only an immutable GHCR digest is accepted; tags are never valid
  [[ "$1" =~ ^ghcr\.io/[a-z0-9._/-]+@sha256:[a-f0-9]{64}$ ]] \
    || die "refusing '$1': an immutable ghcr.io/<path>@sha256:<64 lowercase hex> digest is required (no tags)"
}

acquire_lock() {      # one operation at a time; the lock lives as long as the script
  mkdir -p "$STATE_DIR"
  exec 9>"$STATE_DIR/lock"
  flock -n 9 || die "another deploy/rollback holds $STATE_DIR/lock"
}

refuse_if_pending() { # an interrupted operation must be reviewed by a human first
  if [[ -e "$PENDING" ]]; then
    echo "ERROR: an interrupted operation needs review before any new one:" >&2
    cat "$PENDING" >&2
    exit 1
  fi
}

write_state() {       # $1=file name, $2=value; atomic replacement (temp file, then mv)
  local tmp
  tmp="$(mktemp "$STATE_DIR/.$1.XXXXXX")"
  printf '%s\n' "$2" > "$tmp"
  chmod 0644 "$tmp"
  mv -f -- "$tmp" "$STATE_DIR/$1"
}

mark_pending() {      # $1=operation $2=target image; written BEFORE any container is touched
  write_state pending-operation "$(printf 'operation=%s\ntarget=%s\ncurrent=%s\nprevious=%s\nstarted_at_utc=%s' \
    "$1" "$2" \
    "$(cat "$CURRENT" 2>/dev/null || echo none)" \
    "$(cat "$PREVIOUS" 2>/dev/null || echo none)" \
    "$(date -u +%FT%TZ)")"
}

clear_pending() { rm -f -- "$PENDING"; }

revision_label() {    # $1=image; print the full OCI revision, fail unless it is 40 hex chars
  local rev
  rev="$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$1" 2>/dev/null)" \
    || { echo "cannot inspect $1" >&2; return 1; }
  [[ "$rev" =~ ^[a-f0-9]{40}$ ]] \
    || { echo "image $1 lacks a full 40-character OCI revision (got '$rev')" >&2; return 1; }
  printf '%s\n' "$rev"
}

# Containers are found by Compose labels, not by `docker compose ps`: the Compose file
# requires DELIVERY_API_IMAGE, which would make those commands depend on the caller's shell.
service_id() {
  local id
  id="$(docker ps -q \
    --filter "label=com.docker.compose.project=$PROJECT" \
    --filter "label=com.docker.compose.service=$1")"
  [[ -n "$id" && "$id" != *$'\n'* ]] \
    || { echo "service $1: expected exactly one running container" >&2; return 1; }
  printf '%s\n' "$id"
}

activate() {          # $1=image; recreate ONLY delivery-api: no build, no pull, no volume change
  DELIVERY_API_IMAGE="$1" docker compose -p "$PROJECT" up \
    --detach --no-build --no-deps --pull never --force-recreate \
    --wait --wait-timeout 120 delivery-api
}

wait_for_version() {  # $1=expected sha; poll: the proxy re-resolves delivery-api asynchronously
  local expected="$1" deadline=$((SECONDS + 90)) got=""
  while (( SECONDS < deadline )); do
    got="$(curl --silent --max-time 5 "$BASE_URL/version" | jq -r '.git_sha // empty' 2>/dev/null || true)"
    [[ "$got" == "$expected" ]] && return 0
    sleep 3
  done
  echo "/version git_sha '$got' != expected '$expected' after 90 s" >&2
  return 1
}

host_publication_ok() {  # only the proxy is published, on loopback; API and database never
  local svc id bindings
  for svc in delivery-api postgres; do
    id="$(service_id "$svc")" || return 1
    bindings="$(docker inspect --format '{{json .HostConfig.PortBindings}}' "$id")"
    jq -e 'length == 0' <<<"$bindings" >/dev/null \
      || { echo "$svc publishes host ports: $bindings" >&2; return 1; }
  done
  id="$(service_id proxy)" || return 1
  bindings="$(docker inspect --format '{{json .HostConfig.PortBindings}}' "$id")"
  jq -e 'keys == ["8080/tcp"] and all(.["8080/tcp"][]; .HostIp == "127.0.0.1")' \
    <<<"$bindings" >/dev/null \
    || { echo "proxy bindings are not loopback-only: $bindings" >&2; return 1; }
}

verify_active() {     # $1=image $2=expected 40-char sha; every check must pass
  local image="$1" sha="$2" id running
  id="$(service_id delivery-api)" || return 1
  running="$(docker inspect --format '{{.Config.Image}}' "$id")"
  [[ "$running" == "$image" ]] \
    || { echo "running image '$running' != expected '$image'" >&2; return 1; }
  wait_for_version "$sha" || return 1
  host_publication_ok || return 1
  EXPECTED_GIT_SHA="$sha" DELIVERY_API_IMAGE="$image" bash "$LIB_DIR/smoke.sh"
}

recover_to() {        # $1=known-good image: reactivate AND verify it
  local good="$1" sha
  docker image inspect "$good" >/dev/null 2>&1 || docker pull "$good" >&2 \
    || { echo "cannot pull $good" >&2; return 1; }
  sha="$(revision_label "$good")" || return 1
  activate "$good" >&2 || return 1
  verify_active "$good" "$sha" >&2
}

abort_and_recover() { # $1=known-good image to restore, $2=reason
  echo "REJECT: $2" >&2
  if recover_to "$1"; then
    mv -f -- "$PENDING" "$STATE_DIR/last-failed-operation"
    echo "RECOVERED: $1 is active and verified; the failed attempt is in $STATE_DIR/last-failed-operation" >&2
  else
    echo "BLOCKED: recovery to $1 did not verify; $PENDING is kept for human review" >&2
  fi
  exit 1
}
