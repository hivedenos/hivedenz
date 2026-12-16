# Hivedenz web interface

A React and TypeScript Storage Manager built with Mantine. It follows the NAS-style desktop mockup in `sketches/desktop/` and calls the existing Hivedenz REST API; it does not simulate storage data or operations.

## Run locally

Use Node.js 20.19+ on the Node 20 line, or Node.js 22.12 or newer, and npm. Start Hivedenz with an existing config and API token file, then run these commands from the repository root:

```sh
npm --prefix web ci
npm --prefix web run dev
```

Open the URL Vite prints. The dev server binds to loopback and proxies `/api` to `http://127.0.0.1:5882`. Set `HIVEDENZ_API_URL` in the environment or `web/.env.local` if the backend listens elsewhere. This is a dev-server setting, not a browser setting. Do not put an API token in an environment file or frontend bundle.

Paste the token from the server’s `token_file` into Storage Manager. It is held in tab memory; reload or **Disconnect** to clear it. For remote administration, put the Hivedenz daemon behind a trusted HTTPS reverse proxy. The frontend does not expand the daemon’s bind address or permissions.

## Build and embed

```sh
npm --prefix web ci
npm --prefix web run build
zig build -Dweb=true
zig-out/bin/hivedenz serve /path/to/config.json
```

Open `/` on the same origin as the daemon. The Zig build embeds the prebuilt `web/dist` assets; Node and `web/dist` are not needed at runtime. Rebuild both artifacts after changing the UI. Plain `zig build` still builds the backend without Node. Native backend build dependencies are unchanged.

Client-side routes use the URL fragment (`/#/drives`, for example), so they can be opened directly without making `/api` or missing assets fall back to HTML.

## Implemented surfaces

| Area | Behavior |
| --- | --- |
| Desktop | Task-based overview, app shortcuts and dock, movable/minimizable window, responsive navigation, and quick guide. |
| Drives and partitions | Device search and inspection, partition inventory, and reviewed GPT creation/deletion. SnapRAID reservations are distinguished from current parity coverage. |
| Mounts and pools | Mount an existing filesystem by device or partition; opt in to filesystem details; review unmounts and mergerfs creation or live updates. |
| Disk images | Attach existing images, inspect current daemon attachments, and review release requests. A release accepted by the daemon is not proof of detachment. |
| Format storage | Inspect eligible ext4 targets, review the exact target and confirm erasure, then track the job by ID. Includes the special replacement-format preview for an approved SnapRAID recovery. |
| Protection | Inspect SnapRAID observations, reservations, and task history. Preview and confirm changes and jobs using backend state; configuration, maintenance, and recovery have separate reviews. |
| Capabilities | Browse kernel filesystem support, mount policy, formatter enablement, mergerfs prerequisites, and SnapRAID availability separately. |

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
