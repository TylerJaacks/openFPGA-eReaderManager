#!/usr/bin/env bash
#
# Entry point of the builder image (docker/Dockerfile): compile the bitstream, then
# package it. Arguments are passed to tools/package.py.
#
set -euo pipefail

cd /build
if [ ! -f src/fpga/ap_core.qpf ]; then
    echo "error: mount the repository at /build, e.g." >&2
    echo "  docker run --rm --platform linux/amd64 -v \"\$PWD:/build\" ereader-injector-builder" >&2
    exit 1
fi

# Hand the outputs back to whoever owns the checkout (the container runs as root).
owner="$(stat -c %u:%g /build)"
trap 'chown -R "$owner" /build/build 2>/dev/null || true' EXIT

scripts/build_bitstream.sh
python3 tools/package.py "$@"
