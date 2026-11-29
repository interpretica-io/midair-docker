# midair-docker

Run a self-hosted [midair](https://github.com/interpretica-io) instance with
one script. midair ships as a **ready, release-baked image**: the script
downloads it from the Portal with your token, loads it, and runs the core
(nginx + the API) beside a MongoDB container. The midair release is already
inside the image — nothing is built or fetched at start beyond the image
itself. All data stays in `./data` next to the script.

## Install (one command)

```sh
curl -fsSL https://raw.githubusercontent.com/interpretica-io/midair-docker/main/install.sh \
  | sh -s -- <portal-token> <public-url>
```

for example:

```sh
curl -fsSL https://raw.githubusercontent.com/interpretica-io/midair-docker/main/install.sh \
  | sh -s -- mid_dl_xxxxxxxx https://midair.example.com
```

This creates `./midair` in the current folder, puts the compose files and
`run.sh` there, downloads the ready, release-baked image from the Portal with
your token, **verifies its SHA-256** against the Portal's signed `/latest`,
loads it, starts MongoDB and midair, and prints the URL to open. The admin
account is the one seeded by the release's `data-gen`.

Keep the token out of your shell history by passing it in the environment:

```sh
MIDAIR_PORTAL_TOKEN=mid_dl_xxxxxxxx \
  sh -c "$(curl -fsSL https://raw.githubusercontent.com/interpretica-io/midair-docker/main/install.sh)" -- https://midair.example.com
```

**Verify the installer first (optional, recommended):** piping into a shell
runs whatever the URL serves, so if you want to check it before it runs:

```sh
curl -fsSL https://raw.githubusercontent.com/interpretica-io/midair-docker/main/install.sh        -o install.sh
curl -fsSL https://raw.githubusercontent.com/interpretica-io/midair-docker/main/install.sh.sha256 -o install.sh.sha256
sha256sum -c install.sh.sha256     # macOS: shasum -a 256 -c install.sh.sha256
sh install.sh <portal-token> <public-url>
```

What you trust is the TLS fetch of the script; from there on the image bytes are
checked against the token-authenticated Portal's SHA-256 and the release inside
the image is OpenPGP-signed — nothing runs unverified.

## Quick start (from a clone)

Already have the repo checked out? Run it directly:

```sh
./run.sh <portal-token> <public-url>
```

for example:

```sh
./run.sh mid_dl_xxxxxxxx http://localhost:8080       # local / LAN, plain HTTP
./run.sh mid_dl_xxxxxxxx https://midair.example.com  # public, behind a TLS proxy
```

That is the whole configuration. `run.sh` uses the token to download the latest
image from the Portal (skipping the download — and the load — if the image is
already here and unchanged), verifies its SHA-256, loads it, starts MongoDB and
midair, and prints the URL to open.

> **Offline / air-gapped:** if you were handed the image archive
> (`midair-docker-*.tar.xz`) directly, put it next to `run.sh` and it is loaded
> as-is; the Portal is not contacted and the token is optional.

To keep the token out of your shell history, pass it in the environment and
give only the URL:

```sh
MIDAIR_PORTAL_TOKEN=mid_dl_xxxxxxxx ./run.sh http://localhost:8080
```

## The two inputs

- **Portal token** — a self-hosted subscription token (`mid_dl_…`) from the
  Portal's Products page (**Products → actions → Show token**). It downloads the
  ready image from the Portal, and inside the running instance it lights up the
  admin **Updates** card (running build vs the newest stable the Portal offers)
  and reports the running build. The release itself is baked into the image, so
  the token authorizes the *image download*, not a fetch at every start. (Only
  with a local archive in hand can you run without a token — see Offline above.)
- **Public URL** — the address users open in the browser. midair derives its
  CORS allowlist and cookie settings from it, so it must match the address you
  actually use:
  - `http://…` → cookies work over plain HTTP (for local / LAN use);
  - `https://…` → secure cookies (put a TLS-terminating reverse proxy in front
    and forward it to this host);
  - an explicit port in the URL (`http://host:9000`) is the port midair binds
    on this machine; otherwise it binds `8080`.

There is nothing else to configure on purpose: the release, the database name,
the Portal host and the log level are all fixed by the image, so an instance
can neither be repointed nor run without its token lighting up the Portal.

## What runs

| Service  | Role                                                             |
|----------|-----------------------------------------------------------------|
| `midair` | Serves `distr/ui` via nginx, proxies `/api` to the core, runs the core. Published on the URL's port (default 8080). |
| `mongo`  | MongoDB 7.0, the live data store.                               |

The core serves only the API (`127.0.0.1:8090` inside the container); nginx
serves the WASM UI and proxies `/api` on the same origin, so no extra CORS
configuration is needed.

## Docker socket and analysis sandboxes

midair runs its analysis, build and TE workloads in Docker containers, so the
image ships the Docker **client** and the compose file bind-mounts the **host**
Docker socket (`/var/run/docker.sock`). The containers midair starts are
**siblings** on the host daemon, not children of the `midair` container. Two
consequences:

- **Networking.** A sandbox publishes its port on the host's `127.0.0.1` and
  the core dials `127.0.0.1:<port>`. A bridge-networked container cannot reach
  that. On **Linux**, `run.sh` automatically adds `docker-compose.hostnet.yml`
  (host networking) so the core's `127.0.0.1` is the host's — exactly as when
  the core runs natively. (Host networking is not real on Docker Desktop for
  Mac/Windows, so there the default bridge mode works for everything except
  these sandboxes.)
- **Host prerequisites.** Per-workspace images are built on the host with
  buildx, and disk caps use `docker run --storage-opt size=`, which needs a
  storage driver that supports it (overlay2 on xfs with pquota, or btrfs).
  Where the host daemon can't honour a cap, leave the workspace disk limit
  unset.

Mounting the socket grants the `midair` container full control of the host
Docker daemon (root-equivalent). Run this stack only on a host you trust it on.

## Where data lives

Everything persists in `./data` beside `run.sh`:

- `./data/midair` → the core's `--data-path` (`/data` in the container): the
  encrypted secret store, the session key, data snapshots and uploaded files.
- `./data/mongo` → the MongoDB database.

The install directory inside the container (`/opt/midair`: the core binary and
UI assets) is **not** persisted — it lives in the image. That is deliberate:
updating means running a newer image, not mutating this one.

## Updating

Just re-run with the same two arguments:

```sh
./run.sh <portal-token> <public-url>
```

`run.sh` asks the Portal for the latest image, downloads it if it is newer than
what you already have, loads it, and recreates the `midair` container on it. The
`./data` volumes are kept, so user data survives. (Offline: drop in the newer
`midair-docker-*.tar.xz` beside `run.sh` and re-run.)

## Architecture (amd64)

The midair core is published for `linux/x86_64` only, so the image is amd64
(`platform: linux/amd64`). On Apple Silicon / arm64 hosts Docker runs it under
emulation (Rosetta on Docker Desktop); no extra steps, just slower.
