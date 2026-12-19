# Hivedenz web interface

A React and TypeScript desktop built with Mantine. Storage Manager and Docker Manager call the Hivedenz REST API; they do not simulate inventory or operations.

## Run locally

Use Node.js 20.19+ on the Node 20 line, or Node.js 22.12 or newer, and npm. Start Hivedenz with an existing config and API token file, then run these commands from the repository root:

```sh
npm --prefix web ci
npm --prefix web run dev
```

Open the URL Vite prints. The dev server binds to loopback and proxies `/api` to `http://127.0.0.1:5882`. Set `HIVEDENZ_API_URL` in the environment or `web/.env.local` if the backend listens elsewhere. This is a dev-server setting, not a browser setting. Do not put an API token in an environment file or frontend bundle.

Paste the token from the server’s `token_file` into Hivedenz. It is held in tab memory; reload or **Disconnect** to clear it. For remote administration, put the Hivedenz daemon behind a trusted HTTPS reverse proxy. The frontend does not expand the daemon’s bind address or permissions.

## Build and embed

```sh
npm --prefix web ci
npm --prefix web run build
zig build -Dweb=true
zig-out/bin/hivedenz serve /path/to/config.json
```

Open `/` on the same origin as the daemon. The Zig build embeds the prebuilt `web/dist` assets; Node and `web/dist` are not needed at runtime. Rebuild both artifacts after changing the UI. Plain `zig build` still builds the backend without Node. Native backend build dependencies are unchanged.

Client-side routes use the URL fragment (`/#/drives`, for example), so they can be opened directly without making `/api` or missing assets fall back to HTML.

## Install or run a CI build

Download native packages from **Releases**, or download and extract an artifact from the **Build packages and Docker image** GitHub Actions run. Packages and Docker images are built for amd64 and arm64 and include the embedded frontend. Native packages install `/usr/bin/hivedenz`; they do not enable a service or create credentials.

To cut a release, push a `vMAJOR.MINOR.PATCH` tag that matches the version in `build.zig.zon` (for example, `v0.0.2` for `0.0.2`). Once all six packages build, the workflow creates the GitHub release with generated notes and attaches packages for both architectures. The Docker archives remain Actions artifacts.

| Target | Install |
| --- | --- |
| Arch Linux (x86-64) or Arch Linux ARM (AArch64) | `sudo pacman -U ./hivedenz-*.pkg.tar.*` |
| Debian 13 (Trixie) | `sudo apt install ./hivedenz_*.deb` |
| Fedora 44 | `sudo dnf install ./hivedenz-*.rpm` |
| Docker on Linux | `docker load -i hivedenz-linux-amd64.tar.gz` or `docker load -i hivedenz-linux-arm64.tar.gz` |

Download only the native package matching your distribution and architecture. Debian uses `amd64` and `arm64` in filenames; Arch and Fedora use `x86_64` and `aarch64`.

