# Base images pinned to their multi-arch index digests (not just the moving
# tags) so the FROM layer is stable across builds; moving tags get new digests
# upstream every few days, which busts the entire layer cache and forces a full
# rebuild. Pinning keeps the registry build cache effective and the build
# reproducible. apt-get update inside the stages still pulls security patches;
# Renovate opens PRs to bump these digests (renovate.json).
#   debian:trixie-slim, golang:1.26-trixie (Go 1.26.11) and node:lts-slim
#   digests captured 2026-11-13.
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS builder

# Install build dependencies
#
# DL3008 (pin apt versions) is intentionally ignored: build-stage uses
# generic packages (git, build-essential, cmake, pkg-config, libzstd-dev) where
# the latest patched versions are preferable to a frozen pin.  Reproducibility
# comes from the snapshot-pinned mame-tools deb in the runtime stage below, not
# from these build deps.
ENV DEBIAN_FRONTEND=noninteractive
# hadolint ignore=DL3008
RUN apt-get update -o Acquire::Retries=3 && \
    apt-get install -y --no-install-recommends \
    git \
    build-essential \
    cmake \
    pkg-config \
    libzstd-dev \
    ca-certificates && \
    git clone https://github.com/pacnpal/z3ds_compress.git /tmp/z3ds && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/z3ds

# The fork (pacnpal/z3ds_compress) builds with CMake and adds 3DS decompression
# (.zcci/.zcia/.z3ds/.zcxi/.z3dsx -> raw ROM) plus .cxi/.3dsx support. Its
# CMakeLists statically links libzstd via pkg-config (hence pkg-config above).
RUN cmake -S . -B build -DCMAKE_BUILD_TYPE=Release && \
    cmake --build build -j"$(nproc)" && \
    chmod +x build/z3ds_compressor

# ---------------------------------------------------------------------------
# maxcso builder stage: compile maxcso (PSP/PS2 ISO <-> CSO/ZSO) from source.
#
# maxcso is a plain `make` C++ build linking system liblz4 / libuv / libdeflate
# (plus zlib). Compiles per-arch automatically, so multi-arch buildx works.
# Cloning the default branch mirrors the z3ds stage; pin --branch <tag> for
# reproducibility.
# DL3008 ignored for the same reason as the z3ds builder (generic build deps).
# ---------------------------------------------------------------------------
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS maxcso-builder
ENV DEBIAN_FRONTEND=noninteractive
# Pinned to an immutable maxcso commit so release images are reproducible
# (the build workflow passes only APP_VERSION). This is master @ 2024-01-26,
# which has the ZSO and --crc support this app relies on; the latest *tag*
# (v1.13.0) predates them, so a commit SHA is used rather than a tag. Override
# with --build-arg MAXCSO_REF=<tag|sha> to update maxcso intentionally.
# renovate: datasource=git-refs depName=maxcso packageName=https://github.com/unknownbrackets/maxcso branch=master
ARG MAXCSO_REF=961f232cf99d546b2b7e704c0ecf3fc5bea52221
# hadolint ignore=DL3008
RUN apt-get update -o Acquire::Retries=3 && \
    apt-get install -y --no-install-recommends \
    git \
    build-essential \
    pkgconf \
    zlib1g-dev \
    liblz4-dev \
    libuv1-dev \
    libdeflate-dev \
    ca-certificates && \
    git clone https://github.com/unknownbrackets/maxcso.git /tmp/maxcso && \
    git -C /tmp/maxcso checkout "${MAXCSO_REF}" && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/maxcso

RUN make && \
    if [ ! -f maxcso ] && [ -f bin/maxcso ]; then cp bin/maxcso maxcso; fi && \
    chmod +x maxcso

