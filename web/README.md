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

Native packages install `/etc/hivedenz/config.json` and generate a root-only token at `/etc/hivedenz/token` if it does not already exist. Upgrades leave an existing token untouched. Start the service with `sudo systemctl enable --now hivedenz.service`. If you change `token_file` to a custom path, supply that file yourself.

For Docker, mount a directory containing `config.json` and your own token, and set `token_file` to its absolute path inside the mount (for example, `/etc/hivedenz/token`):

```sh
docker run --rm --network host \
  --mount "type=bind,src=/absolute/path/to/config-dir,dst=/etc/hivedenz,readonly" \
  hivedenz:ci-amd64
```

Use `hivedenz:ci-arm64` if you loaded the arm64 archive, or substitute the GHCR image reference.

Open `http://localhost:5882/` unless the config changes the port. The daemon binds to loopback, so the Docker example uses Linux host networking rather than port publishing. The container does not automatically get access to host devices, mounts, or systemd. Use a native install for host storage administration.

## Docker Manager

The packaged `config.json` enables Docker Manager using `/var/run/docker.sock` and stores Compose stacks under `/var/lib/hivedenz/compose`. If your existing `/etc/hivedenz/config.json` lacks `docker.compose_root`, add it to the `docker` object and restart Hivedenz. Add the entire object if it is missing, or set `"docker": null` to disable Docker Manager.

```json
{
  "docker": {
    "socket_path": "/var/run/docker.sock",
    "compose_root": "/var/lib/hivedenz/compose"
  }
}
```

Hivedenz talks directly to the configured Engine through Dockerz. The server and runtime image do not need the Docker CLI or Compose plugin. Remove the obsolete `docker.compose_cli` setting when upgrading. The Hivedenz process needs access to the Engine and to a private, persistent `compose_root`; if it runs in Docker with a Unix socket, mount both into the Hivedenz container. Back up `compose_root`: it stores drafts and deployment state. Saved YAML can contain secrets, so restrict access to the directory and its backups.

**Trusted administrators only.** Docker access is effectively administrator-level access to the Docker host. Keep the Hivedenz bearer token and Engine connection private. Only accept stack definitions from trusted administrators; bind mounts are paths on the Engine host and can expose sensitive files. Review does not make untrusted YAML safe.

Open **Docker Manager** from the desktop or dock. **Containers** includes stopped containers, detailed inspection, and start, stop, and restart. **Stacks** discovers external Compose projects without adopting them. Save a draft, then select **Review deployment**. Saving does not touch Docker. The review checks the exact saved revision and current Docker inventory without pulling images or changing resources. It can report invalid fields, missing external resources, name collisions, legacy resources, and uncached images. An uncached image can be pulled during deployment; review does not verify registry access. Hivedenz does not read the former Compose CLI credentials from `compose_root/.docker`; make private images available on the target Engine before relying on them.

Confirm only after the current revision passes review. A redeploy may replace changed containers and remove containers for deleted services. To replace a Dockerz-owned container, explicitly preserve its currently attached volume mounts in the saved YAML. Inspect the container for the actual Docker volume names and mount destinations, including anonymous volumes created by the image. Reference the same volumes at the same destinations; to retain an anonymous volume, declare it as external with its exact Docker name. Keep durable data in volumes or bind mounts rather than container writable layers. Renaming a service may stop the old container before the new one starts, so plan for downtime. If deployment fails, rollback is best-effort; inspect the old and new containers and their mounts before retrying.

The saved draft and last applied revision are independent; saving a draft does not change teardown behavior. Managed teardown removes Dockerz-owned containers and networks and preserves volumes, images, and the saved YAML.

An operation may change Docker before failing or reporting an unknown outcome. Inspect containers, mounts, and networks before retrying. A deployment warning can accompany success, for example when services started but cleanup did not finish. Check job details for cleanup errors or retained replacement backups and inspect both containers before retrying. Docker Manager keeps the latest accepted job for each stack while you navigate within the same connection. API callers can follow the deploy response’s `Location` while the job remains in history.

