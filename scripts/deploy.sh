#!/usr/bin/env bash
set -Eeuo pipefail

# TD06 deployment runbook. Accepts exactly one immutable ghcr.io@sha256 digest, pulls it
# (never builds), records current/previous/pending state, recreates only delivery-api,
# verifies the active image, its OCI revision via /version and the smoke test, and
# returns to the recorded previous digest if the candidate does not verify.
# Usage:
#   bash scripts/deploy.sh --initialize <P>   one time: record the running, verified P
#   bash scripts/deploy.sh <D>                deploy the approved digest D

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
. "$SCRIPT_DIR/release-lib.sh"

usage() { echo "usage: deploy.sh --initialize <P> | deploy.sh <D>   (immutable ghcr.io digests only)" >&2; exit 2; }

initialize() {
  local image="$1" id running sha
  [[ ! -e "$CURRENT" ]] || die "state already initialized ($(cat "$CURRENT")); refusing to overwrite it"
  id="$(service_id delivery-api)" || die "delivery-api is not running"
  running="$(docker inspect --format '{{.Config.Image}}' "$id")"
  [[ "$running" == "$image" ]] \
    || die "running image '$running' differs from '$image'; refusing to record it as the known-good release"
  sha="$(revision_label "$image")" || die "cannot establish the OCI revision of $image"
  verify_active "$image" "$sha" || die "the running release does not pass verification"
  write_state current-image "$image"
  echo "initialize: recorded current=$image revision=$sha"
}

deploy() {
  local candidate="$1" previous sha
  [[ -s "$CURRENT" ]] || die "deploy/state/current-image is missing; run --initialize <P> first"
  previous="$(cat "$CURRENT")"
  validate_digest "$previous"
  [[ "$candidate" != "$previous" ]] || die "the candidate equals the current release; nothing to deploy"

  echo "==> Pulling the approved digest (no build)"
  docker pull "$candidate" || die "cannot pull $candidate (nothing was changed)"
  sha="$(revision_label "$candidate")" || die "candidate has no full OCI revision (nothing was changed)"

  mark_pending deploy "$candidate"      # from here on, an interruption leaves a reviewable marker
  echo "==> Recreating delivery-api only (database and secret volumes untouched)"
  activate "$candidate" || abort_and_recover "$previous" "activation of the candidate failed"

  echo "==> Verifying identity, behaviour and publication"
  verify_active "$candidate" "$sha" || abort_and_recover "$previous" "candidate verification failed"

  write_state previous-image "$previous"
  write_state current-image "$candidate"
  clear_pending
  echo "PASS: deployed current=$candidate previous=$previous revision=$sha"
}

main() {
  local mode=deploy
  [[ $# -ge 1 ]] || usage
  if [[ "$1" == "--initialize" ]]; then mode=initialize; shift; fi
  [[ $# -eq 1 ]] || usage
  validate_digest "$1"        # first: a bad reference never reaches Docker
  acquire_lock
  refuse_if_pending
  "$mode" "$1"
}
main "$@"
