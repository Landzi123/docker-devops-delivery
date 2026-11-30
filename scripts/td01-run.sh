#!/usr/bin/env bash
set -euo pipefail
. "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/course-env.sh"

docker run -d \
  --name td01-web \
  --platform "$COURSE_IMAGE_PLATFORM" \
  --label course.lab=TD01 \
  --label course.environment=course-lab \
  -p 127.0.0.1:8080:8080 \
  "$NGINX_IMAGE"