On **Stacks**, runtime status is separate from the last deployment result. Use **Needs attention** to find stacks with unhealthy or non-running containers, **View logs** to jump to a container’s output, and **Inspect** on the stack’s service list to see exact Docker volume names or host paths alongside their container destinations.

**Review deployment** groups the saved revision’s expected container changes into **Create**, **Replace**, **Remove**, and **Preserve**. An existing container may remain unclassified if its image must be pulled first. The review does not modify Docker; deployment plans again against the current Engine state. Once accepted, the latest job shows its progress and links to the stack’s containers and any retained replacement backups while that job remains available.

On **Disk usage**, **No references found** describes the current inventory, not whether the data is safe to remove. Cleanup is disabled when the required inventory cannot be verified, including when Docker returns volume inventory warnings. Bulk cleanup shows candidates by name and requires a new review if that list changes. **Prune all unused local volumes** queues a background job for both named and anonymous volumes. The page shows its status and refreshes the volume list when it finishes. Volumes referenced by any container, even a stopped one, are kept. Docker applies its prune rules to the live host, so the final deletion list can differ. Check detached volumes for application data and backups before removing them. API clients should follow the `Location` header from the `202 Accepted` response to get the prune result.

Use **Pin web app** on a stack’s service or a container to add a shortcut to the desktop. Docker’s published TCP bindings are hints. Enter the full HTTP or HTTPS URL your browser can reach, including any reverse proxy path. The shortcut is saved only in the current browser for this Hivedenz address. You can also add shortcuts directly from **Pinned apps** on the desktop.

### Creating and importing stacks

In **Docker Manager → Stacks → New stack**, name the stack and paste its YAML, choose a local YAML file, or load a Compose file from a folder on the Hivedenz server. For folder import, put a `compose.yaml` or `compose.yml` in a direct child folder of `docker.compose_root` (for example, `/var/lib/hivedenz/compose/immich/compose.yaml`). Use a valid stack name for the folder. If both files are present, Hivedenz prefers `compose.yaml`.

Loading an import fills the editor without saving or changing Docker. **Save draft** creates the managed copy and leaves the original file untouched. Edit the managed copy in Hivedenz; changes to the original file do not sync. Review the saved draft before deploying it.

The editor checks Compose YAML as you edit or import it. **Compose variables** lists the names used by the current configuration, flags missing values, and shows consistent YAML defaults as placeholders in the value fields. Use **Unset** to remove a binding and return to the Compose fallback, if there is one. **Save draft** saves the YAML and its bindings together without changing the source YAML. Bindings are stored like Compose YAML, not in a separate secret store; restrict access to the stack records and their backups.

Hivedenz keeps saved revisions and deployment state together in a private record inside each stack’s folder. Existing root-level stack records move into their named folders when Hivedenz opens the store. Back up the Compose root before upgrading; an older release will not find the relocated records at their new paths.

### Supported stack YAML

Managed stacks accept a Dockerz subset of Compose: `services`, `networks`, and `volumes`, plus `name`, `version`, and `x-` extensions. Hivedenz controls the Engine project name. Services use existing `image` references and may declare `container_name`, `command`, `environment`, `networks`, `network_mode`, `restart`, `ports`, `volumes`, and `depends_on`. `network_mode` supports `bridge`, `host`, `none`, `service:<name>`, and `container:<name-or-id>`, and cannot be combined with `networks` (or with published `ports` in `host`, `service:`, or `container:` mode); `host` shares the Engine host network stack without container network isolation. Explicit container names must be available on the Docker host. To change the name of an already deployed service, tear down the stack before deploying with the new name. Dependencies can wait for service start (`service_started`), not readiness. Use managed bridge networks or existing external networks and managed named volumes or existing external volumes. Bind mounts must use absolute paths on the Engine host.

