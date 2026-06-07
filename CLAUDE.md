# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

This is **not** an F´ (F Prime) flight software project — it is the centralized **build-environment** repo for such projects. It produces Rocky Linux Docker images and hosts a reusable GitHub Actions workflow that downstream FSW repos consume. The model is **hub-and-spoke**: this repo is the hub; downstream FSW projects are thin spokes that supply only configuration.

The entire codebase is a `Dockerfile`, two shell scripts, two workflows, and a downstream example template. There is no application code, test suite, or linter — "development" here means changing image build logic, the username-spoof scripts, or CI wiring.

## Commands

There is no test/lint harness. Validation is done by building the images and running verification commands.

```sh
# Build the two image stages locally
docker build --target fprime-base-core   -t fprime-base-core .   # Rocky + Python + aarch64 ARM toolchain
docker build --target fprime-target-vxworks -t fprime-vxworks .  # adds nss_wrapper, developer user, WR paths

# Test the Rocky 9 upgrade path locally
docker build --build-arg ROCKY_VERSION=9 --target fprime-base-core -t test-rocky9 .

# Verify aarch64 toolchain is present and ARM_TOOLS_PATH is set
docker run --rm fprime-base-core /opt/toolchains/bin/aarch64-none-linux-gnu-gcc -v
docker run --rm fprime-base-core sh -c 'echo $ARM_TOOLS_PATH'

# Verify the nss_wrapper username spoof (simulate an arbitrary CI runner UID)
docker run --rm --user 4321:4321 -e CONTAINER_USER_NAME=alice fprime-vxworks whoami   # => alice
```

**On Apple Silicon, add `--platform linux/amd64` to every `docker build` AND `docker run` above.**
These images are amd64: the pinned ARM GNU toolchain (`ARM_GNU_TARBALL`) is the x86_64-host
cross-compiler — it targets aarch64 but *runs* on x86_64, matching the x86_64 CI runners that
publish the images. On an arm64 Mac, `docker build` defaults to a native arm64 base and the
toolchain verification step (`aarch64-none-linux-gnu-gcc -v`, [Dockerfile](Dockerfile) line 38)
crashes under Rosetta with `rosetta error: failed to open elf at /lib64/ld-linux-x86-64.so.2`
(exit 133). Forcing `linux/amd64` makes the whole image x86_64 and consistent — it builds/runs
under emulation (correct, just slower). The omission bites only on arm64 hosts; x86_64 CI is
unaffected.

## The core problem this repo solves: username spoofing

Wind River VxWorks license checks must see a *specific* username, but containers run under arbitrary UIDs (CI runner UIDs, host UIDs in devcontainers) that have no matching `/etc/passwd` entry. The fix throughout is **`nss_wrapper`** (`LD_PRELOAD=libnss_wrapper.so` plus a synthetic passwd/group map at `/tmp/user-mapping`), which makes `whoami`/`getpwuid` return the desired name without root or real account changes.

**The spoof machinery lives in `fprime-base-core`, so *every* image inherits it** — not just VxWorks. It is a hard requirement only for VxWorks, but all targets carry it for consistency (identical entrypoint, identical `whoami` behavior). VxWorks (stage 2) adds only Wind River paths on top.

The spoofed name is **configurable** via the `CONTAINER_USER_NAME` env var (the entrypoint reads it; defaults to `developer` if unset).

Each image is **consumed two ways**, and each injects the spoof at a different point — this is the key architectural fact:

- **CI mode** — the container runs the image `ENTRYPOINT` ([scripts/user-entrypoint.sh](scripts/user-entrypoint.sh)). It writes the passwd/group map for the current UID and `exec`s the command under `LD_PRELOAD`. `CONTAINER_USER_NAME` is set by [central-build.yml](.github/workflows/central-build.yml) from repo Variable `CI_USER_NAME` (default `ci-user`), applied to **all** targets.
- **Devcontainer mode** — VS Code **bypasses the image ENTRYPOINT**, so the entrypoint never runs. Instead [scripts/devcontainer-init.sh](scripts/devcontainer-init.sh) runs as root via `onCreateCommand`, and `remoteEnv` in `devcontainer.json` carries `LD_PRELOAD` + the nss_wrapper paths to *every* process VS Code spawns (shells, language servers, tasks, extensions). Devcontainer-init also aligns the `developer` user's UID/GID to the workspace owner so bind-mounted host files stay writable.

When changing spoof behavior, remember **both paths must stay in sync** and produce identical results (`whoami` == host/runner username). Editing only the entrypoint will silently leave devcontainers broken, and vice versa.

> Note: [scripts/devcontainer-init.sh](scripts/devcontainer-init.sh) and [examples/fsw-template/.devcontainer/devcontainer-init.sh](examples/fsw-template/.devcontainer/devcontainer-init.sh) are currently byte-identical copies. If you edit one, edit the other.

