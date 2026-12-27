#!/usr/bin/env bash
set -euo pipefail

# Requires a disposable systemd container with Samba and loop-device access.
# Intentionally writes only to a new loopback filesystem and container-local accounts.
if [[ ${1:-} != --disposable || $EUID != 0 ]] || ! systemd-detect-virt --container --quiet; then
    echo 'Usage: bash tests/samba-live.sh --disposable (inside a disposable systemd container)' >&2
    exit 2
fi

umask 077
work=$(mktemp -d /run/hivedenz-samba-live.XXXXXXXX)
mountpoint=$(mktemp -d /srv/hivedenz-samba-live.XXXXXXXX)
unit=hivedenz-samba-live.service
port=${HIVEDENZ_TEST_PORT:-18985}
api="http://127.0.0.1:$port/api/v1"
server= device=
cleanup() {
    local rc=$?
    trap - EXIT
    if [[ -n $server ]]; then kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; fi
    systemctl stop "$unit" || true
    if mountpoint -q "$mountpoint"; then umount "$mountpoint" || rc=1; fi
    if [[ -n $device ]]; then losetup -d "$device" || rc=1; fi
    if (( rc )); then
        tail -40 "$work/server.log" >&2 || true
        journalctl -u "$unit" -n 25 --no-pager >&2 || true
        cat "$work/response" >&2 || true
        printf 'Fixture retained for inspection: %s\n' "$work" >&2
    fi
    exit "$rc"
}
trap cleanup EXIT

chmod 0755 "$mountpoint"
mkdir -m 0755 "$mountpoint/data"
printf 'must never be shared\n' > "$mountpoint/data/decoy.txt"
chmod 0644 "$mountpoint/data/decoy.txt"
truncate -s 48M "$work/disk.img"
device=$(losetup --find --show --nooverlap "$work/disk.img")
mkfs.ext4 -q "$device"
mount "$device" "$mountpoint"
mkdir -m 0777 "$mountpoint/data"
printf 'visible\n' > "$mountpoint/data/README.txt"
chmod 0644 "$mountpoint/data/README.txt"
ln -s data "$mountpoint/alias"
mkdir "$work/state" "$work/private" "$work/cache" "$work/lock" "$work/pid"

cat > "$work/smb.conf" <<EOF
[global]
    server role = standalone server
    passdb backend = tdbsam
    interfaces = lo
    bind interfaces only = yes
    smb ports = 445
    private dir = $work/private
    state directory = $work/state
    cache directory = $work/cache
    lock directory = $work/lock
    pid directory = $work/pid
[external-share]
    path = $mountpoint/data
    read only = yes
EOF
cp "$work/smb.conf" "$work/original.conf"
cat > "/run/systemd/system/$unit" <<EOF
[Service]
ExecStart=/usr/bin/smbd --foreground --no-process-group --configfile=$work/smb.conf
ExecReload=/usr/bin/kill -HUP \$MAINPID
EOF
systemctl daemon-reload
systemctl start "$unit"

read -r token </proc/sys/kernel/random/uuid
printf '%s\n' "$token" > "$work/token"
chmod 0600 "$work/token"
jq -n --arg token "$work/token" --arg conf "$work/smb.conf" --arg unit "$unit" \
    --arg path "$mountpoint" --argjson port "$port" \
    '{port:$port,token_file:$token,mount_root:"/mnt/hivedenz-samba-test",allowed_filesystems:["ext4"],
      enable_ext4_format:false,enable_loop_format:false,enable_partition_edits:false,
      shares:{config_path:$conf,unit:$unit,mounts:[$path]}}' > "$work/config.json"
/usr/bin/hivedenz serve "$work/config.json" > "$work/server.log" 2>&1 &
server=$!