Run `bash tests/docker-live.sh` on a host where a user-namespaced Docker daemon can start OCI workloads. If it cannot, run `HIVEDENZ_DISPOSABLE_DOCKER_VM=yes bash tests/docker-live.sh` as root **inside a disposable VM**. Or run `zig build test-docker -Ddocker-test-socket=/path/to/socket` against a separately provisioned disposable Engine. The direct socket test requires Docker Compose and both locally imported fixture images from the script: `hivedenz-teardown-fixture:local` and `hivedenz-anonymous-fixture:local`. Never point either path at an Engine with real workloads.

Full Compose files may require changes. Build images separately; `build`, `env_file`, `pull_policy`, and `healthcheck` are not supported. There is no implicit `.env` lookup or interpolation from the Hivedenz environment. Use stack bindings, literal YAML values, interpolation defaults, or `$$` for a literal dollar sign where interpolation applies. The editor and deployment review list all unsupported fields, including when variables still need values. In the editor, **Remove all unsupported fields** edits the draft without saving or deploying it. Use **Undo removal** to restore the YAML before making further YAML edits.

### Rolling back to the Compose CLI release

Before upgrading, stop Hivedenz and keep a separate backup of the pre-upgrade `compose_root` and server configuration. The Dockerz release reads older stack records, but the prior Compose CLI release cannot read records written by the Dockerz release. To downgrade, stop the Dockerz release, retain a copy of its state and any newer drafts separately, and start the older release with the pre-upgrade state and configuration. Do not point the older release at the upgraded state directory.

Restoring the stack store does not restore Docker containers, networks, mounts, or data. If the upgrade changed the Engine, reconcile the live inventory against your pre-upgrade records and backups before allowing the older release or other automation to deploy or tear down stacks.

### Migrating a legacy managed stack without losing volumes

1. **Review before removing anything.** Use the saved stack’s review to identify legacy containers, networks, and volumes. Record the original Docker project name and inspect the old containers before retiring them. Record the actual Docker volume name and destination for every mount, including anonymous volumes, and the source path for each bind mount. The review cannot rediscover an unlabelled anonymous volume from a container that no longer exists.
2. **Back up and map the data.** Schedule downtime and take a verified, application-consistent backup of volumes, bind-mounted data, and any needed data in container writable layers. Adapt the saved YAML to the supported subset. Declare each retained legacy volume as `external: true` with its exact Docker `name` and mount it at the original service destination. Retain the original absolute bind sources. For example, the service’s `data:/var/lib/app` mount uses the existing volume `hivedenz-example_data` when the top-level declaration is:

   ```yaml
   volumes:
     data:
       external: true
       name: hivedenz-example_data
   ```

3. **Retire the old containers and project networks outside Hivedenz.** Stop application writes and disable any old automation that could recreate the stack. Dockerz does not adopt legacy containers or networks. Perform retirement only on the Engine you inspected:
   - **If you have the exact deployed Compose definition,** use the original project name, file, and any other original Compose options. Run `docker compose -p PROJECT -f ORIGINAL_FILE down` only after verifying that these inputs identify the legacy deployment. A newer saved draft is not a substitute.
   - **If the deployed YAML is missing,** use the live inventory. List and inspect containers, including stopped ones, and networks with the exact legacy `com.docker.compose.project` label. Check service and network labels, mounts, and network attachments against your deployment records. Record full IDs for each confirmed legacy container and project-owned network. A project label or name by itself does not establish that a resource is safe to remove. Leave uncertain resources untouched.
   - On the inventory path, recheck each recorded ID on the same Engine. Stop and remove only confirmed legacy containers with `docker stop CONTAINER_ID` and `docker rm CONTAINER_ID`. Reinspect networks after container removal. Use `docker network rm NETWORK_ID` only for confirmed project-owned networks without remaining attachments. Preserve all external or shared networks, including those needed by the new stack. Do not remove any network whose ownership or use is uncertain.
   - On either path, never pass `--volumes` (`-v`), prune, delete volumes, or remove bind-mounted data. If ownership, identity, or a mount mapping is unclear, stop and resolve it before proceeding.