# ---------------------------------------------------------------------------
# makeps3iso builder stage: compile makeps3iso (decrypted PS3 disc/JB folder ->
# .iso) from source.
#
# bucanero/ps3iso-utils is GPL-3.0, plain portable C (no x86 asm / SIMD — the
# only arch flag is a Darwin-only `-arch x86_64`, never hit here), built with a
# bare `make` per utility directory. Compiles per-arch automatically, so
# linux/amd64 and linux/arm64 buildx both work, same as the maxcso stage. We
# ship the unmodified upstream binary as a separate executable (not linked into
# the app) and pin the source ref for GPL-3.0 source-correspondence, exactly as
# maxcso is pinned. Only makeps3iso is built/copied: verify is a pure-Python
# PARAM.SFO readback, so extractps3iso (round-trip) isn't needed.
# DL3008 ignored for the same reason as the other builders (generic build deps).
# ---------------------------------------------------------------------------
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS makeps3iso-builder
ENV DEBIAN_FRONTEND=noninteractive
# Pinned to an immutable commit so release images are reproducible. master @
# 2022-03-09 (latest upstream; last tagged release predates it). Override with
# --build-arg MAKEPS3ISO_REF=<tag|sha> to update makeps3iso intentionally.
# renovate: datasource=git-refs depName=makeps3iso packageName=https://github.com/bucanero/ps3iso-utils branch=master
ARG MAKEPS3ISO_REF=878090980a9042c61901920fed1b034af215e8c7
# hadolint ignore=DL3008
RUN apt-get update -o Acquire::Retries=3 && \
    apt-get install -y --no-install-recommends \
    git \
    build-essential \
    ca-certificates && \
    git clone https://github.com/bucanero/ps3iso-utils.git /tmp/ps3iso-utils && \
    git -C /tmp/ps3iso-utils checkout "${MAKEPS3ISO_REF}" && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/ps3iso-utils

RUN make -C makeps3iso && \
    if [ ! -f makeps3iso/makeps3iso ] && [ -f makeps3iso/bin/makeps3iso ]; then \
      cp makeps3iso/bin/makeps3iso makeps3iso/makeps3iso; \
    fi && \
    chmod +x makeps3iso/makeps3iso

# ---------------------------------------------------------------------------
# extract-xiso builder stage: compile extract-xiso (Xbox / Xbox 360 disc image
# -> trimmed XISO) from source.
#
# XboxDev/extract-xiso is plain portable C with a CMake build and no
# dependencies beyond libc, so it compiles per-arch under buildx exactly like
# the maxcso and makeps3iso stages. Licensed under a modified BSD license that
# requires binary redistributions to carry its copyright notice, so LICENSE.TXT
# is copied into the runtime image alongside the binary. The source ref is
# pinned for reproducible release images.
# DL3008 ignored for the same reason as the other builders (generic build deps).
# ---------------------------------------------------------------------------
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS extract-xiso-builder
ENV DEBIAN_FRONTEND=noninteractive
# Pinned to an immutable commit (master @ 2026-09-11, v2.7.1). Override with
# --build-arg EXTRACT_XISO_REF=<tag|sha> to update extract-xiso intentionally.
# renovate: datasource=git-refs depName=extract-xiso packageName=https://github.com/XboxDev/extract-xiso branch=master
ARG EXTRACT_XISO_REF=3f5b62cfe68f000b0e3c8a30104973f3a297948e
# hadolint ignore=DL3008
RUN apt-get update -o Acquire::Retries=3 && \
    apt-get install -y --no-install-recommends \
    git \
    build-essential \
    cmake \
    ca-certificates && \
    git clone https://github.com/XboxDev/extract-xiso.git /tmp/extract-xiso && \
    git -C /tmp/extract-xiso checkout "${EXTRACT_XISO_REF}" && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/extract-xiso

RUN cmake -S . -B build -DCMAKE_BUILD_TYPE=Release && \
    cmake --build build && \
    chmod +x build/extract-xiso && \
    build/extract-xiso -v

