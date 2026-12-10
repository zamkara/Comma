# Comma image builder (fork)

This fork publishes multi-arch (amd64, arm64) self-host images to GHCR.

| Image | Base |
|---|---|
| `ghcr.io/zamkara/comma-comma` | Upstream `systems/Dockerfile` runtime stage (Debian slim) |
| `ghcr.io/zamkara/comma-web` | `distroless/static:debug-nonroot` + Caddy |
| `ghcr.io/zamkara/comma-minio` | `distroless/static:debug` |
| `ghcr.io/zamkara/comma-mc` | `distroless/static:debug` |

Tags: `latest`, `sha-<commit>`, `<YYYYMMDD>`. Layers use zstd compression.
Pull needs Podman 4.4+ (or another engine with zstd support). Docker is used only to build the images in GitHub Actions.

## Workflows

- `sync-upstream.yml` runs every day. It merges `AFK-surf/Comma` `main`.
  If upstream changed, it pushes the merge and starts a build.
- `build-release.yml` builds each image on native amd64 and arm64 runners.
  It does not use QEMU. You can also start it manually.

If upstream changes `.github/workflows`, add a `SYNC_TOKEN` secret.
Use a PAT with `repo` and `workflow` scopes.

## Domain

The images do not contain a domain. The Web image writes `COMMA_API_URL`
into the Web and Admin bundles when the container starts.
Set the domain in `.env` with the other `COMMA_*_URL` variables.

## Deploy

Comma runs rootless with Podman. Run this on a Linux amd64 or arm64 server:

```sh
curl -fsSL https://raw.githubusercontent.com/zamkara/Comma/main/builder/install.sh | bash
```

- As root, the script creates the user `comma` (subordinate ids, lingering) and continues as that user. As a normal user, it installs for that user.
- It needs Podman 4.4+ and the Compose CLI (`docker-compose` 2.24+, used by `podman compose`; no Docker engine). It offers to install them with the package manager.
- It enables `podman.socket` and `podman-restart.service` for the user, so the stack starts again after a reboot.
- It downloads the deployment files to `~/comma` (you can change it), asks for the domain, owner email, model provider, SMTP server, Drive, and station limits, and writes `.env`.
- Workspaces need an instance model key. Without one, the installer stores a placeholder key; users then sign in with a ChatGPT or Claude plan in Settings > Model & API.
- Put host-specific overrides in `compose.local.yaml` in the install directory. The installer and updates include it.
- Run the same command again to update. It keeps `.env` unless you choose to reconfigure, and it backs up the old `.env` first.

Manual commands (in the install directory):

```sh
podman compose -f compose.yaml -f builder/compose.ghcr.yaml -f builder/compose.drive.yaml -f builder/compose.stations.yaml pull
podman compose -f compose.yaml -f builder/compose.ghcr.yaml -f builder/compose.drive.yaml -f builder/compose.stations.yaml up -d
```

## Drive

`builder/compose.drive.yaml` runs Synchronicity next to Comma, so the Drive page and the agent's `/drive` work.

- Each workspace gets its own Drive space. `drive-bind` binds new workspaces within a minute.
- Bytes are stored in the local MinIO, bucket `synchronicity`.
- The services share the comma container's network, because Comma accepts a control plane only over HTTPS or loopback.
- The membership zone is private (`sync.test`) and trusted through a local anchor. No public DNS is needed.
- A new space takes about two minutes before it accepts writes.
- All spaces share one Synchronicity org and one key. Comma keeps each workspace in its own space; Synchronicity does not separate them.

## Stations

`builder/compose.stations.yaml` gives every workspace its own station: a Debian container where the agent runs commands, with code-server.

- `station-tokens` mints an enrollment token for each workspace without a station. `station-manager` starts the station through the user's rootless Podman socket, with the rights of that user only.
- Limits per station, in `.env`: `STATION_CPUS` (2), `STATION_MEMORY` (4g, no swap), `STATION_PIDS` (512), `STATION_DISK` (20G).
- CPU, memory, and process limits are hard (cgroups). The disk limit is a soft quota: the manager checks every 30 seconds, writes `~/DISK_WARNING.txt` at 90%, and stops the station above the quota. Rootless engines cannot mount fixed-size disks.
- `/srv/shared` is shared by all stations, with the soft quota `SHARED_DISK` (20G). Above it, a warning file appears there.
- code-server listens on `127.0.0.1:<port>`, from 8443 upwards. The password is in `~/.config/code-server/config.yaml` in the station, so the agent can read it.
- Dev servers (`pnpm dev`, `npm run dev`, `bun dev`) open through code-server, behind its password:
  - Local mode: `http://<port>-<station>.localhost:<code-server port>`, for example `http://3000-u-514acce9f9.localhost:8443`. Browsers resolve `*.localhost` to this machine.
  - Public mode: `https://<port>-<station>.<domain>` (`STATION_PROXY_DOMAIN`). Point a wildcard DNS record `*.<domain>` to the server, get a wildcard certificate, and send `*-<station>.<domain>` to `127.0.0.1:<code-server port>`.
  - Path form, without DNS: `<code-server URL>/proxy/<port>/`. Some frameworks need a base path for this form.
- In local mode, stations share the host network so they can reach Comma on localhost. Two stations cannot use the same dev port at the same time.
- Coding agents are not in the image. Comma brings its own, and users can install more in their station.

Manual stations (for example a second one, or another distro):

```sh
builder/station.sh add alice --token <token> --shared --code-server 8450
```

Get the token in Comma: Settings > Devices > Add device, the last part of the install command.
Distros: `debian` (default), `ubuntu`, `fedora`, `alpine`, `arch`. Options: `--cpus`, `--memory`, `--pids`, `--disk`, `--proxy-domain`.
Other commands: `station.sh list`, `logs <name>`, `shell <name>`, `up <name>`, `up-all`, `quota-check`, `rm <name> [--purge]`.

The comma service sets `COMMA_STATION_ORIGIN` to `COMMA_API_URL`. Without it, selfhost install commands point to `http://localhost`.
