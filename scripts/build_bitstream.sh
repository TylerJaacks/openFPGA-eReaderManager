#!/usr/bin/env bash
#
# Compile the Quartus project into build/quartus/output_files/ap_core.rbf.
#
# Runs wherever quartus_sh is on PATH: inside the Docker builder image
# (scripts/docker_build.sh, GitHub Actions) or on a Linux/Windows machine with
# Quartus Prime Lite 18.1 or newer installed.
#
# The project is copied from src/fpga/ into build/quartus/ first, so compiling never
# touches the source tree (Quartus rewrites apf/build_id.mif and creates db/,
# incremental_db/ and output_files/ next to the project). Quartus databases are kept
# between runs for faster rebuilds; delete build/quartus/ for a clean build.
#
# Environment:
#   BUILD_DIR   where to compile (default: build/quartus)
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/src/fpga"
OUT="${BUILD_DIR:-$ROOT/build/quartus}"
PROJECT=ap_core

if ! command -v quartus_sh >/dev/null 2>&1; then
    echo "error: quartus_sh not found on PATH." >&2
    echo "Install Quartus Prime Lite (Linux/Windows), or build in Docker: make docker-build" >&2
    exit 1
fi

echo "==> $(quartus_sh --version | grep -m1 Version)"
echo "==> Copying $SRC -> $OUT"
mkdir -p "$OUT"
if command -v rsync >/dev/null 2>&1; then
    rsync -a --delete \
        --exclude 'db/' --exclude 'incremental_db/' --exclude 'output_files/' \
        "$SRC/" "$OUT/"
else
    (cd "$SRC" && tar cf - --exclude ./db --exclude ./incremental_db --exclude ./output_files .) \
        | (cd "$OUT" && tar xf -)
fi
rm -f "$OUT/output_files/$PROJECT.rbf"

echo "==> Compiling (this takes a while)"
start=$(date +%s)
(cd "$OUT" && quartus_sh --flow compile "$PROJECT")
echo "==> Compile finished in $(( ($(date +%s) - start) / 60 )) min"

RBF="$OUT/output_files/$PROJECT.rbf"
if [ ! -s "$RBF" ]; then
    echo "error: $RBF was not produced" >&2
    exit 1
fi

# Resource use
if [ -f "$OUT/output_files/$PROJECT.fit.summary" ]; then
    echo "==> Fitter summary"
    grep -E 'Logic utilization|Total registers|Total pins|Total block memory bits|Total RAM Blocks|Total PLLs' \
        "$OUT/output_files/$PROJECT.fit.summary" || true
fi

# Timing: Quartus finishes the flow even when timing fails, so check the slack here.
STA="$OUT/output_files/$PROJECT.sta.summary"
if [ -f "$STA" ]; then
    worst=$(awk '/^Slack/ {print $3}' "$STA" | sort -g | head -1)
    failing=$(awk '/^Slack/ && $3 < 0' "$STA" | wc -l | tr -d ' ')
    echo "==> Timing: worst slack ${worst:-?} ns, ${failing} failing path group(s)"
    if [ "${failing:-0}" != "0" ]; then
        msg="Timing not met: ${failing} clock path group(s) have negative slack (worst ${worst} ns). See $PROJECT.sta.rpt."
        echo "warning: $msg" >&2
        if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::warning title=Timing::$msg"; fi
    fi
fi

echo "==> Bitstream: ${RBF#$ROOT/} ($(wc -c < "$RBF" | tr -d ' ') bytes)"
