# Comma image builder (fork)

This fork publishes multi-arch (amd64, arm64) self-host images to GHCR.

| Image | Base |
|---|---|
| `ghcr.io/zamkara/comma-comma` | Upstream `systems/Dockerfile` runtime stage (Debian slim) |
| `ghcr.io/zamkara/comma-web` | `distroless/static:debug-nonroot` + Caddy |
| `ghcr.io/zamkara/comma-minio` | `distroless/static:debug` |
| `ghcr.io/zamkara/comma-mc` | `distroless/static:debug` |

Tags: `latest`, `sha-<commit>`, `<YYYYMMDD>`. Layers use zstd compression.
Pull needs Docker 23+ or containerd 1.7+.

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

Run this on a Linux amd64 or arm64 server:

```sh
curl -fsSL https://raw.githubusercontent.com/zamkara/Comma/main/builder/install.sh | bash
```

The script checks the architecture, Docker 23+, and Compose 2.24+.
It offers to install Docker when it is missing.
It downloads the deployment files to `/opt/comma` (you can change it),
asks for the domain, owner email, model provider, and SMTP server,
and writes `.env`. Workspaces need an instance model key. Without one,
the installer stores a placeholder key; users then sign in with a
ChatGPT or Claude plan in Settings > Model & API.
Put host-specific overrides (for example `dns:`) in `compose.local.yaml`
in the install directory. The installer and updates include it.
After start, the installer checks that the server is healthy and can reach
the internet and resolve DNS. It offers a DNS fix and explains firewall fixes. Then it pulls the images and starts the stack.
Run the same command again to update. It keeps `.env` unless you
choose to reconfigure, and it backs up the old `.env` first.

Manual commands:

```sh
docker compose -f compose.yaml -f builder/compose.ghcr.yaml pull
docker compose -f compose.yaml -f builder/compose.ghcr.yaml up -d
```

## Per-user stations

Each user can have an isolated station container. The agent in that user's workspace runs commands and clones repositories in it.

1. In Comma, open Settings > Devices > Add device. Copy the token at the end of the install command.
2. Run:

   ```sh
   builder/station.sh add alice --token <token> --shared
   ```

- Each station has its own volume, `comma-station-<name>`, mounted at `/home/station`.
- `--shared` mounts the `comma-station-shared` volume at `/srv/shared` for files shared between stations.
- Distros: `debian` (default), `ubuntu`, `fedora`, `alpine`, `arch`. Limits: `--cpus` (default 2), `--memory` (default 4g).
- When the API URL is on localhost, the station uses the host network so that it can reach Comma.
- `--code-server <port>` adds code-server, a browser editor, on `127.0.0.1:<port>`. The command prints a random password once. For a public domain, point your reverse proxy to that port.
- Dev servers (`pnpm dev`, `npm run dev`, `bun dev`) open through code-server, behind its password:
  - Local mode: `http://<port>-<name>.localhost:<code-server port>`, for example `http://3000-zam.localhost:8443`. Browsers resolve `*.localhost` to this machine, so no DNS is needed.
  - Public mode: add `--proxy-domain <domain>`. Dev servers open at `https://<port>-<name>.<domain>`. Point a wildcard DNS record `*.<domain>` to the server, get a wildcard certificate, and send `*-<name>.<domain>` to `127.0.0.1:<code-server port>` in your reverse proxy.
  - Path form, without DNS: `<code-server URL>/proxy/<port>/`. Some frameworks need a base path for this form.
  - In local mode, stations share the host network. Two stations cannot use the same dev port at the same time.
- Coding agents are not in the image. Comma brings its own, and users can install more in their station.
- `--token` is only needed the first time. To recreate a station with other options, run `station.sh rm <name>` (without `--purge`) and `add` again: the volume keeps the enrollment.
- Other commands: `station.sh list`, `logs <name>`, `shell <name>`, `rm <name> [--purge]`.

The comma service sets `COMMA_STATION_ORIGIN` to `COMMA_API_URL`. Without it, selfhost install commands point to `http://localhost`.
