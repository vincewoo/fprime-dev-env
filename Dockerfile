# ===== STAGE 1: Common Core (Hub) — Rocky (8 today, 9-ready) =====
# Bump ROCKY_VERSION to 9 for migration. ENABLE_REPO auto-selects powertools (8) vs crb (9),
# but can be overridden at build time. This is the ONLY Rocky-version-specific knob in the image.
ARG ROCKY_VERSION=8
# Base image registry prefix. Empty = Docker Hub (public default). Set to an Artifactory
# Docker registry (e.g. "artifactory.example.com/docker-remote/") to pull through your mirror.
# MUST include a trailing slash if non-empty.
ARG BASE_REGISTRY=
# Pin so aarch64 builds are reproducible; matches F´'s documented cross-compilation tutorial.
ARG ARM_GNU_VERSION=10.2-2020.11
ARG ARM_GNU_TARBALL=gcc-arm-10.2-2020.11-x86_64-aarch64-none-linux-gnu.tar.xz

FROM ${BASE_REGISTRY}rockylinux:${ROCKY_VERSION} AS fprime-base-core
ARG ROCKY_VERSION
ARG ENABLE_REPO=
ARG ARM_GNU_VERSION
ARG ARM_GNU_TARBALL

RUN set -eux; \
    REPO="${ENABLE_REPO:-$( [ "${ROCKY_VERSION%%.*}" -ge 9 ] && echo crb || echo powertools )}"; \
    dnf install -y dnf-plugins-core epel-release; \
    dnf config-manager --set-enabled "$REPO"; \
    dnf update -y

RUN dnf install -y \
        make cmake ninja-build git gcc gcc-c++ wget curl xz tar findutils \
        python3.12 python3.12-pip python3.12-devel \
 && alternatives --install /usr/bin/python3 python3 /usr/bin/python3.12 1 \
 && python3.12 -m pip install --no-cache-dir --upgrade pip \
 && python3.12 -m pip install --no-cache-dir fprime-tools fprime-gds

# Official ARM GNU toolchain for F´ aarch64-linux target (Raspberry Pi 5 etc.)
# Triple: aarch64-none-linux-gnu — F´'s toolchain CMake file expects exactly this.
RUN set -eux; \
    mkdir -p /opt/toolchains; \
    curl -Ls "https://developer.arm.com/-/media/Files/downloads/gnu-a/${ARM_GNU_VERSION}/binrel/${ARM_GNU_TARBALL}" \
      | tar -JC /opt/toolchains --strip-components=1 -x; \
    /opt/toolchains/bin/aarch64-none-linux-gnu-gcc -v

ENV ARM_TOOLS_PATH=/opt/toolchains
ENV PATH="/opt/toolchains/bin:${PATH}"

# ----- Username spoof machinery (shared by ALL targets) -----
# nss_wrapper lets whoami/getpwuid return a chosen name under an arbitrary UID without
# root or real account changes. VxWorks license checks REQUIRE this; other targets inherit
# it for consistency so every image behaves identically (same entrypoint, same `whoami`).
RUN dnf install -y nss_wrapper sudo \
 && mkdir -p /tmp/user-mapping && chmod 1777 /tmp/user-mapping

RUN groupadd --gid 1000 developer \
 && useradd --uid 1000 --gid developer -m -s /bin/bash developer \
 && echo "developer ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/developer \
 && chmod 0440 /etc/sudoers.d/developer

COPY scripts/user-entrypoint.sh /usr/local/bin/user-entrypoint.sh
RUN chmod +x /usr/local/bin/user-entrypoint.sh

USER developer
ENV HOME=/home/developer
WORKDIR /home/developer

# CI runs the container so this ENTRYPOINT fires and spoofs the username for the current UID.
# Devcontainers bypass it and reproduce the spoof via devcontainer-init.sh + remoteEnv instead.
ENTRYPOINT ["/usr/local/bin/user-entrypoint.sh"]
CMD ["/bin/bash"]


# ===== STAGE 2: VxWorks 7 Variant (Spoke) — adds Wind River only =====
# The spoof (nss_wrapper, developer user, entrypoint) is inherited from fprime-base-core.
# This stage adds only the VxWorks-specific Wind River paths/mount point.
FROM fprime-base-core AS fprime-target-vxworks

USER root
# Expected Wind River mount point; the actual WR install is bind-mounted at runtime.
RUN mkdir -p /opt/windriver && chown developer:developer /opt/windriver
ENV WIND_HOME=/opt/windriver
ENV WIND_BASE=/opt/windriver/vxworks-7
USER developer
