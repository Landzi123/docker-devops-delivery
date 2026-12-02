#!/usr/bin/env bash
set -Eeuo pipefail

# Reject dangerous or unpinned delivery definitions.
# Usage: validate_definitions.sh [compose-file] [Dockerfile]   (defaults: compose.yaml, Dockerfile)

APP_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$APP_ROOT"
COMPOSE_FILE="${1:-compose.yaml}"
DOCKERFILE="${2:-Dockerfile}"

if [[ ! -s release.env ]]; then
  echo "FAIL  release.env with the recorded GHCR digest is required" >&2
  exit 1
fi

# Keep scaffold defaults, but let the recorded immutable release override its placeholder.
model="$(docker compose \
  --env-file .env.example \
  --env-file release.env \
  -f "$COMPOSE_FILE" -p docker-delivery config --format json)" \
  || { echo "FAIL  the Compose file does not resolve" >&2; exit 1; }

failures=0
report() { if [[ "$1" == ok ]]; then echo "PASS  $2"; else echo "FAIL  $2" >&2; failures=$((failures + 1)); fi; }
rule() {                      # $1=description $2=jq expression that must be true on the resolved model
  if jq -e "$2" <<<"$model" >/dev/null; then report ok "$1"; else report no "$1"; fi
}

echo "== Compose model: $COMPOSE_FILE"
rule "no privileged service" '[.services[] | select(.privileged == true)] | length == 0'
rule "no host network, PID, IPC, UTS or user namespace" \
  '[.services[] | select(.network_mode == "host" or .pid == "host" or .ipc == "host" or .uts == "host" or .userns_mode == "host")] | length == 0'
rule "no Docker socket mounted" \
  '[.services[] | (.volumes // [])[] | select(((.source // "") + " " + (.target // "")) | test("docker\\.sock"))] | length == 0'
rule "no host root mounted" '[.services[] | (.volumes // [])[] | select(.source == "/")] | length == 0'
rule "no device mapped" '[.services[] | select((.devices // []) | length > 0)] | length == 0'
rule "every published port is bound to 127.0.0.1" \
  '[.services[] | (.ports // [])[] | select((.host_ip // "") != "127.0.0.1")] | length == 0'
rule "only the proxy publishes a host port" \
  '[.services | to_entries[] | select((.value.ports // []) | length > 0) | .key] == ["proxy"]'
rule "every image is pinned by digest" \
  '[.services[] | select(.image | test("@sha256:[a-f0-9]{64}$") | not)] | length == 0'
rule "no :latest tag" '[.services[] | select(.image | test(":latest(@|$)"))] | length == 0'
rule "every service sets an explicit non-root user" \
  '[.services[] | select(((.user // "") == "") or ((.user // "") | test("^(0|root)(:|$)")))] | length == 0'
rule "API and proxy have a read-only root filesystem" \
  '.services["delivery-api"].read_only == true and .services.proxy.read_only == true'
rule "every service drops ALL capabilities" \
  '[.services[] | select(((.cap_drop // []) | index("ALL")) == null)] | length == 0'
rule "every service sets no-new-privileges" \
  '[.services[] | select(((.security_opt // []) | index("no-new-privileges:true")) == null)] | length == 0'
rule "every service has a memory limit" '[.services[] | select((.mem_limit // 0) == 0)] | length == 0'
rule "no password value in the environment (file path only)" \
  '[.services[] | (.environment // {}) | to_entries[] | select((.key | test("PASSWORD")) and ((.key | test("_FILE$")) | not))] | length == 0'
rule "the data network is internal" '.networks.data.internal == true'
rule "PostgreSQL is attached only to the data network" '(.services.postgres.networks | keys) == ["data"]'

echo "== Dockerfile: $DOCKERFILE"
last_user="$(grep -E '^[[:space:]]*USER[[:space:]]' "$DOCKERFILE" | tail -n 1 | awk '{print $2}' || true)"
if [[ -n "$last_user" && ! "$last_user" =~ ^(0|root)(:|$) ]]; then report ok "the final USER is not root ($last_user)"; else report no "the final USER is not root"; fi
if grep -Eq '^ARG PYTHON_IMAGE=.*@sha256:[a-f0-9]{64}' "$DOCKERFILE"; then report ok "base image default is pinned by digest"; else report no "base image default is pinned by digest"; fi
if grep -E '^FROM[[:space:]]' "$DOCKERFILE" | grep -Evq '@sha256:|\$\{?[A-Za-z_]+\}?'; then report no "every FROM uses a digest or an ARG"; else report ok "every FROM uses a digest or an ARG"; fi
if grep -Eq '^[[:space:]]*ADD[[:space:]]+https?://' "$DOCKERFILE"; then report no "no remote ADD"; else report ok "no remote ADD"; fi
if grep -Eiq '^(ARG|ENV)[[:space:]]+[A-Z_]*(PASSWORD|SECRET|TOKEN)[A-Z_]*=' "$DOCKERFILE"; then report no "no secret in ARG or ENV"; else report ok "no secret in ARG or ENV"; fi
if grep -Eq '^HEALTHCHECK[[:space:]]' "$DOCKERFILE"; then report ok "a HEALTHCHECK is defined"; else report no "a HEALTHCHECK is defined"; fi

if (( failures > 0 )); then echo "FAIL: $failures definition rule(s) violated" >&2; exit 1; fi
echo "PASS: delivery definitions satisfy the safety rules"
