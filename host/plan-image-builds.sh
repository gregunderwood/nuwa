#!/usr/bin/env bash
# Usage: plan-image-builds.sh <bake file>, in CI with REGISTRY, IMAGE_TAG, BUILD_CONTEXT and NUWA_CONFIG.
# Writes a bake target for each image not yet in ECR under IMAGE_TAG, and prints their names joined by commas.
set -euo pipefail
host_directory=$(dirname "$(readlink -f "$0")")
# shellcheck source=host/nuwa-config.sh
. "$host_directory/nuwa-config.sh"
load_nuwa_config
bake_file=${1:?bake file}
: "${REGISTRY:?}" "${IMAGE_TAG:?}" "${BUILD_CONTEXT:?}"

main() {
  local image service
  echo '{"target": {}}' >"$bake_file"
  for image in $IMAGES; do
    service=${image%%=*}
    if is_in_ecr "$REPOSITORY_PREFIX/$service"; then
      echo "The $service image for $IMAGE_TAG already exists; skipping its build" >&2
      continue
    fi
    add_bake_target "$service" "${image#*=}"
  done
  jq -r '.target | keys | join(",")' "$bake_file"
}

# Tags are immutable, so only "not found" means build; any other error stops the deploy rather than looking like a missing image.
is_in_ecr() {
  local error
  if error=$(aws ecr describe-images --repository-name "$1" --image-ids imageTag="$IMAGE_TAG" 2>&1 >/dev/null); then
    return 0
  fi
  grep -q ImageNotFoundException <<<"$error" && return 1
  echo "$error" >&2
  exit 1
}

add_bake_target() {
  local service=$1 dockerfile=$2
  jq --arg service "$service" --arg dockerfile "$dockerfile" \
    --arg context "$BUILD_CONTEXT" --arg image "$REGISTRY/$REPOSITORY_PREFIX/$service:$IMAGE_TAG" \
    '.target[$service] = {
      context: $context, dockerfile: $dockerfile, platforms: ["linux/arm64"],
      tags: [$image], "cache-from": ["type=gha,scope=\($service)"],
      "cache-to": ["type=gha,mode=max,scope=\($service)"]
    }' "$bake_file" >"$bake_file.next"
  mv "$bake_file.next" "$bake_file"
}

main
