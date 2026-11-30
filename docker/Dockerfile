# Builder image for the e-Reader Injector core: compiles the Quartus project and
# packages the SD-card zip in one run.
#
#   docker build --platform linux/amd64 -t ereader-injector-builder docker/
#   docker run --rm --platform linux/amd64 -v "$PWD:/build" ereader-injector-builder
#
# The repository is mounted at /build; results land in build/ (build/*.zip and
# build/sdcard/). Arguments after the image name go to tools/package.py, e.g.
# `--version 0.2.0 --date 2026-12-01`. scripts/docker_build.sh (make docker-build) runs
# both commands for you. See docs/building.md.
#
# QUARTUS_IMAGE is any x86-64 image with Quartus Prime Lite 18.1 or newer (Cyclone V
# device support) on PATH, plus bash and python3. The default is the community image
# raetro/quartus:pocket (Quartus Prime Lite 18.1.1, the version Analogue's core template
# targets), pinned by digest so it cannot change underneath a build. To use your own
# image built from Altera's installers instead, see docker/quartus-lite/.

ARG QUARTUS_IMAGE=raetro/quartus:pocket@sha256:5572fce025806b778bb80b6d8c4350f5486ae78072892080897d80072d226a55
FROM ${QUARTUS_IMAGE}

COPY entrypoint.sh /usr/local/bin/ereader-build
RUN chmod 755 /usr/local/bin/ereader-build \
 && command -v quartus_sh && command -v python3 && command -v bash

LABEL org.opencontainers.image.title="ereader-injector-builder" \
      org.opencontainers.image.description="Compiles and packages the e-Reader Injector Analogue Pocket core"

WORKDIR /build
ENTRYPOINT ["/usr/local/bin/ereader-build"]
