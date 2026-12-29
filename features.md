Hivedenz is an application that manages home servers. It is written in zig 0.17.1. Keep in mind that in Zig 0.17 there are no cImports anymore, check https://ziglang.org/download/0.17.0/release-notes.html#toc-C-Translation-Moving-to-External-Package for more information.

It will expose features in the form of a REST API. Furthermore it will provide a UI that will use the REST API. Since this project is using Zig, the goal is to make use of Zig's powers as much as possible and use whereever possible linux's C APIs.

It is supposed to support the following features in the backend:

- Basic linux management
- docker container management
- microvm management via firecracker

For the linux management it should support the following:

- file system management
  - [x] listing available drives
  - [x] mounting file systems
  - [x] unmounting file systems
  - [x] list the file system types suported by the underlying linux OS
  - [x] list mounted filesystems (mount path, fs type, total size, free size)
  - [x] formatting eligible whole disks and partitions as ext4

- samba management
  - [x] manage standalone Samba users and registry shares from Network Shares

- host monitoring
  - cpu
  - memory
  - load
  - disk usage
  - temperatures

- storage health
  - smart/nvme health
  - filesystem errors
  - capacity alerts

- backup/restore
  - scheduled backups
  - retention
  - restore verification

- background jobs
  - progress
  - failure details
  - operation history
  - cancellation where safe

- alerts
  - disk failures
  - low space
  - failed backups
  - stopped workloads
  - emails/webhooks

- service management
  - list, start, restart, stop, enable systemd services

- network visibility
  - interfaces, addresses, routes, listening ports, connectivity

- storage pools
  - raid, using software raid (i.e. mdadm)

