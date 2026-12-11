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
- On a new install or a reconfigure, the installer moves each Comma port that another program uses to the next free port and writes it to `.env` (`COMMA_HTTP_PORT`, `COMMA_API_PORT`, `COMMA_ADMIN_PORT`, `COMMA_MAILPIT_PORT`, `COMMA_SALIX_PORT`, `SYNCH_PORT`, `STATION_CODE_SERVER_PORT`). A running Comma keeps its ports.
- Put host-specific overrides in `compose.local.yaml` in the install directory. The installer and updates include it.
- Run the same command again to update. It keeps `.env` unless you choose to reconfigure, backs up the old `.env` first, and restarts the controller to load updated scripts.

Manual commands (in the install directory):

```sh
podman compose -f compose.yaml -f builder/compose.ghcr.yaml -f builder/compose.workspaces.yaml pull
podman compose -f compose.yaml -f builder/compose.ghcr.yaml -f builder/compose.workspaces.yaml up -d
```

## Drive and stations

`builder/compose.workspaces.yaml` runs a local Synchronicity (`synch-cp`, `synch-dp`) and the `controller` (Python, `builder/controller/`).
For each active workspace, the controller makes:

- **A Drive:** its own Synchronicity org and key, bound as the workspace Drive. Bytes are stored in the local MinIO, bucket `synchronicity`. The zone is private (`sync.test`), so no public DNS is needed.
- **A station:** a Debian container where the agent runs commands, enrolled in Comma automatically, with code-server.
- **`~/Drive` in the station:** synced both ways with the workspace Drive (`builder/station/drive-sync.sh`). Edits and deletions in the station are published. Files from Comma appear within about 15 seconds. A file that Comma deletes is deleted in the station, unless the station changed it.

Limits per station (`.env`): `STATION_CPUS` (2), `STATION_MEMORY` (4g, no swap), `STATION_PIDS` (512) are hard (cgroups).
`STATION_DISK` (20G; set `0` to disable) is a soft quota: a warning file at 90%, a stop above the quota. Raise the value to start the station again.

When a workspace is no longer active (for example, a deleted account), the controller removes its station container at once and keeps the home volume.
After `STATION_PURGE_DAYS` (7), it deletes the station, its home volume, its Drive binding, and its Drive org.
When the station image or `STATION_CODE_SERVER` changes, the controller recreates the stations and keeps their home volumes and code-server passwords.

Only running containers and the images they use stay on the host. The controller deletes station images that no running station uses. Each install or update deletes stopped Comma containers, unused Comma images, and dangling images.

Public mode: point `sync.<domain>` to `127.0.0.1:8090` in your reverse proxy and set `SYNCH_STATION_URL=https://sync.<domain>`. Bridge-network stations cannot reach `127.0.0.1:8090` directly.

code-server listens on `127.0.0.1:<port>`, from 8443 upwards. The password is in `~/.config/code-server/config.yaml` in the station.
Dev servers open through code-server, behind its password:

- Local mode: `http://<port>-<station>.localhost:<code-server port>`.
- Public mode: `https://<port>-<station>.<domain>` (wildcard DNS and certificate; send `*-<station>.<domain>` to the code-server port).
- Path form: `<code-server URL>/proxy/<port>/`.

Manual stations (for example a second one, or another distro):

```sh
builder/station.sh add alice --token <token> --shared --code-server 8450
```

Get the token in Comma: Settings > Devices > Add device, the last part of the install command.
Distros: `debian` (default), `ubuntu`, `fedora`, `alpine`, `arch`. Options: `--cpus`, `--memory`, `--pids`, `--disk`, `--proxy-domain`.
Other commands: `station.sh list`, `logs <name>`, `shell <name>`, `up <name>`, `up-all`, `quota-check`, `rm <name> [--purge]`.

The comma service sets `COMMA_STATION_ORIGIN` to `COMMA_API_URL`. Without it, selfhost install commands point to `http://localhost`.
