# fprime-dev-env

Central build-environments repository for F´ (F Prime) embedded flight software, using a
**hub-and-spoke** model: this repo builds Rocky Linux Docker images and hosts reusable GitHub
Actions workflows that downstream FSW projects consume with thin configuration.

## Targets

| Target | Image | F´ build target |
|---|---|---|
| VxWorks 7 | `ghcr.io/<owner>/fprime-vxworks` | `vxworks7` |
| Raspberry Pi 5 / aarch64 | `ghcr.io/<owner>/fprime-base-core` | `aarch64-linux` |
| VOXL2 | _deferred_ — see [VOXL2 note](#voxl2-future-target) | — |

## Architecture

```
fprime-dev-env (this repo)
├── Dockerfile               # multi-stage: fprime-base-core → fprime-target-vxworks
├── scripts/
│   ├── user-entrypoint.sh   # CI: nss_wrapper spoof, baked into BOTH images (whoami == chosen user)
│   └── devcontainer-init.sh # Dev: UID/GID align + nss_wrapper map for VS Code
├── .github/workflows/
│   ├── build-and-publish.yml  # builds & pushes images to GHCR
│   └── central-build.yml      # reusable workflow called by downstream FSW repos
└── examples/fsw-template/   # reference downstream FSW project layout
```

### Username spoofing (all images)

The username-spoof machinery (`nss_wrapper`, the `developer` user, and the
`user-entrypoint.sh` ENTRYPOINT) lives in **`fprime-base-core`**, so **every** image
inherits it — not just VxWorks. It is a strict requirement only for VxWorks (Wind River
license checks must see a specific username), but all targets carry it for consistency, so
the spoofed `whoami` and the same entrypoint behave identically everywhere.

The spoofed name is **configurable** via `CONTAINER_USER_NAME`. In CI it comes from the
repo Variable `CI_USER_NAME` (default `ci-user`); see `central-build.yml`.

Each image is consumed two ways, and each injects the spoof at a different point:

**CI mode:** The container runs the image's `ENTRYPOINT` (`user-entrypoint.sh`), which
writes a synthetic `/etc/passwd` entry for the current UID and injects `LD_PRELOAD=libnss_wrapper.so`
before exec-ing the build. `CONTAINER_USER_NAME` is set from `CI_USER_NAME`.

**Devcontainer mode:** VS Code Dev Containers bypass the image entrypoint. Instead:
1. `onCreateCommand` runs `devcontainer-init.sh` as root, which aligns the `developer`
   user's UID/GID to the workspace owner (so bind-mounted files are writable), then
   writes the nss_wrapper map file.
2. `remoteEnv` in `devcontainer.json` carries `LD_PRELOAD` and the nss_wrapper paths to
   *every* process VS Code starts (shells, language servers, tasks, extensions).
   `CONTAINER_USER_NAME` is set to the host username (`${localEnv:USER}`).

Both paths produce identical behaviour: `whoami` returns the chosen username, satisfying
Wind River. Only the injection point differs.

## Forking this repo

No hardcoded org names exist in CI logic. Images use `${{ github.repository_owner }}`
as the GHCR namespace, so a fork publishes to its own namespace without any edits.

The one place you edit after forking a downstream project:
```jsonc
// examples/fsw-template/.devcontainer/devcontainer.json
"image": "ghcr.io/YOUR-ORG/fprime-vxworks:latest"
```

## Rocky 9 upgrade path

The Dockerfile uses `ARG ROCKY_VERSION=8`. The only Rocky-8-specific step (enabling the
`powertools` repo, renamed `crb` in Rocky 9) is auto-selected based on the version number.

To migrate to Rocky 9:
1. Set the GitHub repo Variable `ROCKY_VERSION=9` (Settings → Variables → Actions).
2. Re-run the `build-and-publish` workflow.

No code changes are required. For a local build:
```sh
docker build --build-arg ROCKY_VERSION=9 --target fprime-base-core -t test-rocky9 .
```

## Configuration (GitHub repo Variables)

| Variable | Default | Description |
|---|---|---|
| `ROCKY_VERSION` | `8` | Rocky Linux base version for image builds |
| `WIND_LIC_PROXY` | _(none)_ | Wind River license server, e.g. `server.example.com:27000` |
| `WIND_TARBALL_URL` | _(empty)_ | Internal Artifactory URL of the Wind River VxWorks 7 toolchain tarball (`.tar.xz`). Baked into `fprime-vxworks` at build time. Empty → image builds with an empty `/opt/windriver` (no VxWorks compiles). |
| `CI_USER_NAME` | `ci-user` | Username the in-container entrypoint spoofs for all CI builds (`central-build.yml`) |
| `IMAGE_REGISTRY` | `ghcr.io` | Registry the images are pushed to and pulled from |
| `IMAGE_NAMESPACE` | repo owner | Namespace/path under the registry |
| `BASE_REGISTRY` | _(empty)_ | Pull-through prefix for the `FROM` base image (trailing slash) |

| Secret | When needed | Description |
|---|---|---|
| `REGISTRY_USERNAME` | non-GHCR registry | Username for pushing/pulling images |
| `REGISTRY_PASSWORD` | non-GHCR registry | Password/token for the image registry |
| `WIND_NETRC` | private `WIND_TARBALL_URL` | curl `netrc` file contents authenticating to Artifactory for the toolchain fetch. Passed as a BuildKit secret — never baked into image layers. Omit for an anonymous/internal-network repo. |

### Using JFrog Artifactory

This setup routes Docker images (base pull + image push/pull) **and the Wind River VxWorks
toolchain tarball** (`WIND_TARBALL_URL` + the `WIND_NETRC` secret) through Artifactory without
code changes — set the Variables/Secrets above. Other external sources (PyPI, the ARM GNU
toolchain tarball, dnf/RPM repos) are **not** yet routed and still hit the public internet;
see [Extending Artifactory coverage](#extending-artifactory-coverage) if you need those too.

Example for an Artifactory instance at `artifactory.example.com`:

| Setting | Value |
|---|---|
| `vars.IMAGE_REGISTRY` | `artifactory.example.com` |
| `vars.IMAGE_NAMESPACE` | `fprime-docker-local` |
| `vars.BASE_REGISTRY` | `artifactory.example.com/docker-remote/` |
| `secrets.REGISTRY_USERNAME` / `REGISTRY_PASSWORD` | Artifactory creds (or an access token) |

- **`IMAGE_REGISTRY` + `IMAGE_NAMESPACE`** — where built images are pushed and where the CI
  workflow pulls them from. Point these at an Artifactory **local** Docker repo.
- **`BASE_REGISTRY`** — prefix prepended to `rockylinux:${ROCKY_VERSION}` so the base image is
  pulled through an Artifactory **remote** (proxy) Docker repo. Must end with `/`.

Local build through Artifactory:
```sh
docker build \
  --build-arg BASE_REGISTRY=artifactory.example.com/docker-remote/ \
  --target fprime-base-core -t fprime-base-core .
```

### Extending Artifactory coverage

If your build environment is air-gapped, the following also need routing (not done yet):
- **PyPI** (`fprime-tools`, `fprime-gds`) — set `PIP_INDEX_URL` to an Artifactory PyPI repo,
  e.g. add `ENV PIP_INDEX_URL=...` or a `pip.conf` before the `pip install` in the Dockerfile.
- **ARM GNU toolchain** — change the `curl` URL (a `BASE_*` ARG) to an Artifactory generic repo
  hosting `gcc-arm-...tar.xz`.
- **dnf/RPM** (Rocky base, EPEL, PowerTools) — inject a `.repo` file pointing at Artifactory RPM
  mirrors and disable the stock repos.

## Developer setup (devcontainer)

1. Set host environment variables (see `examples/fsw-template/.devcontainer/devcontainer.env.example`):
   ```sh
   export WIND_LIC_PROXY=your-license-server:27000
   ```
2. Open the FSW project in VS Code and select **Reopen in Container**.
3. Verify: `whoami` should return your host username; `id -u` should match your host UID.

The devcontainer mounts **no** host paths for Wind River — the toolchain is baked into the
`fprime-vxworks` image (see `WIND_TARBALL_URL` above), so the container starts on any host
regardless of whether Wind River is installed locally. Contributors without a license can still
open the container and run native and `aarch64-linux` builds; only the VxWorks license *checkout*
(over `WIND_LIC_PROXY`) will fail.

### Personal dotfiles

Dotfiles are a **per-developer client setting**, not something committed to the project. Each
developer points VS Code at their own dotfiles repo in their **user** `settings.json` (not
`devcontainer.json`):

```jsonc
"dotfiles.repository": "yourusername/dotfiles",
"dotfiles.targetPath": "~/dotfiles",
"dotfiles.installCommand": "install.sh"   // optional; else dotfiles are symlinked into $HOME
```

On container create, VS Code clones the repo and runs the install command (or symlinks
top-level dotfiles into `$HOME`, which is `/home/developer`). This works correctly with this
image's username-spoof / UID-alignment setup — `nss_wrapper` + `LD_PRELOAD` do not interfere
with a typical install (symlinks, file appends, `git config` all behave). Two caveats specific
to this repo:

- **Ordering dependency:** dotfiles install writes into `/home/developer`, which is only
  writable by your aligned UID *after* `devcontainer-init.sh` (the `onCreateCommand`) has
  chowned it. VS Code runs `onCreateCommand` before dotfiles installation, so this holds in
  practice — but if that chown is ever made selective or the lifecycle reordered, writes to
  `$HOME` will fail with *Permission denied*.
- **Spoofed identity:** inside the container `whoami` / `$USER` return the **spoofed** name
  (your host username), not `developer`. Dotfile scripts that branch on the username see the
  spoofed value.

## Building images locally

```sh
# Core image (includes aarch64 ARM GNU toolchain for Raspberry Pi 5)
docker build --target fprime-base-core -t fprime-base-core .

# VxWorks image (adds nss_wrapper, developer user, WR paths)
docker build --target fprime-target-vxworks -t fprime-vxworks .
```

Verify the aarch64 toolchain:
```sh
docker run --rm fprime-base-core /opt/toolchains/bin/aarch64-none-linux-gnu-gcc -v
docker run --rm fprime-base-core sh -c 'echo $ARM_TOOLS_PATH'
```

Verify nss_wrapper spoof (simulates arbitrary CI runner UID):
```sh
docker run --rm --user 4321:4321 -e CONTAINER_USER_NAME=alice fprime-vxworks whoami
# Expected: alice
```

> **Apple Silicon (M-series Macs):** These images are **amd64** — the pinned ARM GNU
> toolchain is the x86_64-host cross-compiler (it targets aarch64 but *runs* on x86_64),
> matching the x86_64 CI runners that publish the images. On an arm64 Mac, `docker build`
> defaults to a native arm64 base, and the toolchain verification step crashes under Rosetta
> with `rosetta error: failed to open elf at /lib64/ld-linux-x86-64.so.2` (exit code 133).
> Add `--platform linux/amd64` to **every** `docker build` *and* `docker run` above so the
> whole image is x86_64 and consistent (it runs under emulation — correct, just slower):
> ```sh
> docker build --platform linux/amd64 --target fprime-base-core      -t fprime-base-core .
> docker build --platform linux/amd64 --target fprime-target-vxworks -t fprime-vxworks .
> docker run   --platform linux/amd64 --rm fprime-base-core /opt/toolchains/bin/aarch64-none-linux-gnu-gcc -v
> ```

## VOXL2 (future target)

The QRB5165 toolchain (Linaro aarch64 + Hexagon DSP + ModalAI package manager) is
distributed only inside ModalAI's Ubuntu-based `voxl-cross` Docker image; there is no
standalone tarball to install onto a Rocky base.

When adding VOXL2 support, the right shape is a separate Dockerfile stage:
```dockerfile
FROM modalai/voxl-cross:<tag> AS fprime-target-voxl2
RUN pip3 install fprime-tools fprime-gds
```
This intentionally breaks the single-Rocky-base uniformity for that one target, which is
unavoidable given ModalAI's packaging.
