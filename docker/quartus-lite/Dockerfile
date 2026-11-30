# Optional: a Quartus Prime Lite image built from Altera's own installers, as an
# alternative to the community image docker/Dockerfile uses by default.
#
# STATUS: not yet built or tested. Altera's downloads need a (free) account, so the
# installers could not be fetched while writing this. The default community image is
# the tested path; see docs/building.md.
#
# 1. From https://www.altera.com/downloads, Quartus Prime Lite Edition, Linux, download
#    the individual files (not the combined installer):
#      QuartusLiteSetup-<version>-linux.run   Quartus Prime Lite
#      cyclonev-<version>.qdz                 Cyclone V device support
#    and put both in docker/quartus-lite/installers/.
# 2. docker build --platform linux/amd64 -t quartus-lite:<version> docker/quartus-lite
# 3. Build the core with it:
#      QUARTUS_IMAGE=quartus-lite:<version> make docker-build
#
# The installer only installs device support for the .qdz files next to it, so this
# image has Quartus and Cyclone V only (no other families, Questa or help).

ARG BASE_IMAGE=ubuntu:22.04

# ---------------------------------------------------------------- install stage
FROM ${BASE_IMAGE} AS install
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates file libglib2.0-0 locales \
 && rm -rf /var/lib/apt/lists/*

COPY installers/ /tmp/installers/
RUN set -eux; \
    cd /tmp/installers; \
    ls QuartusLiteSetup-*-linux.run cyclonev-*.qdz; \
    chmod +x QuartusLiteSetup-*-linux.run; \
    ./QuartusLiteSetup-*-linux.run --mode unattended --unattendedmodeui none \
        --accept_eula 1 --installdir /opt/intelFPGA; \
    rm -rf /opt/intelFPGA/uninstall /tmp/installers

# ---------------------------------------------------------------- runtime image
FROM ${BASE_IMAGE}
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        bash ca-certificates libfontconfig1 libfreetype6 libglib2.0-0 libncurses5 \
        libsm6 libstdc++6 libtcmalloc-minimal4 libx11-6 libxext6 libxft2 libxi6 \
        libxrender1 libxtst6 locales make python3 rsync \
 && rm -rf /var/lib/apt/lists/* \
 && echo "en_US.UTF-8 UTF-8" > /etc/locale.gen && locale-gen

COPY --from=install /opt/intelFPGA /opt/intelFPGA

# Quartus needs a UTF-8 locale; tcmalloc avoids allocator crashes seen with Quartus in
# containers (the community images preload it too).
ENV LANG=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8 \
    QUARTUS_ROOTDIR=/opt/intelFPGA/quartus \
    PATH=/opt/intelFPGA/quartus/bin:$PATH \
    LD_PRELOAD=/usr/lib/x86_64-linux-gnu/libtcmalloc_minimal.so.4

# Fail the image build now, not the first core build, if a library is missing.
RUN quartus_sh --version

WORKDIR /build
CMD ["/bin/bash"]
