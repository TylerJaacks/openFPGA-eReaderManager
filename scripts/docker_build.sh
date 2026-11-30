#!/usr/bin/env bash
#
# Build the core in Docker: build the builder image (docker/Dockerfile), then run it on
# this checkout. Produces build/*.zip and build/sdcard/.
#
#   scripts/docker_build.sh [tools/package.py arguments, e.g. --version 0.2.0]
#
# Environment:
#   QUARTUS_IMAGE   Quartus base image (default: the pinned raetro/quartus:pocket in
#                   docker/Dockerfile)
#   BUILDER_IMAGE   tag for the builder image (default: ereader-injector-builder)
#   DOCKER_CONTEXT  Docker context to use, e.g. colima-quartus on a Mac (see
#                   docs/building.md)
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILDER_IMAGE="${BUILDER_IMAGE:-ereader-injector-builder}"

build_args=()
if [ -n "${QUARTUS_IMAGE:-}" ]; then
    build_args+=(--build-arg "QUARTUS_IMAGE=$QUARTUS_IMAGE")
fi

if ! docker info >/dev/null 2>&1; then
    echo "error: cannot reach the Docker daemon (context: $(docker context show 2>/dev/null || echo '?'))." >&2
    echo "Start Docker, or on a Mac: colima start quartus --vm-type vz --vz-rosetta --cpu 8 --memory 16 --disk 80" >&2
    echo "and run with DOCKER_CONTEXT=colima-quartus. See docs/building.md." >&2
    exit 1
fi

echo "==> Building $BUILDER_IMAGE (first run pulls the ~6.4 GB Quartus image)"
docker build --platform linux/amd64 ${build_args[@]+"${build_args[@]}"} -t "$BUILDER_IMAGE" "$ROOT/docker"

echo "==> Compiling and packaging"
docker run --rm --platform linux/amd64 -v "$ROOT:/build" "$BUILDER_IMAGE" "$@"
