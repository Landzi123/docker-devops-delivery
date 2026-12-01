#!/usr/bin/env bash
set -euo pipefail
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/course-env.sh"
set -a; . "$APP_ROOT/release.env"; set +a

# The API must come from the registry digest observed in TD2, never from a mutable tag.
case "$DELIVERY_API_IMAGE" in
  ghcr.io/*@sha256:*) ;;
  *) echo "DELIVERY_API_IMAGE must be a ghcr.io/...@sha256:... reference" >&2; exit 1 ;;
esac

NETWORK=td03-private
DATA_VOLUME=docker-delivery_pgdata
SECRET_VOLUME=docker-delivery_pgsecret
LABELS=(--label course.lab=TD03 --label course.environment=course-lab)

# Stop if an object with the same name exists but is not ours (label check).
for kind_name in "network:$NETWORK" "volume:$DATA_VOLUME" "volume:$SECRET_VOLUME"; do
  kind="${kind_name%%:*}"; name="${kind_name#*:}"
  owner="$(docker "$kind" inspect "$name" --format '{{index .Labels "course.lab"}}')"
  [ "$owner" = "TD03" ] || { echo "$kind $name is not labelled course.lab=TD03" >&2; exit 1; }
done

# Never replace a container silently: inspect it first, then remove it yourself.
for c in postgres delivery-api; do
  if docker container inspect "$c" >/dev/null 2>&1; then
    echo "container $c already exists; inspect its labels before removing it" >&2
    exit 1
  fi
done

# PostgreSQL: private network only, persistent data, schema init, read-only secret file.
docker run -d \
  --name postgres \
  --platform "$COURSE_IMAGE_PLATFORM" \
  "${LABELS[@]}" \
  --network "$NETWORK" \
  --memory 512m --memory-swap 512m --cpus 1.0 --pids-limit 200 \
  --env POSTGRES_DB=delivery \
  --env POSTGRES_USER=delivery \
  --env POSTGRES_PASSWORD_FILE=/run/secrets/postgres_password \
  --mount type=volume,source="$DATA_VOLUME",target=/var/lib/postgresql/data \
  --mount type=volume,source="$SECRET_VOLUME",target=/run/secrets,readonly \
  --mount type=bind,source="$APP_ROOT/db/init/001-schema.sql",target=/docker-entrypoint-initdb.d/001-schema.sql,readonly \
  "$POSTGRES_IMAGE"

# Wait on TCP readiness: the temporary init server only listens on a Unix socket.
for _ in $(seq 1 60); do
  if docker exec postgres pg_isready -h 127.0.0.1 -U delivery -d delivery >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
docker exec postgres pg_isready -h 127.0.0.1 -U delivery -d delivery

# API: same private network, reaches postgres:5432 through Docker DNS, no host port.
docker run -d \
  --name delivery-api \
  --platform "$COURSE_IMAGE_PLATFORM" \
  --pull never \
  "${LABELS[@]}" \
  --network "$NETWORK" \
  --memory 256m --memory-swap 256m --cpus 0.5 --pids-limit 100 \
  --env APP_ENVIRONMENT=course-lab \
  --env DATABASE_HOST=postgres \
  --env DATABASE_PORT=5432 \
  --env POSTGRES_DB=delivery \
  --env POSTGRES_USER=delivery \
  --env POSTGRES_PASSWORD_FILE=/run/secrets/postgres_password \
  --mount type=volume,source="$SECRET_VOLUME",target=/run/secrets,readonly \
  "$DELIVERY_API_IMAGE"