Download `SHA256SUMS` and `SHA256SUMS.sigstore.json` from the same release as the package. With [Cosign](https://docs.sigstore.dev/cosign/system_config/installation/) installed, verify the signature first, then the package checksum. Replace `OWNER/REPOSITORY` with the exact GitHub repository path and `v0.0.2` with the release tag you downloaded:

```sh
cosign verify-blob --bundle SHA256SUMS.sigstore.json \
  --certificate-identity 'https://github.com/OWNER/REPOSITORY/.github/workflows/build.yml@refs/tags/v0.0.2' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com SHA256SUMS \
  && sha256sum --check --ignore-missing SHA256SUMS
```

GitHub Actions supplies an OIDC identity to Sigstore, which issues a short-lived certificate for Cosign's temporary signing key. The bundle proves that the release workflow signed the checksum file; the checksums then verify the package bytes. No long-lived signing key is stored in GitHub. Sigstore's public transparency logs record the signing identity and metadata, not the package contents. This is separate from native package-manager signing and does not sign the GHCR images.

The workflow publishes both tested image architectures under the same tags at `ghcr.io/OWNER/REPOSITORY`, so Docker selects the right architecture when pulling. Default-branch pushes set `latest` and the full commit SHA. A successful GitHub release also publishes the matching image tag (for example, `v0.0.2`) without changing `latest`. Replace `OWNER/REPOSITORY` with the lowercase GitHub repository path. New GHCR packages are private by default; authenticate to pull a private image or change its visibility in GitHub Packages if anonymous pulls are intended.

For a native install, run `hivedenz serve /path/to/config.json` with an existing config and token file. For Docker, mount a directory containing `config.json` and the token, and set `token_file` to its absolute path inside the mount (for example, `/etc/hivedenz/token`):

```sh
docker run --rm --network host \
  --mount "type=bind,src=/absolute/path/to/config-dir,dst=/etc/hivedenz,readonly" \
  hivedenz:ci-amd64
```

Use `hivedenz:ci-arm64` if you loaded the arm64 archive, or substitute the GHCR image reference.

Open `http://localhost:5882/` unless the config changes the port. The daemon binds to loopback, so the Docker example uses Linux host networking rather than port publishing. The container does not automatically get access to host devices, mounts, or systemd. Use a native install for host storage administration.

## Docker Manager

Add a `docker` object to the server configuration and restart Hivedenz. This example uses a local Docker socket and enables saved Compose stacks:

```json
{
  "docker": {
    "socket_path": "/var/run/docker.sock",
    "compose_root": "/var/lib/hivedenz/compose"
  }
}
```

The Hivedenz process needs access to the configured Engine and a private, persistent Compose directory. Set `docker.compose_cli` to an absolute Docker CLI path if it is not `/usr/bin/docker`. Install the Compose CLI plugin in the same environment as Hivedenz; the runtime image does not bundle it. If Hivedenz runs in a container, the CLI and plugin must be available inside that container, and the Docker socket and persistent Compose directory must be mounted there. Direct Docker access grants administrator-level control of the Docker host. Only trusted administrators should have the Hivedenz API token or provide Compose files.

Open **Docker Manager** from the desktop or dock. **Containers** includes stopped containers, detailed inspection, and start, stop, and restart. **Stacks** discovers external Compose projects without adopting them. Create a saved stack from YAML, edit its draft, then review and deploy the exact saved revision. Saving does not touch Docker. If a deployment fails or is interrupted, inspect the containers before retrying; failure is not proof that nothing changed. Redeploy may recreate changed containers and remove containers for deleted services. Keep durable application data in volumes or bind mounts rather than container writable layers.

Compose resolves relative references from `compose_root`. Its client config, including any private registry credentials configured by the administrator, is read from `.docker` under that directory. The daemon’s environment and implicit `.env` files are not used; declare required values explicitly or use explicit Compose file references. Saved YAML can contain secrets, so restrict directory access and handle its backups accordingly.

To read logs, open **View logs** in the container inspector or select a service container under **Stack logs** on a managed or external stack. Each snapshot requests the last 100 lines with timestamps and stops if either output channel exceeds 32 KiB. Standard output and standard error appear separately unless the container uses a TTY, which merges them. **Refresh logs** requests a new snapshot. **Follow logs** shows new output as it arrives; **Stop following**, closing the viewer, or switching containers ends the session. The server allows one live session at a time for up to 60 seconds or 2 MiB of output. Restart following to open a new session. If a reverse proxy buffers responses, disable buffering for the follow endpoint. Treat logs as sensitive: applications can write credentials or other private data to them.

Pin a web UI with a name, an icon, and its HTTP(S) URL. Pins are stored in the browser for that Hivedenz origin, separately from the API token.

## Implemented surfaces

| Area | Behavior |
| --- | --- |
| Desktop | Separate Storage Manager and Docker Manager launchers, host health alert summary, pinned web apps, dock, movable/minimizable windows, and responsive navigation. |
| Docker | Container inventory, lifecycle actions, one-shot exit results, recent and live container and stack logs, disk usage and reviewed image/volume/container cleanup, external Compose project discovery, durable stack drafts, and reviewed deployments. |
| Drives and partitions | Device search and inspection, partition inventory, and reviewed GPT creation/deletion. SnapRAID reservations are distinguished from current parity coverage. |
| Mounts and pools | Mount an existing filesystem by device or partition; opt in to filesystem details; review unmounts and mergerfs creation or live updates. |
| Disk images | Attach existing images, inspect current daemon attachments, and review release requests. A release accepted by the daemon is not proof of detachment. |
| Format storage | Inspect eligible ext4 targets, review the exact target and confirm erasure, then track the job by ID. Includes the special replacement-format preview for an approved SnapRAID recovery. |
| Protection | Inspect SnapRAID observations, reservations, and task history. Preview and confirm changes and jobs using backend state; configuration, maintenance, and recovery have separate reviews. |
| Capabilities | Browse kernel filesystem support, mount policy, formatter enablement, mergerfs prerequisites, and SnapRAID availability separately. |
| Alerts | Live host health summary on the Desktop, Storage Manager overview, and Alerts view combining low disk space, SnapRAID disk/array health, and Docker workload failures. |

## Backend boundaries

- The backend decides eligibility, mount ownership, and authorization. Mount snapshots do not prove ownership. An unmount uses the Hivedenz-managed name you supply rather than deriving one from an observed path.
- The API does not enumerate configured mergerfs branch IDs. Use IDs supplied by your administrator; the UI does not accept arbitrary branch paths.
- Storage mutations are not automatically retried. After an uncertain response, inspect the current mount, task, job, or change record before submitting another request.
- Byte capacities are display values. The UI never submits a rounded device offset, size, or subvolume ID as if it were exact.
- Job history belongs to the backend. The format endpoint exposes status by ID, not a global job list.

## Verify and maintain

```sh
npm --prefix web run check  # regenerate contracts and type-check
npm --prefix web run build  # check and produce static assets
```

`src/schema.d.ts` is generated from `api/openapi.yaml`. Update the contract first when a backend request or response changes. `src/api.ts` owns same-origin authentication and error handling; feature modules own their queries and operation reviews. Keep this table aligned with behavior users can actually run.