request() {
    local want=$1 got
    shift
    got=$(curl --noproxy '*' -sS --max-time 15 -o "$work/response" -w '%{http_code}' "$@")
    [[ $want == "$got" ]] || { printf 'Expected HTTP %s, got %s\n' "$want" "$got" >&2; return 1; }
}
rest() { local want=$1; shift; request "$want" -H "Authorization: Bearer $token" "$@"; }
body() {
    local want=$1 method=$2 url=$3 data=$4
    rest "$want" -X "$method" -H 'Content-Type: application/json' --data "$data" "$url"
}
base="$api/shares/samba"
request 401 --retry-connrefused --retry 5 --retry-delay 1 "$base"
rest 200 "$base"
jq -e '.state == "setup_required"' "$work/response" >/dev/null
rest 204 -X POST "$base/setup"
rest 204 -X POST "$base/setup"
[[ $(grep -ic '^[[:space:]]*include[[:space:]]*=[[:space:]]*registry' "$work/smb.conf") == 1 ]]
backups=("$work"/smb.conf.hivedenz-backup.*)
[[ ${#backups[@]} == 1 ]]
cmp "$work/original.conf" "${backups[0]}"
rest 200 "$base"
jq -e --arg mount "$mountpoint" '.state == "ready" and .running and .mounts == [$mount]
    and any(.shares[]; .name == "external-share" and .mount == null)' "$work/response" >/dev/null
rest 409 -X DELETE "$base/shares/external-share"

useradd -M -s /usr/bin/nologin hvreader
body 204 POST "$base/users" '{"username":"hvreader","password":"Test-reader-2026","create_linux":false}'
body 204 POST "$base/users" '{"username":"hvwriter","password":"Test-writer-2026","create_linux":true}'
getent passwd hvwriter | grep -q '/nologin$'
getent shadow hvwriter | awk -F: '$2 ~ /^[!*]/ {ok=1} END {exit !ok}'
rest 200 "$base"
jq -e 'any(.users[]; .username == "hvreader" and .enabled) and
    any(.users[]; .username == "hvwriter" and .enabled)' "$work/response" >/dev/null

share=$(jq -n --arg path "$mountpoint/data" --arg mount "$mountpoint" \
    '{name:"shared-data",path:$path,mount:$mount,
      access:[{username:"hvreader",mode:"read"},{username:"hvwriter",mode:"write"}]}')
body 409 POST "$base/shares" "$(jq --arg path "$mountpoint/alias" '.path=$path' <<<"$share")"
body 204 POST "$base/shares" "$share"
rest 200 "$api/storage/mounts"
mount_id=$(jq -er --arg path "$mountpoint" '.items[] | select(.mount_path == $path) | .mount_id' "$work/response")
body 409 POST "$api/storage/external-mounts/unmount" \
    "$(jq -n --arg path "$mountpoint" --argjson id "$mount_id" '{mount_path:$path,mount_id:$id}')"
jq -e '.error.code == "samba_mount_in_use"' "$work/response" >/dev/null
printf 'username = hvreader\npassword = Test-reader-2026\n' > "$work/reader.auth"
printf 'username = hvwriter\npassword = Test-writer-2026\n' > "$work/writer.auth"
smb() { local whom=$1; shift; smbclient -s "$work/smb.conf" //127.0.0.1/shared-data -A "$work/$whom.auth" "$@"; }
smb reader -c 'get README.txt /dev/null'
printf 'write test\n' > "$work/payload"
if smb reader -c "put $work/payload denied.txt"; then echo 'Read-only account could write' >&2; exit 1; fi
smb writer -c "put $work/payload allowed.txt"
[[ -f $mountpoint/data/allowed.txt && ! -e $mountpoint/data/denied.txt ]]
body 204 PUT "$base/shares/shared-data" "$(jq '.access |= map(.mode="read")' <<<"$share")"
if smb writer -c "put $work/payload revoked.txt"; then echo 'Revoked write access still works' >&2; exit 1; fi
body 204 PUT "$base/shares/shared-data" "$share"

body 204 PATCH "$base/users/hvwriter" '{"enabled":false}'
if smb writer -c 'ls'; then echo 'Disabled account connected' >&2; exit 1; fi
body 422 PATCH "$base/users/hvwriter" '{"password":"Must-not-enable-writer"}'
body 204 PATCH "$base/users/hvwriter" '{"enabled":true}'
body 204 PATCH "$base/users/hvwriter" '{"password":"Test-writer-rotated"}'
if smb writer -c 'ls'; then echo 'Old password still works' >&2; exit 1; fi
printf 'username = hvwriter\npassword = Test-writer-rotated\n' > "$work/writer.auth"
smb writer -c 'ls'

# A host-side unmount must not expose the directory underneath it on the next login.
umount "$mountpoint"
[[ -f $mountpoint/data/decoy.txt ]]
if smb reader -c 'ls'; then echo 'Underlying directory was shared' >&2; exit 1; fi
body 409 PUT "$base/shares/shared-data" "$share"
rest 204 -X DELETE "$base/users/hvreader"
getent passwd hvreader >/dev/null
rest 200 "$base"
jq -e 'all(.users[]; .username != "hvreader") and
    any(.shares[]; .name == "shared-data" and .access == [{username:"hvwriter",mode:"write"}])' \
    "$work/response" >/dev/null
mount "$device" "$mountpoint"
smb writer -c 'ls'
rest 204 -X DELETE "$base/shares/shared-data"
[[ -f $mountpoint/data/allowed.txt ]]

printf 'Samba: setup, authentication, user lifecycle, share permissions, and missing-mount protection passed.\n'
