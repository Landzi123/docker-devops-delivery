# syntax=docker/dockerfile:1.7

# Base pinned to the exact digest recorded in the version manifest.
ARG PYTHON_IMAGE=python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016

# ---------- Builder: hash-locked dependencies in a relocatable virtualenv ----------
FROM ${PYTHON_IMAGE} AS builder
ENV PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    PYTHONDONTWRITEBYTECODE=1
RUN python -m venv /opt/venv
WORKDIR /build
# Only the lock file is copied here, so this layer is rebuilt only when dependencies change.
COPY requirements.txt ./
RUN /opt/venv/bin/pip install --require-hashes --no-deps -r requirements.txt

# ---------- Runtime ----------
FROM ${PYTHON_IMAGE}
# The pinned upstream image predates the Debian security update for libzstd1.
ARG ZSTD_PACKAGE_VERSION=1.5.7+dfsg-1+deb13u1
ARG APP_VERSION=0.0.0-dev
ARG GIT_SHA=unknown
ARG SOURCE_URL=

LABEL org.opencontainers.image.title="delivery-api" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.source="${SOURCE_URL}" \
      org.opencontainers.image.revision="${GIT_SHA}"

# GIT_SHA and APP_VERSION are read by the API for /version.
ENV APP_VERSION=${APP_VERSION} \
    GIT_SHA=${GIT_SHA} \
    PATH="/opt/venv/bin:${PATH}" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

RUN groupadd --system --gid 10001 app \
 && useradd --system --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin app

RUN apt-get update \
 && apt-get install --no-install-recommends --yes "libzstd1=${ZSTD_PACKAGE_VERSION}" \
 && rm -rf /var/lib/apt/lists/*

COPY --from=builder /opt/venv /opt/venv
WORKDIR /srv
# Files stay root-owned and read-only for the runtime user.
COPY wsgi.py gunicorn.conf.py ./
COPY app ./app

USER 10001:10001
EXPOSE 8000
STOPSIGNAL SIGTERM

# Liveness only: /healthz must not depend on PostgreSQL.
HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/healthz', timeout=2)"]

CMD ["gunicorn", "--config", "gunicorn.conf.py", "wsgi:application"]
