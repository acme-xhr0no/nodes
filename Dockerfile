# Self-contained node sync image used by Dokploy/Compose. Scripts are mirrored
# from the acme-sops-shared-certificates toolkit (source of truth); refresh with
# ./refresh-from-toolkit.sh.

FROM alpine:3.20

ARG SOPS_VERSION=3.9.4
ARG TARGETARCH

ENV PATH="/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin"

# bash:           entrypoint + sync-wildcard-cert.sh
# git/openssh:    pull the certificates repo over SSH
# age:            sops decryption backend
# curl/ca-certs:  fetch the sops release
# coreutils:      GNU sha256sum/getent etc. (consistent behaviour with host)
# tini:           PID 1 init (reaps children, forwards signals)
# tzdata:         correct local time in logs
# podman-remote:  client only (no engine); needed for RELOAD_MODE=socket to
#                 `podman exec` the service containers through the mounted
#                 socket. Installed as /usr/local/bin/podman.
# docker-cli: client only (no daemon); alternative exec path for RELOAD_MODE=socket on docker-compose hosts
RUN apk add --no-cache \
      bash \
      git \
      openssh-client \
      age \
      curl \
      ca-certificates \
      coreutils \
      tini \
      tzdata \
      docker-cli \
      podman-remote

# The Alpine package ships the client as `podman-remote`; the entrypoint and
# the usual tooling expect `podman`. This is a symlink, not the engine.
RUN ln -sf /usr/bin/podman-remote /usr/local/bin/podman; \
    podman --version

# sops: pinned release binary (asset name pattern: sops-v<ver>.linux.<arch>).
# TARGETARCH is set by BuildKit/podman (amd64 or arm64); fall back to uname -m
# for builders that do not define it.
RUN set -eux; \
    arch="${TARGETARCH:-}"; \
    if [ -z "$arch" ]; then \
      case "$(uname -m)" in \
        x86_64|amd64) arch=amd64 ;; \
        aarch64|arm64) arch=arm64 ;; \
        *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;; \
      esac; \
    fi; \
    case "$arch" in \
      amd64|arm64) ;; \
      *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /usr/local/bin/sops \
      "https://github.com/getsops/sops/releases/download/v${SOPS_VERSION}/sops-v${SOPS_VERSION}.linux.${arch}"; \
    chmod 755 /usr/local/bin/sops; \
    sops --version

COPY entrypoint.sh /entrypoint.sh
RUN chmod 755 /entrypoint.sh

COPY sync-wildcard-cert.sh /usr/local/bin/sync-wildcard-cert.sh
RUN chmod 755 /usr/local/bin/sync-wildcard-cert.sh

# Working directories used by the entrypoint defaults. The repo directory is a
# named volume; the output directory is the volume shared with service
# containers.
RUN mkdir -p /opt/internal-certs /etc/ssl/internal /var/lib

ENTRYPOINT ["/entrypoint.sh"]
CMD ["oneshot"]