4. **Review again.** Save any YAML changes, then open a fresh review; if the dialog remains open after maintenance, select **Review again**. Resolve reported conflicts and check that all original data sources still exist. Deploy only when the reviewed revision is eligible. Verify service status, logs, mounts, and data before resuming normal access. Keep the backups and original configuration until verification is complete.

### Logs and web app pins

Choose **Inspect** to open a linkable container page. **Overview** shows runtime state, health, exit details, and controls. **Resources** lists reported ports, networks, and mounts. Return to the container list to resume the same search and project filter, or return to the originating stack view.

Open **Logs** on the container page or use **View logs** from a container list or stack. Snapshots request 50, 100, 250, or 500 recent lines with timestamps and stop at 32 KiB per output channel. Search matches text in the loaded output only, regardless of case. Standard output and standard error appear separately unless a TTY merges them. **Refresh logs** requests a new snapshot. **Follow logs** starts with the last 100 lines regardless of snapshot size. Leaving the Logs tab or switching containers ends the live stream. The server allows one live session at a time for up to 60 seconds or 2 MiB of output. If a reverse proxy buffers responses, disable buffering for the follow endpoint. Treat logs as sensitive: applications can write credentials or other private data to them.

Pin a web UI with a name, an icon, and its HTTP(S) URL. Pins are stored in the browser for that Hivedenz origin, separately from the API token.

## Implemented surfaces

| Area | Behavior |
| --- | --- |
| Desktop | Separate Storage Manager and Docker Manager launchers, host health alert summary, pinned web apps, dock, movable/minimizable windows, and responsive navigation. |
| Docker | Container inventory, lifecycle actions, one-shot exit results, recent and live container and stack logs, disk usage and reviewed image/volume/container cleanup, external Compose project discovery, durable stack drafts, and reviewed Dockerz deployments with legacy migration checks. |
| Drives and partitions | Device search and inspection, partition inventory, and reviewed GPT creation/deletion. SnapRAID reservations are distinguished from current parity coverage. |
| Mounts and pools | Mount by device or from an approved fstab entry; review managed and external unmounts; inspect filesystems and manage mergerfs pools. |
| Disk images | Attach existing images, inspect current daemon attachments, and review release requests. A release accepted by the daemon is not proof of detachment. |
| Format storage | Inspect eligible ext4 targets, review the exact target and confirm erasure, then track the job by ID. Includes the special replacement-format preview for an approved SnapRAID recovery. |
| Protection | Inspect SnapRAID observations, reservations, and task history. Register eligible mounted physical disks for an empty, host-provisioned slot, then review the prefilled topology. Array creation, initial sync, maintenance and recovery have separate reviews. |
| Capabilities | Browse kernel filesystem support, mount policy, formatter enablement, mergerfs prerequisites, and SnapRAID availability separately. |
| Alerts | Live host health summary on the Desktop, Storage Manager overview, and Alerts view combining low disk space, SnapRAID disk/array health, and Docker workload failures. |

## Backend boundaries

- The backend decides eligibility, mount ownership, and authorization. Managed unmounts use the Hivedenz name; external unmounts use the observed path and mount ID. Fstab targets appear only after an administrator configures `external_fstab_mounts`, and external operations leave those entries untouched.
- **Pools & Mounts → Create pool…** can select eligible live ext4 or XFS mounts directly, including mounted loop images. Review the branch order and access before creating the runtime-only pool. Configured branches remain a separate option; use IDs supplied by your administrator for those.
- Storage mutations are not automatically retried. After an uncertain response, inspect the current mount, task, job, or change record before submitting another request.
- Byte capacities are display values. The UI never submits a rounded device offset, size, or subvolume ID as if it were exact.
- Job history belongs to the backend. The format endpoint exposes status by ID, not a global job list.

## Verify and maintain

```sh
npm --prefix web run check  # regenerate contracts and type-check
npm --prefix web run build  # check and produce static assets
```

`src/schema.d.ts` is generated from `api/openapi.yaml`. Update the contract first when a backend request or response changes. `src/api.ts` owns same-origin authentication and error handling; feature modules own their queries and operation reviews. Keep this table aligned with behavior users can actually run.