# ---------------------------------------------------------------------------
# nkit2iso builder stage: compile nkit2iso (NKit-shrunk GameCube/Wii image ->
# full .iso) from the vendored source in third_party/nkit2iso.
#
# Why vendored: the upstream repository, github.com/DonMikone/nkit2iso, was
# deleted or made private after release 4.5.0, so the old `git clone` here
# returned 404 and every fresh build failed at this stage. The pinned commit
# (b97129c) survives in the Go module proxy as
# github.com/DonMikone/nkit2iso@v0.1.1-0.20260718122450-b97129c157ed, and
# sum.golang.org's public transparency log records its hash. The vendored tree
# is that module zip, byte for byte. tests/test_vendored_nkit2iso.py recomputes
# the hash, and third_party/README.md records where the source came from and
# how it was checked. Don't edit files under third_party/nkit2iso. To update
# nkit2iso, re-vendor a new version and change NKIT2ISO_REF along with it.
#
# nkit2iso is MIT-licensed, pure Go with no third-party modules (stdlib only:
# crypto/aes, crypto/sha1, compress/zlib), so `go build` needs no network and
# compiles per-arch automatically. linux/amd64 and linux/arm64 buildx both
# work, same as the C builder stages. It needs its own stage rather than
# joining `builder` because it wants a Go toolchain (its go.mod requires
# 1.26.5, newer than Debian trixie's golang package), so the official golang
# image is used, digest-pinned like every other base here.
#
# The golang images set GOTOOLCHAIN=local, so the pinned image's own Go must
# satisfy go.mod and no newer toolchain is fetched mid-build. That is
# deliberate: if a re-vendored nkit2iso raises the requirement past this base,
# the build fails loudly here instead of quietly reaching out to the network.
#
# CGO_ENABLED=0 yields a static binary: nothing to add to the runtime stage's
# shared-library list.
# ---------------------------------------------------------------------------
FROM golang:1.27-trixie@sha256:9e90ede802d84ae4c908cea5ebd9751386bd5c925d94e51c45b38844341e4e50 AS nkit2iso-builder
ENV DEBIAN_FRONTEND=noninteractive
# The upstream commit the vendored source was taken from (main @ 2026-07-18,
# ahead of the v0.1.0 tag). It only feeds the version stamp below and does not
# select the source. tests/test_vendored_nkit2iso.py keeps it in step with the
# vendored module version.
ARG NKIT2ISO_REF=b97129c157edf704da5bbf65e6d9e642c843b922

WORKDIR /tmp/nkit2iso
COPY third_party/nkit2iso/ ./

# -ldflags stamps the pinned ref into `nkit2iso -version`; -s -w drops the debug
# tables (the binary is shipped, not debugged, in the image).
RUN CGO_ENABLED=0 go build -trimpath \
      -ldflags "-s -w -X main.version=${NKIT2ISO_REF}" \
      -o nkit2iso . && \
    chmod +x nkit2iso

# ---------------------------------------------------------------------------
# JWUDTool stage: fetch the pinned upstream release jar (Wii U .wud <-> .wux,
# GPL-3.0) and replace the commons-io it bundles.
#
# JWUDTool is a Maven fat jar that is architecture-independent, so it is
# downloaded rather than built: one pinned, SHA256-checked asset serves amd64
# and arm64 alike. The 0.4 release (2020, upstream unmaintained) shades in
# commons-io 2.6, which carries CVE-2021-29425 and CVE-2024-47554. The only
# commons-io call in the jar is FilenameUtils.getFullPathNoEndSeparator (from
# JNUSLib's FSTUtils), an API commons-io has kept binary-compatible across 2.x,
# so the bundled copy is swapped for a patched release from Maven Central (also
# SHA256-pinned). The pom.properties is swapped too, so scanners see the real
# version. `jwudtool -help` in the runtime stage smoke-tests the result.
#
# zip/unzip live only in this stage; the runtime image never needs them.
# DL3008 ignored for the same reason as the other builders (generic deps).
# ---------------------------------------------------------------------------
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS jwudtool-builder
ENV DEBIAN_FRONTEND=noninteractive
ARG JWUDTOOL_URL="https://github.com/Maschell/JWUDTool/releases/download/0.4/JWUDTool-0.4.jar"
ARG JWUDTOOL_SHA256="5654889d722ea673c3582b620d866197115307914f93ad326a8f658e4d88ae83"
# renovate: datasource=maven depName=commons-io:commons-io
ARG COMMONS_IO_VERSION="2.22.0"
ARG COMMONS_IO_SHA256="2b9a7b1f726fb86216dbd2c8321eabe0221dbd5b1be81c18e1cb53811b104758"
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# hadolint ignore=DL3008
RUN apt-get update -o Acquire::Retries=3 && \
    apt-get install -y --no-install-recommends \
    wget \
    zip \
    unzip \
    ca-certificates && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/jwudtool