Docker management is implemented through [Dockerz](https://github.com/ermalguni/dockerz).

For the microvms with firecracker the `https://github.com/ermalguni/firecrackerz` library should be used.

## Docker management

Configure `docker` to connect to a Docker Engine over a Unix socket or TCP.
Only trusted administrators should have Hivedenz tokens: Docker access is
root-equivalent on the Engine host. The REST API and browser Docker Manager
provide container inventory and controls, logs, images, and saved Compose stacks.
Dockerz is the only stack executor. The Hivedenz runtime does not need the
Docker CLI or the Compose plugin.

The **Files** tab browses running and stopped containers, inspects writable-layer
changes, exports the container root filesystem (excluding mounted volumes), and
uploads uncompressed tar archives up to 32 MiB into a selected path. Docker
sends a recursive archive for a listing; when archive data exceeds 32 MiB on a
running container, listing falls back to `find` via exec and returns `unknown`
entry kinds without sizes. Directories exceeding 512 immediate entries, or
exceeding 32 MiB on stopped containers or images without `find`, cannot be listed.
File downloads are limited to 8 MiB and folder tar downloads to 32 MiB. File
contents may include secrets or sensitive data from container mounts.

The **Terminal** tab opens one interactive shell or main-process attach session
at a time in a running container, and supports starting detached background
commands with bounded status tracking. Shell mode uses `/bin/sh` by default and
reports the process exit code when Docker provides it; main-process attach
defaults to read-only output without stopping the container on disconnect.

Packaged installs set `docker.compose_root` to `/var/lib/hivedenz/compose`.
Add this setting to existing configs to enable saved stacks. Use a private,
persistent directory. Each saved stack has its own folder. The browser can
create a draft from scratch, import a local file, or copy a Compose file from
a direct child folder of the configured root. See the [stack import guide](web/README.md#creating-and-importing-stacks).
Saving a draft does not change Docker. Use **Review deployment** in the
browser, or `POST /api/v1/docker/stacks/{project}/preview` with the saved
`revision`, to check the definition and inspect live resource conflicts. Review
does not pull images or reserve resources. Deploy revalidates the requested
revision and ownership, pulls missing images, and can replace changed containers
and remove containers for deleted services. Replacement requires the saved
definition to retain existing volume attachments at the same destinations.
A rename can stop the old service before starting the replacement; restart of
retired containers after a failure is best effort. Starting a container does
not establish application readiness.

Saved stacks support a subset of Compose: existing images, local service
`build` contexts and `env_file` files from frozen per-revision project file
snapshots, commands, entrypoints, working directories, users, hostnames,
runtime and resource settings (`deploy.resources`, `ulimits`, capabilities,
sysctls, stop signals/grace periods), environment, restart policies, published
and exposed ports, managed bridge and external networks, named volumes, absolute
Engine-host bind mounts, healthchecks, and `depends_on` (`service_started`,
`service_healthy`, `service_completed_successfully`, `required`, `restart`).
There is no implicit host `.env` lookup or BuildKit-specific secret/SSH syntax.
The inline Compose API does not save definitions and cannot use the
`hivedenz-` project namespace reserved for saved stacks.

Teardown uses the last applied YAML rather than the editable draft, and retains
volumes, images, and the draft. The stack records its last outcome separately
from the bounded, in-memory job history. An interrupted operation becomes
**unknown** after restart; inspect Docker before retrying. Cleanup warnings can
accompany a successful start. Follow the operation’s `Location` while the job is
still retained for cleanup errors and replacement recovery details.

Before upgrading a CLI-backed installation, remove `docker.compose_cli` from
startup configuration and back up `compose_root` and application data. Review
legacy containers, networks, and mounts before retiring anything. Convert retained
volumes to explicit external volumes using their exact Engine names, retire
legacy containers and project-owned networks without deleting volumes, then review
again. Hivedenz does not adopt legacy resources or migrate workloads on startup.
The [migration runbook](web/README.md#migrating-a-legacy-managed-stack-without-losing-volumes)
covers the cutover. Keep a pre-upgrade copy of the stack records if you may
need to restore the previous release; do not assume it can read records written
by the Dockerz release.

## Network Shares

Install standalone Samba (`smbd`, `testparm`, `pdbedit`, `smbpasswd` and
`libsmbconf.so.0`) on the Hivedenz host. The server must use `tdbsam` and
systemd. In **Network Shares → Samba**, select **Configure Samba**, choose the
detected service, approve any mounted filesystems you want to share, and save.
The settings persist in Hivedenz’s configuration and apply without restarting.
You can approve more mounts later under **Samba settings**. Remove or move any
shares that use a mount before removing its approval.

Hosts with custom Samba paths or units can still use a `shares` block:

```json
{
  "shares": {
    "mounts": ["/srv/media", "/mnt/hivedenz/archive"],
    "unit": "smbd.service"
  }
}
```

Use `smb.service` on hosts that name the unit that way. `config_path` defaults to
`/etc/samba/smb.conf` and must match the service’s configuration. Use the
packaged `/usr/bin/hivedenz` on the same host and in the same mount namespace as
Samba. Configure the SMB listener and firewall separately. Use the Hivedenz API
over verified HTTPS or trusted loopback when submitting passwords.

After saving, select **Set up Samba**. Setup backs up the main Samba
configuration, adds `include = registry` in `[global]` if needed and validates
the configuration before applying it. Existing shares can be listed but are
not adopted. Samba must be running to serve files; Hivedenz does not start it
or change its boot policy. NFS and SFTP are visible but unavailable.

Only mounted, UUID-bearing local block filesystems on the explicit allowlist
can be selected. Specify an existing directory on the selected mount. Paths use
ASCII letters, digits, `/`, `.`, `_` and `-`; directory ancestors must be
root-owned and not writable by group or other users. Symlinks and nested mounts
in the exported directory are rejected. Each new SMB connection verifies that
the saved filesystem and mount root are still present before it can access the
share. Remove or move managed shares before unmounting their filesystem through
Hivedenz. Privileged changes made directly on the host are outside Hivedenz’s
coordination. Removing a share retains its directory and files.

Enroll an eligible existing Linux account or create one with a locked Linux
password, a `nologin` shell and no home directory. Samba passwords remain
separate. Share grants are explicit (read or read/write); no guests are allowed,
and the underlying Linux permissions still apply. Removing a Samba account
revokes its managed share grants but retains the Linux account and files. It
also removes that account’s Samba login for shares managed outside Hivedenz.
Clients with existing connections may need to disconnect and reconnect for
account and access changes to take effect.

## Implemented storage listing

- `zig build run -- drives`: lists the local host's whole block devices from `/sys/block`, sorted by kernel name. Output includes `/dev/<name>`, capacity in bytes, removable status, and read-only status.
- Includes mounted and unmounted devices and virtual block devices; excludes partitions. “Available” means present, not unused or safe to format. Device paths are conventional `/dev` paths, not a guarantee that device nodes exist in a container.
- Reads sysfs directly without external tools or root privileges. Devices disappearing during enumeration are skipped; other read errors are reported. The listing is not an atomic snapshot.
- `zig build run -- filesystems` (also the default with no arguments): lists supported filesystem types.
- `zig build run -- serve [config.json]`: runs the bearer-token-authenticated REST API. The browser Storage Manager exposes drive, partition, mount, pool, and protection workflows.
- `GET /api/v1/storage/partitions` lists mounted and unmounted partitions, including virtual partitions, regardless of formatting configuration. It reports the kernel name, device path, parent, partition number, size, offset, and read-only state. Pass `name` as `device_name` when mounting. `/storage/drives` still lists only whole devices.
- `GET /api/v1/storage/mounts`: lists all mounts visible in the daemon's mount namespace, including virtual filesystems, with device, mount path, filesystem type, and total/free/available bytes. Capacity failures are reported per mount. Listing is non-atomic and does not grant ownership or unmount permission; synchronous capacity queries can be delayed by unresponsive network/FUSE mounts.
- Add `?include_xfs_geometry=true` to get the UUID, block and sector sizes, data block count, and allocation group count for existing XFS mounts. The daemon uses `XFS_IOC_FSGEOMETRY` on the verified mount. A failed geometry probe is reported per XFS entry and does not replace its capacity result. Building requires the XFS development headers (`<xfs/xfs_fs.h>`); point `zig build -Dxfs-include-dir=…` at a nonstandard include directory. XFS userspace tools are not needed at runtime.
- `POST /api/v1/storage/mounts` accepts a whole block device or partition by kernel name (for example, `nvme0n1p2`). Add `"xfs"` to `allowed_filesystems` to permit mounting existing XFS filesystems if the kernel supports them. Read-only XFS mounts can still replay their journals. `persistent: true` saves a Hivedenz-owned fstab entry using `/dev/<device_name>`. Device names can change across boots; UUID discovery and automatic migration of existing entries are not performed. New managed entries retain nodev/nosuid/noexec/relatime and add nofail. Hivedenz-managed loop devices and their partitions cannot be persisted.
- Add `?include_btrfs_info=true` to `GET /api/v1/storage/mounts` to inspect existing Btrfs mounts, including multi-device pools. It returns filesystem UUID, kernel-reported device count, sector and node sizes, and the containing subvolume ID. Probe failures are per entry; capacity is still the generic `statvfs` result, not exclusive subvolume usage or raw pool capacity. The XFS and Btrfs opt-ins can be used together. Building requires Linux UAPI headers with `<linux/btrfs.h>` and the on-disk Btrfs superblock layout in `<linux/btrfs_tree.h>`, plus the `libbtrfsutil` development headers and library. Runtime requires `libbtrfsutil`, not the btrfs-progs commands.
- Add `"btrfs"` to `allowed_filesystems` to mount existing standalone Btrfs devices. `subvolume_id` is Btrfs-only; omit it for the on-disk default or pass `5` for the top level. Multi-device, degraded, seed, zoned and metadata-UUID-converted filesystems cannot be mounted through REST. Active members are protected even when the kernel lists a different member as the mount source. Attached standalone Btrfs loop images work, but managed loops cannot be persisted or released while a Btrfs mount uses them.
- New read-only Btrfs mounts use `norecovery`; pending tree-log changes may not be visible. New persistent Btrfs entries use fsck pass 0 and save any explicit subvolume selector. Older entries are not rewritten; remove and recreate a legacy read-only entry to apply `norecovery` at boot. Runtime Btrfs mounts may show a pinned `/proc/<pid>/fd/<fd>` as the kernel-reported source; `POST /mounts` and fstab still use the selected `/dev` path.
- Add `?include_mergerfs_info=true` to `GET /api/v1/storage/mounts` to inspect `fuse.mergerfs` pools, including external pools. The opt-in can be combined with XFS and Btrfs options; it returns ordered live branches with their modes and any per-branch minimum free space, plus the create policy. The kernel's source (`device`) is opaque (mergerfs can set it with `fsname`), and capacity remains the existing `statvfs` result. Probe errors are reported per pool and do not imply that it has no branches.
- Block mounts reuse an empty, unmounted directory under the mount root, including one left after a reboot. Occupied paths, symlinks, and conflicting fstab entries are rejected. The browser’s mount selectors omit zero-capacity loop devices and sources already mounted, using the canonical block device path when available.
- Unmounting retains persistent configuration and its mount directory by default. `DELETE /api/v1/storage/mounts/:name?remove_persistent=true` also removes the owned fstab entry after a successful unmount; it can remove configuration for an already unmounted target. Busy mounts retain their entries.
- Fstab updates preserve unrelated lines, ownership, permissions and extended attributes, and use an adjacent advisory lock and atomic replacement. Non-cooperating administrator edits cannot be fully serialized. Runtime operations and configuration changes are not one transaction; explicit partial-failure errors require inspecting live state and fstab before retrying. On systemd hosts, run `systemctl daemon-reload` manually after changing persistent entries.

## External data mounts

The authenticated API can unmount block-backed data filesystems it did not create. Pass the exact `mount_path` and `mount_id` from `GET /api/v1/storage/mounts` to `POST /api/v1/storage/external-mounts/unmount`. Kernel virtual, network and FUSE filesystems, root and system paths, SnapRAID backing storage, and backing mounts of managed mergerfs pools are excluded. Busy mounts are left alone. Current Hivedenz-owned mounts still use the managed unmount endpoint.

To mount an external filesystem, add its exact existing mount directory to `external_fstab_mounts` (for example, `["/srv/archive"]`), allow its filesystem type in `allowed_filesystems`, and send `{"mount_path":"/srv/archive"}` to `POST /api/v1/storage/external-mounts`. The daemon uses the existing unique `/etc/fstab` entry, including its kernel mount options, for a loaded block filesystem. `/dev` sources and `UUID`, `LABEL`, `PARTUUID`, and `PARTLABEL` sources are supported. Helpers, loop setup, bind, move, remount-in-place and automount entries are not supported. An external mount remains external after the operation.

Neither operation edits `/etc/fstab` or removes mount directories. They run in the daemon's mount namespace with ordinary Linux mount propagation; concurrent privileged host changes are outside the daemon's coordination. In Storage Manager → Mounts, the mounted list offers **Unmount** on eligible external rows. **External mount points** shows approved fstab targets, their availability, and a **Mount** action for each available target.

## Managed mergerfs pools

Install mergerfs and its FUSE prerequisites on the daemon host; the runtime
interface was exercised with upstream mergerfs 2.33.5 and 2.42.0. Hivedenz can
discover the launcher, or an administrator can pin it with `mergerfs_executable`.

### Choose branches from mounted filesystems

In **Pools & Mounts → Create pool…**, select the mounted filesystems in branch
order, choose access and a create policy, and review the pool before creating
it. This path does not require branch IDs or `mergerfs` in the mount allowlist.
It accepts only whole ext4 or XFS mounts of a filesystem type already allowed
by the host. Protected paths, mount aliases, nested mounts, and SnapRAID
reservations are excluded. Both physical and loop-backed mounts are runtime-only
when selected this way; Hivedenz does not write an fstab entry.

The host can disable this path with `"allow_mergerfs_mounted_branches": false`.
Linux 6.8 or newer is required for non-reusable mount IDs. Use
`GET /api/v1/storage/mounts?include_mergerfs_candidates=true` to obtain
`mergerfs_candidate.mount_ref`, then send `mounted_branches` in the pool mount
request: each branch takes the observed `mount_path`, `mount_ref`, and optional
mode. References are bound to the daemon session and the exact mount. If a
selection is stale, refresh the inventory and review again. This request does
not accept arbitrary directories, raw options, or both branch sources.

### Use administrator-configured branches

Add `mergerfs` to `allowed_filesystems` and configure the branch directories
clients can select, for example:

```json
{
  "allowed_filesystems": ["ext4", "mergerfs"],
  "mergerfs_executable": "/usr/bin/mergerfs",
  "mergerfs_branches": [
    {"id": "primary", "path": "/srv/pool-data", "boot_stable": true},
    {"id": "archive", "path": "/srv/archive/data", "mountpoint": "/srv/archive"}
  ]
}
```

`GET /api/v1/storage/filesystem-types` reports `mergerfs.allowed`, `configured`,
`helper_available`, and `fuse_available` separately from kernel inventory and
formatters. These checks do not guarantee that any given mount succeeds.

Use `POST /api/v1/storage/mounts` with
`{"fs_type":"mergerfs","name":"media","branches":[{"id":"primary"},{"id":"archive","mode":"RO"}],"create_policy":"ff"}`.
The API accepts 1–16 distinct configured branch IDs in order, never paths or raw
mount options. A branch defaults to `RW`; `RO` prevents writes and `NC` prevents
new file creation on that branch. Supported create policies are `ff`, `mfs`,
`epmfs`, `pfrd`, `rand`, and `lfs`. The whole pool defaults to read-only and
runtime-only. The response includes the effective `mergerfs_info` and no
`device_path`. Block mount requests still use `device_name`.

Managed branch paths must be canonical, administrator-controlled absolute paths
with literal ASCII letters, digits, `.`, `_`, `-`, and `/`; paths are at most
240 bytes with no empty, `.` or `..` components. Directories on distinct backing
mounts need an exact `mountpoint` so the daemon can reject a missing backing
mount rather than pool the underlying directory. Recursive or nested mergerfs
branches and paths overlapping the pool's mount target are rejected. An owned
branch cannot be unmounted while its pool depends on it. Unmounting the pool
does not unmount branches or remove their data. Privileged out-of-band changes
and mounts in other namespaces are outside the daemon's coordination guarantees.

For `persistent: true`, mark each branch `boot_stable: true`. Use a directory
on the root filesystem with no `mountpoint`, or configure the exact backing
ext4 or XFS mountpoint outside Hivedenz's mount root. It must have an independently
configured non-loop fstab entry that the daemon can verify on a running systemd
host. The saved pool entry uses fsck pass `0` and systemd backing-mount
dependencies when applicable. Transient and loop-backed
branches are runtime-only. Install the system mergerfs mount helper on hosts
that restore pools via fstab. Run `systemctl daemon-reload` manually after
changing persistent entries.

`PATCH /api/v1/storage/mounts/media` replaces one live setting at a time:
`{"branches":[{"id":"primary"}]}` replaces the full ordered branch list, while
`{"create_policy":"mfs"}` changes file creation policy. PATCH does not change
fstab; mounting from fstab uses the saved startup settings. External mounts,
boot-restored mounts, and mounts from a previous daemon run are inspected but
not adopted. The mergerfs process can outlive the daemon.

The API reports `503 mergerfs_unavailable` when the configured launcher or FUSE
cannot be used, `409 mergerfs_read_only` for live writes on a read-only pool,
`409 mergerfs_branch_in_use` when unmounting a branch in use, and
`422 mergerfs_persistence_unsupported` for unsupported boot configuration.
A `500 mergerfs_uncertain` means live state may have changed; inspect it before
retrying. Runtime success followed by an fstab update failure uses the existing
partial-persistence errors.

## SnapRAID arrays

SnapRAID is opt-in. Hivedenz manages the local engine configuration
(`snapraid.conf`) and uses SnapRAID Daemon
[2.2](https://github.com/amadvance/snapraid-daemon/releases/tag/v2.2) or
[2.3](https://github.com/amadvance/snapraid-daemon/releases/tag/v2.3) for operations.
Only `snapraidd` needs access to a compatible SnapRAID engine.
Hivedenz neither invokes that executable nor falls back to parsing command
output. It never edits `snapraidd.conf`; runtime settings go through the
[daemon's versioned REST API](https://github.com/amadvance/snapraid-daemon/blob/v2.3/snapraidd.yaml).
Build and run with libcurl, libsystemd, libmount and libblkid (include their
development headers when building).

### Provision one slot per daemon

Use separate loopback ports, credentials, engine files, logs, daemon settings,
PID files and state for each instance. Configure the daemon with `-i media`,
`-C /etc/snapraid/media.conf` and its own `-c` settings file. Start with
`net_enabled = 1`, `net_port = 127.0.0.1:7627`, an empty `maintenance_schedule`
and positive `sync_threshold_deletes` and `sync_threshold_updates`. Configure
`net_auth_credential` on the daemon and give Hivedenz a separate private
mode-0600 file containing one `username:password` line, not the daemon's
password hash or the Hivedenz API token. Use verified HTTPS or trusted loopback
HTTP. Never expose the daemon directly to untrusted clients.

For managed slots, install a dedicated unit such as `snapraidd@media.service` with
`ConditionPathExists=/etc/snapraid/media.conf`, running the instance in the
foreground in Hivedenz's mount namespace. Allow Hivedenz to inspect and
start/stop that unit over systemd D-Bus. Leave a new slot stopped with no
active engine file. Keep its parent directory private and outside the array.
The daemon's reported `engine_conf` must match the pinned path. Hivedenz
does not trust returned paths as write destinations.

When `snapraid_slots` is omitted and no `/etc/snapraid/*.conf` files exist yet,
Hivedenz automatically provisions a `default` slot on `127.0.0.1:7627`
(generating `/etc/hivedenz/default.auth`, `/etc/snapraidd/default.conf`, and
`snapraidd@default.service`) whenever `snapraidd` is installed, so the UI
setup wizard works without manual daemon configuration. To configure explicit
slots instead, add the following to the Hivedenz startup configuration. The
four permissions default to false; grant each only where needed.

```json
{
  "snapraid_root": "/var/lib/hivedenz/snapraid",
  "snapraid_slots": [
    {
      "id": "media",
      "config_path": "/etc/snapraid/media.conf",
      "origin": "http://127.0.0.1:7627",
      "credentials_file": "/etc/hivedenz/media.auth",
      "unit": "snapraidd@media.service",
      "allow_management": true,
      "allow_jobs": true,
      "allow_settings": true,
      "allow_recovery": false
    }
  ],
  "snapraid_targets": [
    {
      "id": "bay1",
      "disk_id": "media-data-01",
      "uuid": "f40ac35d-52d8-458a-afaf-8649ca35c712",
      "mountpoint": "/srv/disk1",
      "data": "/srv/disk1/files",
      "content": "/srv/disk1/snapraid.content"
    },
    {
      "id": "bay2",
      "disk_id": "media-parity-01",
      "uuid": "e6236572-a4d5-4db4-bf76-35f302685162",
      "mountpoint": "/srv/disk2",
      "parity": "/srv/disk2/snapraid.parity",
      "content": "/srv/disk2/snapraid.content"
    }
  ]
}
```

Configure at most 16 slots and 128 targets. Use distinct `id`, `origin`,
`config_path` and unit values. An origin consists only of scheme, loopback
host and port; do not include a path, user info or query. Outbound requests
do not follow redirects. Individual responses are limited to 2 MiB, with
eight concurrent transfers and a three-second deadline per transfer.

Use the whole disk's WWID (serial only if no WWID is present), filesystem UUID
and **exact mountpoint**. The target's optional role paths are absolute: a
data directory, parity filename and/or content filename. Prepare the data
directories and metadata parents first. Use independent physical filesystems
(ext4, XFS or single-device Btrfs roots) — or loop-backed filesystems when
`enable_loop_format: true` (identified by `loop:<backing_file>`) — not
symlinks, stacked devices, subvolumes, nested mounts or the merged view of a
mergerfs pool.
Allow room on each parity level for the largest data filesystem, including
filesystem overhead. Keep at least one more content copy than parity levels
on distinct disks. Never share writable paths across instances.

Keep `/var/lib/hivedenz/snapraid` (the default `snapraid_root`) on durable
storage outside the array, mode 0700, owned by Hivedenz. It contains sensitive
revision backups and change records; protect and back it up separately. Use
canonical absolute paths, regular single-link files owned by root or Hivedenz,
and directories not writable by other users. File replacement uses an adjacent
advisory lock and atomic rename. Stop other configuration writers and other
daemon clients before changing arrays. Neither that lock nor a maintenance
hold can exclude non-cooperating host writers.

### Register physical targets in the UI

Provision an empty daemon slot on the host with management and jobs enabled.
In **Protection → Configuration and recovery**, select that slot and open
**Register mounted targets**. Choose mounted physical filesystems and enter data
directories, parity files and content copies relative to each mount. Data
directories and metadata parents must exist. Choose at least one more content
copy than parity levels, on distinct disks. The review shows the verified disk
identity, exact paths, and current capacity before any target is reserved.

Setup verifies the same mount again on confirmation, then reserves its whole
parent disk even if the filesystem later goes offline. Loop devices, pooled
filesystems, protected paths, unsupported disk layouts and existing reservations
are not eligible. Linux 6.8 or newer is required for non-reusable mount IDs.
Keep content and parity paths outside any mergerfs branches. Registration
neither writes to the selected disks nor creates an array. Review the prefilled
array topology and approve the initial sync separately.

UI reservations are stored in `target-setup/targets.json` under `snapraid_root`.
Back up that directory with the rest of the SnapRAID journal. Registration adds
reservations without replacing the host configuration; do not edit the registry
while the daemon is running. An archived array or unused target does not release
its disk reservation.

### Preview and apply an array change

All paths here are relative to `/api/v1/storage`, with the usual bearer token.
Use `GET /snapraid/slots` and `/snapraid/targets` for local IDs. Read desired
topology, ownership and revision at `GET /snapraid/arrays/media/config` even
during daemon outages. `GET /snapraid/arrays` reports per-instance
reachability, compatibility, observation time, health and permissions. A stale
or missing observation is not evidence that disks are healthy.

For example, `POST /snapraid/array-previews` with:

```json
{
  "action": "create",
  "id": "media",
  "definition": {
    "data": [{"name": "d1", "target_id": "bay1"}],
    "parity": [{"level": 1, "targets": ["bay2"]}],
    "content": ["bay1", "bay2"],
    "rules": [{"exclude": "*.tmp"}]
  }
}
```

Compare `before`, `after`, `observation`, `stage` and `warning`. On approval,
repeat the same body within 120 seconds on the apply route with
`X-Confirmation-Token: <token>` and
`If-None-Match: *` for create or restore. Otherwise use `If-Match: "<revision>"`
with the quoted preview digest. Do not retry a stale or used token; obtain a
new preview and review it. The API accepts IDs and typed options, not paths,
URLs, service names, hooks or raw configuration. Rule order and parity split
order matter. See [the API schema](api/openapi.yaml) for options and limits.

| Apply route | Action and effect |
| --- | --- |
| `POST /snapraid/arrays` | `create` in an empty slot. Existing config, parity or content is not overwritten. Confirm initial sync separately. |
| `PUT /snapraid/arrays/media` | `edit` with the complete resulting `definition`. Add data under a new name. Add and verify new content copies before dropping any. Geometry changes need independent fresh parity and content; adding parity requires a full recomputation. |
| `PATCH /snapraid/arrays/media` | `edit` with `patch` instead of `definition`. Supply only the sections to replace: `data`, `parity`, `content`, `options` or `rules`. For example, `"patch":{"rules":[{"exclude":"*.tmp"}]}` replaces all rules. Review the resulting diff before approving sync. |
| `POST /snapraid/arrays/media/changes` | `adopt` backs up an external revision without changing it. `release` relinquishes ownership without stopping the array. `rollback` selects a backed-up `revision`; `restore` activates the last archived file. Neither restores data or prior parity. |
| Same `/changes` route | `replace`, `retire` or `recover` keeps the member's logical name. Supply `member`, the replacement `target_id` where needed, and `writers_quiescent: true`. `finish_recovery` requires explicit verification and quiescence. |
| `DELETE /snapraid/arrays/media` | Repeat the `delete` proposal as JSON. Stops a managed instance and archives the configuration. Files, parity, content and disk reservations remain. |

Existing files are external until adopted. Inspect unknown directives locally;
REST does not expose their contents or attempt edits it cannot validate.
Stage a verified copy before healthy replacement. For data retirement, evacuate
the data, relocate its content copies, and select the now **mounted, empty**
original target. An absent disk is never an empty disk. Retire only the highest parity
level; keep retired parity files out of reuse. For a failed disk use recovery,
not replacement or a sync of an empty directory.

**Daemon limitation:** when the content records a member UUID, changing it
makes the array degraded. The daemon then refuses even `diff` and scoped `fix`.
A replacement or recovery preview returns `422 snapraid_uuid_change_unsupported`
before editing the file in this case. Keep the original disks and backups.
Hivedenz never bypasses this veto or executes the CLI.

#### Replace a failed member and preserve its UUID

Use this for one failed data member or one unsplit parity member, with an ext4
replacement and enough surviving parity and content to recover it. SnapRAID
and mergerfs keep the original paths. Only the physical disk identity changes.

1. Pause writers and sharing, remove any pool mount that still exposes the
   failed branch, and unmount the failed filesystem. Physically disconnect
   and quarantine the failed disk. Keep other SnapRAID clients and schedulers
   stopped throughout recovery.
2. In Hivedenz's startup config, edit the existing `snapraid_targets` entry.
   Keep its `id`, `uuid`, mountpoint and role paths. Move the old `disk_id` to
   `retired_disk_id`; set `disk_id` to the replacement's canonical WWID or
   serial, and `replacement_min_bytes` to the original block device or
   partition size in bytes. Enable ext4 formatting and allowlist the new disk
   in `format_disk_ids`. Enable management, jobs and recovery for the array
   and settings if Hivedenz must pause a nonempty maintenance schedule.
   Provision the replacement partition if needed before reserving it, then
   restart Hivedenz. Do not edit `snapraid.conf`.
3. Preview and confirm `{"action":"recover","id":"media","member":"d1","target_id":"bay1","writers_quiescent":true,"preserve_uuid":true}`.
   `target_id` is the original logical target ID. This holds maintenance and
   enters `needs_replacement`. The recorded UUID must match the configured
   UUID, and no attached block device may already use it.
4. Get the replacement device's ID from `/format-targets`; it remains
   protected from normal formatting. Submit `/format-previews` with
   `{"target_id":"…","fs_type":"ext4","snapraid_recovery":{"array_id":"media","change_id":"…"}}`.
   Confirm the disk and `preserved_uuid` shown in the response using
   `/format-jobs` with `erase_confirmed:true`. Poll the format job. The array
   moves to `needs_mount` only after a successful format.
5. Mount the replacement read-write as ext4 at the original location and
   recreate the required empty subdirectories. Ensure udev has published the
   replacement's `/dev/disk/by-uuid/` link. Preview and confirm the array
   change to restart the idle daemon, then confirm scoped fix and check.
   Verify the recovered files before `finish_recovery`. Confirm sync
   separately; resume sharing and restore the mergerfs mount only after
   successful sync.

Never reconnect the old filesystem with the same UUID. Keep its retired ID in
the target configuration and make any persistent mount point to the verified
replacement before reboot. Out-of-band block changes and other mount
namespaces are outside Hivedenz's coordination. If formatting or recovery
is interrupted with uncertain results, inspect the journal and devices;
Hivedenz will not replay the write or resume maintenance automatically.

A `202` records a change; follow `Location` (`GET /snapraid/changes/{change_id}`).
A written file, a verified daemon and synchronized parity are separate outcomes.
For the next stage request another array preview, e.g.
`{"action":"confirm","id":"media","change_id":"…"}`, then repeat that request
with a new token and current precondition at `POST /snapraid/changes/{change_id}/confirm`.
A `verifying` change requires waiting for the daemon task to finish and then
previewing and confirming the transition again. Polling does not itself advance
the change. For recovery, include `writers_quiescent: true` on every step.
At `needs_acceptance`, verify the bytes independently, preview `finish_recovery`
with `id`, `change_id` and `writers_quiescent: true`, then submit it at
`POST /snapraid/arrays/media/changes`. Use the config endpoint's `change_id`
for a recovery started via a job. A subsequent sync needs its own approval.
Review actual differences and recovery results before each approval. Do not
resume automatic maintenance until the hold is resolved. If a change requires
reconciliation, keep writers stopped and check the active file, journal,
daemon binding, history and disk identities. Do not blindly roll back after a
possible parity or content write. Restarting Hivedenz does not cancel daemon
work or authorize replay.

### Observe and dispatch work

`GET /snapraid/arrays/media` combines `/snapraid/v1/state`, `/v1/array` and
`/v2/disks` (upstream paths below are relative to `/snapraid`). Differences are
cached. Request `limit_diffs` and `limit_fixes` as needed. `GET …/tasks` combines
`/v1/tasks` and `/v1/activity`, including scheduled and externally initiated
work. `limit_history` and `limit_messages` bound history and log details.
All four limits default to 20 and accept 0–100.

`POST …/previews` with an operation object, review its scope, effects,
warnings, health and settings, then repeat it at `POST …/jobs` with
`X-Confirmation-Token` set to `confirmation_token` (single use, 120 seconds).
Only `diff`, `check` and `refresh` may be submitted without confirmation.
`202` links to the array's task collection, **not** to a guessed task ID.
Inspect task status and exit codes; daemon numbers can repeat after restart.

| Operation | Daemon request and limits |
| --- | --- |
| `diff`, `check`, `scrub` | `/v1/schedule` with one task. Scrub writes metadata. |
| `refresh` | `/v1/refresh` reads content, can wake disks and generates a report. It is not a configuration reload. |
| `maintenance` | `/v1/maintenance` with threshold bypass disabled. May include scrub, reporting and configured finalizers. Reaching either threshold can abort sync after acceptance. |
| `sync` | Standalone `/v1/schedule` only if the most recent task is a successful diff no more than 120 seconds old, health passes and both thresholds are enabled and unmet. It is not maintenance. |
| `undelete` | `/v1/undelete` requires explicit `filter_disks`, optionally literal relative `filters` such as `["photos/portrait.jpg"]`. No globs or unscoped restore. |
| `heal` | `/v1/heal` repairs silent corruption array-wide and scrubs affected blocks. No disk selector. |

Recovery also requires `allow_recovery`, a verified empty maintenance schedule
and `writers_quiescent: true`. Stop independent writers and schedulers first;
skipping one window is insufficient. Verify recovered bytes and check the array
before explicitly accepting recovery. Never auto-sync an unverified replacement.
A scoped replacement fix belongs to the lifecycle protocol, not the jobs API.
There is no arbitrary schedule, global stop, queue clear or power API.

Use `GET …/settings` for the effective allowlist. For example preview
`{"operation":"settings","settings":{"sync_threshold_deletes":5}}`, then
`PATCH …/settings` with `{"sync_threshold_deletes":5}` and the confirmation
header. The result is read back from `/v2/config`. Empty `maintenance_schedule`
disables scheduling; a daily time uses `HH:MM`. Both sync thresholds accept
1–10,000 files; PATCH cannot disable them. Set `scrub_percentage` to 0–100
with at most two decimal places and `scrub_older_than` to 0–1,000 days.
These settings govern maintenance, not a direct scrub job. Credentials,
scripts and notification targets are not exposed.

A daemon authentication failure, incompatible response/version or wrong binding
returns `502`; unavailable/busy returns `503`, timeout `504`. For
`snapraid_outcome_unknown` inspect tasks, settings and configuration before
submitting anything else: a lost response does not imply a failed operation.

### Storage protection

`GET /filesystem-types` exposes `snapraid` separately from filesystems and
formatters. Add `include_snapraid_info=true` to `/drives`, `/partitions` and
`/mounts` for direct, parent and indirect branch matches plus resolution
errors. Combine it with the XFS, Btrfs and mergerfs flags. A protected branch
does not imply protection of the whole pool.

All configured targets remain reserved, even when unused, offline, released
or archived. Removing a target from the administrator's configuration is a
separate decision: reconcile every active, retained and recovery use first.
Missing or ambiguous identities may also block unrelated destructive requests.
An expected backing disk can be mounted in place; shadowing protected paths,
exposing reserved metadata, unmounting backing mounts, removing their persistent
entries, releasing protected loops, formatting and parent-disk edits are guarded.
No synthetic block device, filesystem, mount type or formatter is added.

### SnapRAID integration tests

Run `bash tests/snapraid-rest.sh api` with a built binary, Bash, curl and jq.
This mode needs neither privileges nor a daemon. The optional second argument
selects a binary instead of `zig-out/bin/hivedenz`.

Run the real integration test **only in a disposable systemd VM**, as root.
Install SnapRAID Daemon 2.2 or 2.3, its compatible engine, Python 3, a C compiler,
e2fsprogs, mergerfs and util-linux. Enable seccomp, FUSE and loop devices.
Install smartmontools and give each
array disk its own NVMe controller with SMART support, namespace 1 and the
exact serial below. Use virtio-blk without a WWID for scratch:

- `hv-sr-d1`, `hv-sr-d2`, `hv-sr-spare`, `hv-sr-empty`, `hv-sr-retire` and
  `hv-sr-aux`: 128 MiB each.
- `hv-sr-p1`, `hv-sr-p2` and `hv-sr-mirror`: 256 MiB each.
- `hv-sr-scratch`: a blank, zero-filled 96 MiB disk with no partition table.
- `hv-sr-new`: 192 MiB, with a single unformatted GPT partition.
- `hv-sr-new-parity`: 384 MiB, with a single unformatted GPT partition.

The original `hv-sr-d1` and `hv-sr-p1` need PCI NVMe controllers supporting
removal from the guest. Except for scratch and the replacements, give each disk a GPT with a single unmounted partition
number 1 filling the disk, formatted as empty ext4 with a unique UUID.
Do not add fstab entries. Leave loopback ports 18985–18988 free (or set
`HIVEDENZ_TEST_PORT` to the first of four free ports). Run
`HIVEDENZ_DISPOSABLE_SNAPRAID_VM=yes bash tests/snapraid-rest.sh privileged`.
This starts two temporary authenticated daemon units and injects faults in
the fixture only. After mergerfs setup, a seccomp filter terminates Hivedenz
if it attempts to execute another program.
The test writes real data, metadata and parity and exercises destructive API
guards. Discard the guest and its disks afterwards; do not reuse them.

## Formatting disks and partitions

Formatting is ext4-only and disabled by default. Creating XFS, Btrfs, or
mergerfs filesystems through the format API is unsupported even when mounting
them is allowed. A mergerfs format preview returns `422 unsupported_format`
without a confirmation token. To enable
ext4 formatting, install the runtime `libext2fs`
(1.47.4 or newer) and `libblkid`; the headers and pkg-config files are needed to
build. The daemon must be privileged and run with the host's mount, sysfs and
device visibility. Run formatting only when administrators can rule out other raw
block writes and concurrent partition-table edits.

Set `enable_ext4_format: true` and `format_disk_ids` to a nonempty array of
stable parent-disk IDs. Use `lsblk -o NAME,TYPE,SIZE,MODEL,SERIAL,WWN` to identify
the disks at setup. After enabling formatting, compare the `disk_id` displayed
by `GET /api/v1/storage/format-targets` with the intended disk. Only plain disks
and their partitions are supported.
Whole disks with partitions, protected system disks, busy targets, and ambiguous
or unsupported signatures are rejected. It can replace recognized standalone
ext2/ext3/ext4, XFS, FAT, exFAT, NTFS and F2FS signatures. The formatter supports
8 MiB through 32 TiB with 512-byte through 4 KiB logical sectors; the resulting
filesystem may use slightly less than the full device. Selecting a partition
does not erase the partition table or its siblings. To opt in to formatting
daemon-managed loop devices as ext4, also set `enable_loop_format: true` with
`loop_image_root` configured (in which case `format_disk_ids` may be empty).

Check `GET /api/v1/storage/filesystem-types` for enabled formatter targets.
Preview the device with `POST /api/v1/storage/format-previews`; verify its
displayed identity and size before explicitly confirming erasure with
`POST /api/v1/storage/format-jobs`. Poll the returned job location for status.
There is one active job at a time. Formatting is not secure erase and does not
mount the result. A job that may have modified its target cannot be retried
blindly. Wait for active jobs before stopping the daemon. Job status is lost on
restart; manually inspect an unfinished target.
After formatting, the whole device or partition can be mounted through
`POST /api/v1/storage/mounts`.

## Creating and deleting partitions

Set `enable_partition_edits: true` and supply the stable whole-disk IDs in
`partition_disk_ids` (use `lsblk -o NAME,TYPE,SERIAL,WWN` to identify them).
This separate opt-in is off by default. The native partition editor uses
`libfdisk` (headers and pkg-config are needed at build time). Use it only on a
privileged daemon with the host's mount and device view.

1. `POST /api/v1/storage/partition-previews` with `operation: "create"`,
   `disk_name`, `start_bytes` and `size_bytes`; or `operation: "delete"`,
   `disk_name` and `partition_name`. Use kernel names, not `/dev` paths.
   New ranges must be sector-aligned and fit within free GPT space.
2. Review the disk ID and exact byte range. Send `X-Confirmation-Token` from
   the preview to `POST /api/v1/storage/partitions` to create, or to
   `DELETE /api/v1/storage/partitions/{name}` to remove the selected entry.
3. Refresh `/api/v1/storage/partitions`. Creation does not format or mount the
   partition. Deletion removes the table entry without securely erasing data.

Edits support valid GPT data disks. New GPT initialization requires no detected
signatures and zeroed GPT metadata regions; it does not scan or clear the rest
of the disk. MBR, unsupported signatures and protected disks are rejected.
The disk and its partitions must not be mounted, in use, read-only, or
configured for persistent mounting by Hivedenz. Do not mix edits with external
raw writers or partitioning tools.
Confirmations expire after two minutes and cannot be reused. If a write or
kernel rescan fails, inspect the on-disk table and Linux's partition list before
retrying.

## Architecture decisions

- Manage only the Linux host where Hivedenz runs; remote users access its API/UI.
- Run a single privileged daemon for now. The API and host operations share a process; an API compromise can therefore expose root-level host access.
- Build the browser UI as a separate React/Mantine SPA, with static assets optionally served by the Zig backend.
- Use a configuration file for startup settings. SQLite is the direction for shared application state; Docker stack drafts and deployment state currently use private files in `docker.compose_root`.
- Organize backend operations by feature, rather than a global controllers/services/repositories hierarchy. Keep HTTP-specific code under `src/api/`, with route handlers grouped by feature.
- Keep one repository and build one Zig executable: `hivedenz`.
- Use `karlseguin/http.zig` (`httpz`) for the REST API, with TLS terminated by an external reverse proxy. Bind the backend to loopback by default.
- Authenticate API requests with administrator-only bearer tokens. The browser uses the same API; there are no separate user accounts or cookie sessions.
- Expose separate whole-device and partition inventories, supported filesystem-type listing, mounted-filesystem listing, and mount/unmount for both whole devices and partitions.
- Runtime mount ownership uses in-process mount IDs and is not recovered after daemon restart. Mounts from a previous daemon run or boot are not adopted or unmounted by the API. The `x-hivedenz.name` fstab marker identifies configuration owned by Hivedenz; it does not establish ownership of a live mount.
- Mounts are runtime-only by default. Opt-in persistent mounts are restored by the host's normal fstab boot integration, not by the daemon.
- Keep each API route handler in its own file under `src/api/routes/<feature>/`. `src/api/routes.zig` registers endpoints; it does not contain endpoint implementations.

## Proposed directory structure

This is a target layout. Create directories as their implementations become necessary.

```text
hivedenz/
├── build.zig
├── build.zig.zon
├── features.md
├── src/
│   ├── main.zig                 # Process entry and CLI command selection
│   ├── app.zig                  # Startup, wiring, shutdown
│   ├── config.zig               # Startup configuration
│   ├── api/
│   │   ├── server.zig           # httpz lifecycle and request context
│   │   ├── routes.zig           # /api/v1 prefix and endpoint registration only
│   │   ├── middleware.zig       # API-token authentication, request IDs, limits
│   │   ├── errors.zig           # Consistent HTTP error responses
│   │   └── routes/
│   │       └── storage/         # One endpoint handler per file
│   │           ├── list_drives.zig
│   │           ├── list_filesystem_types.zig
│   │           ├── mount.zig
│   │           └── unmount.zig
│   ├── features/
│   │   ├── storage/             # Drives, filesystems, mounts, RAID
│   │   │   ├── types.zig        # Storage operation types; no HTTP dependencies
│   │   │   └── service.zig      # Operations, ownership policy, mutation lock
│   │   ├── samba/
│   │   ├── monitoring/          # CPU, memory, load, usage, temperatures
│   │   ├── health/              # SMART/NVMe and filesystem errors
│   │   ├── backups/             # Backup, retention, restore verification
│   │   ├── jobs/                # Progress, cancellation, operation history
│   │   ├── alerts/              # Rules, email/webhook delivery
│   │   ├── services/            # systemd service management
│   │   ├── network/             # Interfaces, routes, ports, connectivity
│   │   ├── docker/              # Dockerz integration and saved stack ownership
│   │   ├── microvms/            # firecrackerz integration
│   │   └── auth/                # API-token verification initially
│   │       └── service.zig
│   ├── platform/                # OS-specific implementations
│   │   └── linux/
│   │       ├── file.zig          # Low-level file helpers
│   │       ├── mounts.zig        # Mount, unmount, and inspection syscalls
│   │       ├── bindings/
│   │       │   └── libc.h        # System headers translated during the build
│   │       └── storage/
│   │           ├── drives.zig   # Whole-device discovery through sysfs
│   │           ├── filesystem.zig # Supported filesystem types through procfs
│   │           ├── mounts.zig   # Mounted-filesystem listing and capacity
│   │           ├── fstab.c      # Native fstab editing
│   │           └── fstab.zig    # Zig wrapper and fstab tests
│   └── persistence/
│       ├── database.zig         # SQLite connections and transactions
│       └── migrations/          # Versioned application schema
├── web/
│   ├── src/
│   │   ├── app/                 # Routing and application shell
│   │   ├── features/            # UI grouped by backend capability
│   │   ├── components/          # Shared UI components
│   │   └── api/                 # REST client
│   └── public/                  # Source static assets
├── api/
│   └── openapi.yaml             # REST contract
├── tests/
│   ├── integration/             # API, SQLite, host integrations
│   ├── system/                  # Destructive checks in disposable VMs
│   └── fixtures/
├── packaging/
│   ├── systemd/                 # Privileged daemon service unit
│   └── config/                  # Example startup configuration
└── docs/
    ├── architecture.md
    └── development.md
```

### Feature-local organization

Keep operations feature-local and HTTP adapters under `src/api/`. Split each HTTP endpoint into its own handler file from the start. For example:

```text
src/api/routes/storage/
├── list_drives.zig              # GET /api/v1/storage/drives
├── list_filesystem_types.zig    # GET /api/v1/storage/filesystem-types
├── mount.zig                    # POST /api/v1/storage/mounts
└── unmount.zig                  # DELETE /api/v1/storage/mounts/:name
```

`src/api/routes.zig` imports and registers these handlers. Storage operations remain separate:

```text
src/features/storage/
├── types.zig                    # Storage operation types
├── service.zig                  # Operations, ownership policy, orchestration
├── store.zig                    # SQLite queries, only when needed
└── pools.zig                    # Add when implementing RAID
```

Linux storage discovery and fstab implementations live under `src/platform/linux/storage/`.
Keep C implementations beside their Zig wrappers and system-header inputs under
`src/platform/linux/bindings/`. The build translates `libc.h` for the selected target and
exposes the generated bindings as the `linux_libc` module. Generated Zig bindings stay in
the build cache, not the source tree. No manual generation command is needed.
Add other OS directories when implementations exist; this layout alone does not provide
non-Linux support.

Keep Zig unit tests beside their implementations. Reserve top-level `tests/` for tests crossing component or process boundaries.

Handlers own HTTP decoding and response mapping; they call feature operations rather than duplicating storage policy. Keep HTTP request/response DTOs under `src/api/`, beside their handlers initially. Share API types only when needed. Keep storage operation types in `src/features/storage/types.zig`; feature operations must not depend on API DTOs or httpz types.

## Dependency and security boundaries

- Routes call feature operations. Feature operations must not depend on HTTP request objects.
- Feature operations perform privileged host actions directly through Linux integrations. Expose specific operations, not arbitrary shell commands, unrestricted paths, or SQL; validate targets and authorization before execution.
- Platform wrappers handle mechanisms, not policy. A Linux mount wrapper belongs in `platform/linux/`; deciding whether a drive may be mounted belongs to storage.
- Keep integrations feature-local: `dockerz` behind containers and `firecrackerz` behind microVMs. Do not expose dependency-specific types as the REST contract.
- Treat Docker socket access as root-equivalent. It remains internal to the daemon; do not expose an unrestricted Docker API proxy.
- Application-owned state includes schedules, retention policies, job history, and alert settings. Linux, Docker, and Firecracker remain authoritative for actual host state.
- Jobs coordinate long-running work. Formatting, backup, and restore return job IDs; cancellation is allowed only at safe operation boundaries.
- Prefer direct calls and concrete Zig types. Introduce interfaces only where substitution or a real boundary requires them.

## Build and runtime conventions

- Build the single privileged `hivedenz` daemon from the Zig package; no helper executable or IPC layer is required.
- Keep the frontend build separate and install its generated static assets with the backend.
- Keep runtime data outside the source checkout:
  - `/etc/hivedenz/`: startup configuration.
  - `/var/lib/hivedenz/`: SQLite and durable application data.
  - `/run/hivedenz/`: ephemeral runtime state, if needed.
- Store backups and VM disks at explicitly configured locations, not implicitly inside the application database directory.
- The current `src/root.zig` contains starter-library examples. Remove that library surface unless Hivedenz is intended to be consumed as a Zig package.
