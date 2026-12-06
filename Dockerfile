# Build stage — pinned by digest; Dependabot proposes digest bumps.
FROM rust:1.100-slim-trixie@sha256:391b75c3f92c9be38199a8c5b93a4e05394f1b33e288aac99f327706f918a578 AS builder

# Install build dependencies
RUN apt-get update && \
    apt-get install -y --no-install-recommends build-essential pkg-config libssl-dev git cmake && \
    rm -rf /var/lib/apt/lists/*

# Cuprate release tag / branch to build
# renovate: datasource=github-releases depName=Cuprate/cuprate
ARG CUPRATE_TAG=cuprated-0.1.0-preview
# The exact commit CUPRATE_TAG must resolve to. Pinning this hash means a moved or
# force-pushed upstream tag fails the build instead of silently producing a
# different binary. Always bump this in lockstep with CUPRATE_TAG.
# Only skipped when CUPRATE_TAG=main (a moving branch that cannot be pinned).
ARG CUPRATE_COMMIT_HASH=318c2dea4eb404ac4ecf2bea87c1a4696b0198cc
# Allocator feature (matches upstream Docker default)
ARG FEATURES=jemalloc

# Clone the Cuprate repository
WORKDIR /usr/src

# Shallow fetch of just the ref being built (~4 MB) instead of a full clone plus
# `git fetch --all --tags`. `constants/build.rs` derives the binary's COMMIT from
# `git show -s --format=%H`, which only needs HEAD, so a depth-1 checkout of the
# tag yields the same commit hash as a full clone. `--detach` keeps HEAD on the
# fetched commit, as checking out a tag would.
RUN git init -q /usr/src/cuprate && \
    git -C /usr/src/cuprate remote add origin https://github.com/Cuprate/cuprate.git && \
    if [ "$CUPRATE_TAG" != "main" ]; then \
        git -C /usr/src/cuprate fetch --depth 1 origin "refs/tags/${CUPRATE_TAG}" && \
        git -C /usr/src/cuprate checkout --detach FETCH_HEAD && \
        { test "$(git -C /usr/src/cuprate rev-parse HEAD)" = "${CUPRATE_COMMIT_HASH}" || \
            { echo "error: ${CUPRATE_TAG} resolves to $(git -C /usr/src/cuprate rev-parse HEAD), expected ${CUPRATE_COMMIT_HASH}" >&2; exit 1; }; }; \
    else \
        git -C /usr/src/cuprate fetch --depth 1 origin HEAD && \
        git -C /usr/src/cuprate checkout --detach FETCH_HEAD; \
    fi
WORKDIR /usr/src/cuprate

# Build the project with BuildKit cache mounts for cargo
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/usr/local/cargo/git \
    --mount=type=cache,target=/usr/src/cuprate/target \
    cargo build --release --locked --bin cuprated --features "$FEATURES" && \
    cp target/release/cuprated /usr/local/bin/cuprated

# Drop DWARF debug info (~9 MB). --strip-debug, not --strip-unneeded: cuprate
# sets `strip = "none"` to keep panic stack traces, so backtraces keep function
# names. --strip-unneeded saves 0.65 MB more compressed, without the names.
RUN strip --strip-debug /usr/local/bin/cuprated

# Runtime stage — pinned by digest, as above.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

# OCI image labels
ARG BUILD_DATE
ARG VCS_REF
ARG VERSION
LABEL org.opencontainers.image.title="cuprate-docker" \
      org.opencontainers.image.description="Docker image for Cuprate, an alternative Monero node implementation written in Rust" \
      org.opencontainers.image.url="https://github.com/hundehausen/cuprate-docker" \
      org.opencontainers.image.source="https://github.com/hundehausen/cuprate-docker" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.version="${VERSION}"

# Install runtime dependencies and apply latest security patches. No wget: the
# healthcheck uses bash's /dev/tcp, and wget would pull in ~12 MB of TLS
# libraries for a single GET.
RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates && \
    rm -rf /var/lib/apt/lists/*

# Defense-in-depth: Debian's base image ships setuid-root helpers (mount(8),
# su(1), passwd(1), ...). The node runs as a non-privileged user with all
# capabilities dropped and no-new-privileges enforced at deploy time (see
# docker-compose.yml), but remove the bits anyway so no helper in the image can
# ever be used to gain root after a compromise. chmod, not delete, so packages
# keep their files intact.
RUN find / -xdev -type f -perm /4000 -exec chmod u-s {} + && \
    find / -xdev -type f -perm /2000 -exec chmod g-s {} +

# Create a cuprate user
RUN useradd -m -u 1000 -s /usr/sbin/nologin cuprate

# Create directories for Cuprate data, config, and cache
RUN mkdir -p /home/cuprate/.local/share/cuprate \
             /home/cuprate/.config/cuprate \
             /home/cuprate/.cache/cuprate \
    && chown -R cuprate:cuprate /home/cuprate

# Copy the binary from the builder stage
COPY --from=builder /usr/local/bin/cuprated /usr/local/bin/

# Healthcheck script: resolves the RPC endpoint from the daemon's argv and config.
COPY --chmod=0755 healthcheck.sh /usr/local/bin/healthcheck.sh

# Ship a default config so the image works standalone (e.g. CI smoke tests).
# A bind-mounted ./config (as in docker-compose.yml) shadows this path and wins.
COPY --chown=cuprate:cuprate config/Cuprated.toml /home/cuprate/.config/cuprate/Cuprated.toml

# Set the user
USER cuprate
WORKDIR /home/cuprate
ENV HOME=/home/cuprate

# Probes the RPC endpoint the node actually serves; see healthcheck.sh.
HEALTHCHECK --interval=60s --timeout=10s --start-period=120s --retries=3 \
  CMD /usr/local/bin/healthcheck.sh

# Expose P2P ports (mainnet, testnet, stagenet)
EXPOSE 18080/tcp 28080/tcp 38080/tcp
# Expose restricted RPC ports (mainnet, testnet, stagenet)
EXPOSE 18089/tcp 28089/tcp 38089/tcp

# Default command
ENTRYPOINT ["cuprated"]
CMD ["--config-file", "/home/cuprate/.config/cuprate/Cuprated.toml"]
