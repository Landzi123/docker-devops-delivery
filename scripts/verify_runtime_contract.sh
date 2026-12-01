#!/usr/bin/env bash
set -Eeuo pipefail
# TD5 runtime contract check: inspects the RUNNING stack and exits nonzero on any violation.
# Services: proxy, delivery-api, postgres (Compose project docker-delivery).

project="${COMPOSE_PROJECT:-docker-delivery}"
fail=0
bad() { printf 'FAIL: %s\n' "$*" >&2; fail=1; }
good() { printf 'ok:   %s\n' "$*"; }

cid() { docker compose -p "$project" ps -q "$1" | head -n1; }
insp() { docker inspect --format "$2" "$1"; }   # insp <id> <go-template>

declare -A id
for s in proxy delivery-api postgres; do
  id[$s]="$(cid "$s")"
  [[ -n "${id[$s]}" ]] || { bad "service $s is not running"; exit 1; }
done

# 1. Only the proxy publishes a host port, and only on loopback.
for s in delivery-api postgres; do
  pb="$(insp "${id[$s]}" '{{json .HostConfig.PortBindings}}')"
  [[ "$pb" == "{}" || "$pb" == "null" ]] && good "$s publishes no host port" || bad "$s has host port bindings: $pb"
done
python3 - "$(insp "${id[proxy]}" '{{json .HostConfig.PortBindings}}')" <<'PY' && good "proxy publishes loopback only" || bad "proxy publication is not loopback-only"
import json, sys
b = json.loads(sys.argv[1]) or {}
assert b, "no binding"
for binds in b.values():
    for x in binds or []:
        assert x.get("HostIp") == "127.0.0.1", x
PY

# 2. No privileged mode, host namespaces, or Docker socket/host-root mounts.
for s in proxy delivery-api postgres; do
  [[ "$(insp "${id[$s]}" '{{.HostConfig.Privileged}}')" == "false" ]] || bad "$s is privileged"
  [[ "$(insp "${id[$s]}" '{{.HostConfig.NetworkMode}}')" != "host" ]] || bad "$s uses host network"
  [[ -z "$(insp "${id[$s]}" '{{.HostConfig.PidMode}}{{.HostConfig.IpcMode}}' | grep -E 'host' || true)" ]] || bad "$s shares a host namespace"
  if insp "${id[$s]}" '{{range .Mounts}}{{.Source}} {{end}}' | grep -Eq '(^| )(/var/run/docker.sock|/run/docker.sock|/)( |$)'; then
    bad "$s mounts the Docker socket or host root"
  fi
done
good "no privileged/host-namespace/socket mounts checked"

# 3. API and proxy: read-only root, all capabilities dropped, no-new-privileges, non-root.
for s in delivery-api proxy; do
  [[ "$(insp "${id[$s]}" '{{.HostConfig.ReadonlyRootfs}}')" == "true" ]] || bad "$s root filesystem is writable"
  insp "${id[$s]}" '{{json .HostConfig.CapDrop}}' | grep -q 'ALL' || bad "$s does not drop ALL capabilities"
  insp "${id[$s]}" '{{json .HostConfig.SecurityOpt}}' | grep -q 'no-new-privileges' || bad "$s lacks no-new-privileges"
  uid="$(docker exec "${id[$s]}" id -u)"
  [[ "$uid" != "0" ]] || bad "$s runs as root (uid 0)"
done
[[ "$(docker exec "${id[delivery-api]}" id -u)" == "10001" ]] || bad "API must run as UID 10001"
good "API/proxy hardening inspected"

# 4. Bounded resources on every service.
for s in proxy delivery-api postgres; do
  mem="$(insp "${id[$s]}" '{{.HostConfig.Memory}}')"
  pids="$(insp "${id[$s]}" '{{.HostConfig.PidsLimit}}')"
  cpu="$(insp "${id[$s]}" '{{.HostConfig.NanoCpus}}/{{.HostConfig.CpuQuota}}')"
  [[ "$mem" -gt 0 ]] || bad "$s has no memory limit"
  [[ "$pids" != "<nil>" && "$pids" != "null" && "$pids" -gt 0 ]] 2>/dev/null || bad "$s has no PIDs limit"
  [[ "$cpu" != "0/0" ]] || bad "$s has no CPU limit"
done
good "resource limits inspected"

# 5. Secret handled as a read-only file; no password value in the environment.
for s in delivery-api postgres; do
  env_list="$(insp "${id[$s]}" '{{range .Config.Env}}{{println .}}{{end}}')"
  grep -Eq '^POSTGRES_PASSWORD_FILE=' <<<"$env_list" || bad "$s does not use POSTGRES_PASSWORD_FILE"
  if grep -Eq '^POSTGRES_PASSWORD=.+' <<<"$env_list"; then bad "$s has a literal POSTGRES_PASSWORD value"; fi
  rw="$(insp "${id[$s]}" '{{range .Mounts}}{{if eq .Destination "/run/secrets"}}{{.RW}}{{end}}{{end}}')"
  [[ "$rw" == "false" ]] || bad "$s: /run/secrets is missing or not read-only (RW=$rw)"
done
good "secret file contract inspected"

# 6. API image is an immutable registry digest.
img="$(insp "${id[delivery-api]}" '{{.Config.Image}}')"
[[ "$img" =~ ^ghcr\.io/.+@sha256:[0-9a-f]{64}$ ]] && good "API image pinned by digest" || bad "API image is not a GHCR digest: $img"

# 7. Behaviour still works through the proxy.
base="http://127.0.0.1:${COURSE_HTTP_PORT:-8080}"
for ep in healthz readyz version; do
  curl --fail --silent --show-error --max-time 5 "$base/$ep" >/dev/null && good "GET /$ep" || bad "GET /$ep failed"
done

if [[ "$fail" -ne 0 ]]; then echo "RESULT: runtime contract VIOLATED" >&2; exit 1; fi
echo "PASS: runtime contract satisfied"
