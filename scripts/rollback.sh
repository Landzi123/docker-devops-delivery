#!/usr/bin/env bash
set -Eeuo pipefail

# TD06 rollback runbook. Needs recorded current and previous immutable digests, activates
# the previous one (never builds), verifies identity and behaviour, runs the regression
# suite against it, and exchanges the release state only after all of that passed.
# A container restart is not a rollback: the image must actually change.
# Usage: bash scripts/rollback.sh

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
. "$SCRIPT_DIR/release-lib.sh"

main() {
  [[ $# -eq 0 ]] || { echo "usage: rollback.sh (no arguments)" >&2; exit 2; }
  acquire_lock
  refuse_if_pending

  [[ -s "$CURRENT" ]]  || die "deploy/state/current-image is missing"
  [[ -s "$PREVIOUS" ]] || die "deploy/state/previous-image is missing: nothing to roll back to"
  local current previous prev_sha
  current="$(cat "$CURRENT")"
  previous="$(cat "$PREVIOUS")"
  validate_digest "$current"
  validate_digest "$previous"
  [[ "$current" != "$previous" ]] || die "current and previous are identical; nothing to roll back"

  echo "==> Preparing the previous digest (no build)"
  docker image inspect "$previous" >/dev/null 2>&1 || docker pull "$previous" \
    || die "cannot obtain $previous (nothing was changed)"
  prev_sha="$(revision_label "$previous")" || die "previous image has no full OCI revision (nothing was changed)"

  mark_pending rollback "$previous"
  echo "==> Activating the previous digest (database and secret volumes untouched)"
  activate "$previous" || abort_and_recover "$current" "activation of the previous digest failed"

  echo "==> Verifying identity, behaviour and publication"
  verify_active "$previous" "$prev_sha" || abort_and_recover "$current" "verification of the previous digest failed"

  echo "==> Running the identity-aware regression suite"
  DELIVERY_API_IMAGE="$previous" EXPECTED_GIT_SHA="$prev_sha" bash "$SCRIPT_DIR/regression.sh" \
    || abort_and_recover "$current" "regression failed on the previous digest"

  write_state current-image "$previous"     # exchange only after everything passed
  write_state previous-image "$current"
  clear_pending
  echo "PASS: rolled back current=$previous previous=$current revision=$prev_sha"
}
main "$@"