RUN wget -q "${JWUDTOOL_URL}" -O JWUDTool.jar && \
    echo "${JWUDTOOL_SHA256}  JWUDTool.jar" | sha256sum -c - && \
    wget -q "https://repo1.maven.org/maven2/commons-io/commons-io/${COMMONS_IO_VERSION}/commons-io-${COMMONS_IO_VERSION}.jar" \
      -O commons-io.jar && \
    echo "${COMMONS_IO_SHA256}  commons-io.jar" | sha256sum -c - && \
    zip -q -d JWUDTool.jar 'org/apache/commons/io/*' 'META-INF/maven/commons-io/*' && \
    unzip -q commons-io.jar 'org/apache/commons/io/*' 'META-INF/maven/commons-io/*' && \
    zip -q -r JWUDTool.jar org META-INF && \
    unzip -p JWUDTool.jar META-INF/maven/commons-io/commons-io/pom.properties \
      | grep -qx "version=${COMMONS_IO_VERSION}"

# ---------------------------------------------------------------------------
# rom-converto builder stage: the pinned release binary for the build arch.
#
# DevYukine/rom-converto (MIT) is the converter RomM ships; this app runs the
# version RomM pins, v0.28.0, for Xbox 360 ISO -> ZAR. Upstream publishes plain
# per-arch binaries (no archive). The asset names say x64, not amd64, so
# TARGETARCH is mapped here. Each SHA-256 is the one in the release's own
# SHA256SUMS file; a mismatch fails the build.
# The glibc builds run on trixie-slim with no extra libraries. The runtime
# stage smoke-tests the binary with --version.
# DL3008 ignored for the same reason as the other builders (generic deps).
# ---------------------------------------------------------------------------
FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS rom-converto-builder
ENV DEBIAN_FRONTEND=noninteractive
ARG TARGETARCH
# renovate: datasource=github-releases depName=DevYukine/rom-converto extractVersion=^v(?<version>.+)$
ARG ROM_CONVERTO_VERSION="0.28.0"
ARG ROM_CONVERTO_SHA256_AMD64="8d8e5a4ba3975d0938cd03019863f44d508d553509e8c4760dbea94b7f4290e6"
ARG ROM_CONVERTO_SHA256_ARM64="382eb526b0e08e0f723b3f387b65eee17cd0b5461bed2d7a77d314158287b430"
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# hadolint ignore=DL3008
RUN apt-get update -o Acquire::Retries=3 && \
    apt-get install -y --no-install-recommends \
    wget \
    ca-certificates && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/rom-converto
RUN case "${TARGETARCH}" in \
      amd64) ASSET="rom-converto-cli-linux-x64"; EXPECTED_SHA256="${ROM_CONVERTO_SHA256_AMD64}" ;; \
      arm64) ASSET="rom-converto-cli-linux-arm64"; EXPECTED_SHA256="${ROM_CONVERTO_SHA256_ARM64}" ;; \
      *) echo "Unsupported architecture for rom-converto: ${TARGETARCH}" >&2; exit 1 ;; \
    esac && \
    wget -q "https://github.com/DevYukine/rom-converto/releases/download/v${ROM_CONVERTO_VERSION}/${ASSET}" \
      -O rom-converto && \
    echo "${EXPECTED_SHA256}  rom-converto" | sha256sum -c - && \
    chmod 755 rom-converto

# ---------------------------------------------------------------------------
# Frontend builder stage: compile the Svelte 5 SPA with Vite.
#
# Output is emitted to /build/static via vite.config.js (build.outDir),
# which the runtime stage copies into /static.  Multi-arch safe:
# node:lts-slim ships linux/amd64 and linux/arm64 manifests, and the SPA
# has no native dependencies so QEMU emulation under buildx works.
# ---------------------------------------------------------------------------
FROM node:lts-slim@sha256:a74d637856659a6f5bb7e8e815a0c9c0be1901711ae0d0279c1e8a53e8d0c27e AS frontend-builder
WORKDIR /build
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY vite.config.js svelte.config.js index.html ./
COPY src/ ./src/
ARG APP_VERSION=dev
ENV VITE_APP_VERSION=${APP_VERSION}
RUN npm run build

FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979 AS runtime

# ---------------------------------------------------------------------------
# Immutable pin: mame-tools 0.285+dfsg1-1 from snapshot.debian.org
#
# All runtime deps (libflac14, libsdl2-2.0-0, libutf8proc3, zlib1g, etc.)
# are satisfiable from trixie-slim's own repos; no foreign sources needed.
#
# snapshot.debian.org URLs are content-addressed and timestamp-locked;
# the .deb behind a given URL will never change.
# ---------------------------------------------------------------------------
ARG TARGETARCH

ARG MAME_TOOLS_SNAPSHOT="https://snapshot.debian.org/archive/debian/20260213T023117Z/pool/main/m/mame"
ARG MAME_TOOLS_VERSION="0.285+dfsg1-1"
ARG MAME_TOOLS_SHA256_AMD64="d99e82887aab57d9a66b2f1ffd80210aabeb064808a6d05f69af1584049fd195"
ARG MAME_TOOLS_SHA256_ARM64="6388bff0f6242dfd3a09c63c6e25ab94e0a64fe7cf2b3b0170f89ff7c13340a8"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Install system dependencies, pinned mame-tools, create wrapper script, and prepare venv
#
# DL3008 (pin apt versions) is intentionally ignored: mame-tools is pinned via
# the snapshot.debian.org .deb downloaded inside the RUN below; the remaining
# packages (python3, util-linux, gosu, etc.) are stable trixie security-tracked
# dependencies where pinning would block routine CVE patches.
#
# `apt-get upgrade` patches the packages that come with the base image itself
# (libc, perl-base, zlib, openssl...), which `apt-get install` would otherwise
# leave at whatever the pinned digest shipped. The release workflow rebuilds this
# stage without cache (no-cache-filters: runtime), so every release picks up the
# current Debian security updates here instead of reusing a months-old layer.
ENV DEBIAN_FRONTEND=noninteractive
# hadolint ignore=DL3008,DL3005
RUN apt-get update -o Acquire::Retries=3 && \
    apt-get upgrade -y --no-install-recommends && \
    apt-get install -y --no-install-recommends \
      python3 \
      python3-venv \
      util-linux \
      unrar-free \
      # unar/lsar (The Unarchiver, LGPL, Debian main): the rar tool's
      # extractor. Unlike unrar-free it reads RAR5 and multi-volume sets
      # (`.partN.rar` and `.rar` + `.r00`...), checking every CRC (#476).
      unar \
      p7zip-full \
      default-jre-headless \
      wget \
      unzip \
      zstd \
      bash \
      gosu \
      liblz4-1 \
      libuv1t64 \
      libdeflate0 \
      zlib1g \
      ca-certificates && \
    # Install dolphin-emu (packaged for both amd64 and arm64 on trixie; kept
    # non-fatal in case a future/unsupported TARGETARCH has no build)
    (apt-get install -y --no-install-recommends dolphin-emu || \
      echo "WARNING: dolphin-emu install failed on ${TARGETARCH}; continuing without it") && \
    # --- Install pinned mame-tools from snapshot ---
    MAME_DEB="mame-tools_${MAME_TOOLS_VERSION}_${TARGETARCH}.deb" && \
    if [ "$TARGETARCH" = "amd64" ]; then \
      EXPECTED_SHA256="${MAME_TOOLS_SHA256_AMD64}"; \
    elif [ "$TARGETARCH" = "arm64" ]; then \
      EXPECTED_SHA256="${MAME_TOOLS_SHA256_ARM64}"; \
    else \
      echo "Unsupported architecture: ${TARGETARCH}" >&2; exit 1; \
    fi && \
    wget -q "${MAME_TOOLS_SNAPSHOT}/${MAME_DEB}" -O /tmp/mame-tools.deb && \
    echo "${EXPECTED_SHA256}  /tmp/mame-tools.deb" | sha256sum -c - && \
    dpkg -i /tmp/mame-tools.deb || apt-get install -y -f --no-install-recommends && \
    rm /tmp/mame-tools.deb && \
    # --- Verify chdman version (capture fully to avoid SIGPIPE under pipefail) ---
    CHDMAN_VER="$(chdman 2>&1 || true)" && echo "$CHDMAN_VER" | grep -q "0\.285" && \
    # --- Clean up ---
    rm -rf /var/lib/apt/lists/* && \
    # Only create dolphin-tool wrapper if the binary exists
    if command -v /usr/games/dolphin-tool >/dev/null 2>&1; then \
      printf '#!/bin/bash\nexec /usr/games/dolphin-tool "$@"\n' > /usr/local/bin/dolphin-tool && \
      chmod +x /usr/local/bin/dolphin-tool; \
    fi && \
    python3 -m venv /opt/venv && \
    /opt/venv/bin/pip install --no-cache-dir "pip>=25.3"

ENV PATH="/opt/venv/bin:$PATH"

COPY requirements.txt /app/
# This also installs `nsz` (Nintendo Switch NSP/XCI <-> NSZ/XCZ), which lands on
# PATH at /opt/venv/bin/nsz. nsz needs the operator's own prod.keys mounted at
# runtime (SWITCH_KEYS); no keys are baked into this image.
#
# pip is uninstalled afterwards: nothing installs packages at runtime, and pip
# vendors its own copies of urllib3, certifi, msgpack and setuptools'
# pkg_resources that would otherwise ship in the image and be flagged by
# scanners whenever pip's release lags theirs.
RUN pip install --no-cache-dir -r /app/requirements.txt && \
    pip uninstall -y pip

# Install z3ds_compressor from builder stage (CMake emits it under build/)
COPY --from=builder /tmp/z3ds/build/z3ds_compressor /usr/local/bin/z3ds_compressor

# Install maxcso from its builder stage (PSP/PS2 ISO <-> CSO/ZSO)
COPY --from=maxcso-builder /tmp/maxcso/maxcso /usr/local/bin/maxcso

# Install makeps3iso from its builder stage (decrypted PS3 folder -> .iso).
# GPL-3.0, shipped unmodified as a standalone binary (see the builder stage).
COPY --from=makeps3iso-builder /tmp/ps3iso-utils/makeps3iso/makeps3iso /usr/local/bin/makeps3iso

# Install JWUDTool (Wii U .wud <-> .wux) from its stage (the pinned release jar
# with its bundled commons-io replaced) and a launcher that execs it, so the
# app spawns one process it can signal/track like any other tool binary (the
# `exec` matters: without it the shell, not the JVM, would be the tracked PID).
# MaxRAMPercentage replaces the JVM's 25 %-of-RAM default heap, which is tight
# for the ~760k-entry sector-hash map a full disc build allocates.
COPY --from=jwudtool-builder --chmod=644 /tmp/jwudtool/JWUDTool.jar /usr/local/share/jwudtool/JWUDTool.jar
RUN printf '#!/bin/sh\nexec java -XX:MaxRAMPercentage=75.0 -jar /usr/local/share/jwudtool/JWUDTool.jar "$@"\n' \
      > /usr/local/bin/jwudtool && \
    chmod +x /usr/local/bin/jwudtool && \
    jwudtool -help > /dev/null

# Install extract-xiso from its builder stage (Xbox / Xbox 360 ISO -> XISO).
# Modified-BSD: the license text ships with the binary, as it requires.
COPY --from=extract-xiso-builder /tmp/extract-xiso/build/extract-xiso /usr/local/bin/extract-xiso
COPY --from=extract-xiso-builder /tmp/extract-xiso/LICENSE.TXT /usr/share/doc/extract-xiso/LICENSE.TXT

# Install rom-converto from its stage (the pinned, SHA-256-checked v0.28.0
# release; Xbox 360 ISO -> ZAR). --version runs no update check.
COPY --from=rom-converto-builder /tmp/rom-converto/rom-converto /usr/local/bin/rom-converto
RUN rom-converto --version > /dev/null

# Install nkit2iso from its builder stage (NKit-shrunk GC/Wii image -> .iso),
# built from the vendored third_party/nkit2iso. MIT, statically linked (CGO_ENABLED=0), so it needs no extra runtime libs.
COPY --from=nkit2iso-builder /tmp/nkit2iso/nkit2iso /usr/local/bin/nkit2iso

# Copy application
COPY app/ /app/
# Bring in tracked static assets (images, etc.) and then overlay the
# Vite-built SPA (index.html + hashed assets/) from the frontend-builder
# stage. emptyOutDir=false in vite.config.js, plus this ordering, keeps
# /static/images alongside the generated /static/index.html + /static/assets.
COPY static/ /static/
COPY --from=frontend-builder /build/static/ /static/
COPY migrations/ /migrations/
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
# `compressatorium convert|verify` (app/cli.py), also what CHD_MODE=cli runs.
COPY scripts/compressatorium /usr/local/bin/compressatorium
RUN chmod +x /usr/local/bin/compressatorium

WORKDIR /app

# Version injected from GitHub release tag at build time
ARG APP_VERSION=dev
ENV APP_VERSION=${APP_VERSION}

# Configuration
ENV COMPRESSATORIUM_MOUNT_ROOT="/data"
# Named, not left to the default, so the job lock dir is /config/locks in every
# container that mounts /config (the web UI, a CLI container): see
# config._default_lock_dir.
ENV CHD_DATA_DIR="/config"
ENV CHD_MODE="webui"
ENV CHDMAN_MODE="createcd"
ENV MAX_CONCURRENT_JOBS=1
# Process-priority defaults (nice 10, ioprio best-effort/6) come from the
# application config, NOT baked image ENV. Baking COMPRESSATORIUM_TOOL_* here
# would shadow the legacy CHD_CHDMAN_* aliases (which have lower precedence),
# so `docker run -e CHD_CHDMAN_NICE=5` would be silently ignored. Leaving them
# unset lets either the new or legacy env override take effect.
ENV PYTHONUNBUFFERED=1

# Default volume mount point
VOLUME ["/data/games"]

# Expose web port
EXPOSE 8080

# Health check (only applies in webui mode). A server waiting for the Rule
# scheduler lock (a `run-rules` pass holds it, #307) has not opened its port
# yet; while it waits it keeps <lock dir>/scheduler.waiting.<hostname>, which
# counts as healthy. It needs a shell for the tests below, so not JSON notation.
# hadolint ignore=DL3025
HEALTHCHECK --interval=30s --timeout=10s --start-period=10s --retries=3 \
    CMD if [ "${CHD_MODE:-webui}" = "cli" ]; then \
            exit 0; \
        fi; \
        if [ -e "${CHD_CONCURRENCY_LOCK_DIR:-${CHD_DATA_DIR:-/config}/locks}/scheduler.waiting.$(hostname)" ]; then \
            exit 0; \
        fi; \
        if [ "$(/usr/bin/id -u)" = "0" ]; then \
            /usr/sbin/gosu converter /opt/venv/bin/python3 -c "import urllib.request; urllib.request.urlopen('http://localhost:8080/health')"; \
        else \
            /opt/venv/bin/python3 -c "import urllib.request; urllib.request.urlopen('http://localhost:8080/health')"; \
        fi

# Create runtime user/group (pinned to 999:999) and prepare ownership for entrypoint privilege drop
RUN groupadd -r -g 999 converter && useradd -r -u 999 -g converter -s /sbin/nologin converter \
    && chown -R converter:converter /app /static /opt/venv \
    && mkdir -p /data/games /config \
    && chown converter:converter /data/games /config

# nosemgrep: dockerfile.security.missing-user-entrypoint.missing-user-entrypoint
# The container deliberately starts as root so entrypoint.sh can honour the
# PUID/PGID env vars (`usermod`/`groupmod`/`chown` require root) before
# `exec gosu converter "$0" "$@"` drops privileges to the unprivileged
# converter user (uid 999) for the actual application.  Adding `USER` here
# would prevent the runtime UID/GID remap that lets the container write
# host-correct ownership on bind-mounted volumes.
ENTRYPOINT ["/entrypoint.sh"]