**Dotfiles:** supported via the standard per-developer VS Code `dotfiles.repository` user setting (not committed to the repo). Confirmed working under the spoof/UID setup. Two constraints to preserve: dotfiles install into `/home/developer`, which is only writable *after* `devcontainer-init.sh` chowns it to the aligned UID (the `onCreateCommand` runs before dotfiles install, so order holds — don't make that chown selective without re-checking); and dotfile scripts see the **spoofed** `whoami`/`$USER`, not `developer`.

## Dockerfile structure

Two stages in [Dockerfile](Dockerfile):

1. `fprime-base-core` (hub) — Rocky base + cmake/ninja/git/gcc, Python 3.12, `fprime-tools`/`fprime-gds` from PyPI, and the official ARM GNU toolchain (triple `aarch64-none-linux-gnu`, pinned to `10.2-2020.11`) unpacked to `/opt/toolchains`. Also holds the **shared spoof machinery**: `nss_wrapper`, `sudo`, the passwordless `developer` user (UID/GID 1000), `/tmp/user-mapping`, the `user-entrypoint.sh` ENTRYPOINT, and `USER developer`. Serves the `aarch64-linux` (Raspberry Pi 5) target directly.
2. `fprime-target-vxworks` (spoke) — `FROM fprime-base-core`, adds **only** the Wind River specifics. The VxWorks toolchain is **installed into the image** from an internal Artifactory tarball (`WIND_TARBALL_URL` build-arg) unpacked to `/opt/windriver`, so the image is **self-contained — no host `/opt/windriver` bind mount** in CI or devcontainers. `WIND_TARBALL_URL` defaults to empty: the build then leaves `/opt/windriver` empty (image still builds, spoof still works, but VxWorks compiles won't until a URL is supplied). Artifactory credentials come from a BuildKit secret (`--mount=type=secret,id=wind_netrc`), never a build-arg, so they don't leak into the published image's layers. Also sets `WIND_HOME`/`WIND_BASE`. Everything else (spoof, ARM toolchain, user, entrypoint) is inherited. The license daemon is still reached over the network via `WIND_LIC_PROXY` at runtime — only the *toolchain* moved into the image, not the license.

### Conventions baked into the Dockerfile

- **Rocky version is the only OS-version knob.** `ARG ROCKY_VERSION=8`. The single version-specific step (enabling `powertools` on 8, renamed `crb` on 9) is auto-selected from the version number — no other code branches on it. Migrating to Rocky 9 is a config change (set repo Variable `ROCKY_VERSION=9`), not a code change.
- **No hardcoded org/registry names.** Everything is parameterized so a fork publishes to its own namespace and an Artifactory mirror can be used purely via repo Variables/Secrets. `BASE_REGISTRY` (must end in `/`) prefixes the `FROM` base image to route it through a pull-through mirror.
- The ARM toolchain triple `aarch64-none-linux-gnu` is exactly what F´'s toolchain CMake file expects — do not change it.

## CI architecture

- [build-and-publish.yml](.github/workflows/build-and-publish.yml) — builds both image stages (matrix) and pushes to the registry. Triggers on changes to `Dockerfile`/`scripts/**`. Uses `GITHUB_TOKEN` for GHCR, falls back to `REGISTRY_USERNAME`/`REGISTRY_PASSWORD` secrets for any other registry.
- [central-build.yml](.github/workflows/central-build.yml) — the **reusable** workflow (`workflow_call`) that downstream FSW repos call. Picks the image and runner from the `target` input: `vxworks7` → `fprime-vxworks` on a `self-hosted` runner; everything else (e.g. `aarch64-linux`) → `fprime-base-core` on `ubuntu-latest`. There is **no `/opt/windriver` bind mount** — the toolchain is baked into the image, so `vxworks7` stays on `self-hosted` only for network reachability of the Wind River license server (`WIND_LIC_PROXY`); if that server is reachable from GitHub-hosted runners, it could move to `ubuntu-latest` too. The build itself is just `fprime-util generate <target>` + `fprime-util build <target>`. `CONTAINER_USER_NAME` is set from `CI_USER_NAME` (default `ci-user`) for **all** targets — no per-target username branching.

Registry/namespace are resolved from repo Variables (`IMAGE_REGISTRY` default `ghcr.io`, `IMAGE_NAMESPACE` default `github.repository_owner`) in both workflows — keep that defaulting consistent if you touch either.

## Downstream contract (examples/fsw-template)

[examples/fsw-template/](examples/fsw-template/) shows the exact shape a consuming FSW repo needs. When you change the spoof scripts, the image interface, or the workflow inputs, update this template to match — it is the documented contract. The two edit points a downstream user touches are the `image:` line in `devcontainer.json` and the `uses:` path in their CI to point at this repo's `central-build.yml`.

## Configuration reference

Behavior is driven by GitHub repo Variables/Secrets and a couple of build args; see the tables in [README.md](README.md) (`ROCKY_VERSION`, `WIND_LIC_PROXY`, `WIND_TARBALL_URL`, `CI_USER_NAME`, `IMAGE_REGISTRY`, `IMAGE_NAMESPACE`, `BASE_REGISTRY`, and the `REGISTRY_USERNAME`/`REGISTRY_PASSWORD`/`WIND_NETRC` secrets). Artifactory routing currently covers Docker image pull/push **and the Wind River toolchain tarball** (`WIND_TARBALL_URL` + `WIND_NETRC`); PyPI, the ARM toolchain tarball, and dnf/RPM repos still reach the public internet (README "Extending Artifactory coverage").

## VOXL2 (future target)

Deliberately not yet implemented. The QRB5165 toolchain ships only inside ModalAI's Ubuntu-based `voxl-cross` image with no standalone tarball, so it cannot sit on the shared Rocky base. The intended approach is a *separate* Dockerfile stage `FROM modalai/voxl-cross`, intentionally breaking the single-Rocky-base uniformity for that one target.
