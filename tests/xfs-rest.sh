#!/usr/bin/env bash
set -euo pipefail

mode=${1:-api}
bin=${2:-zig-out/bin/hivedenz}
port=${HIVEDENZ_TEST_PORT:-18985}
[[ $# -le 2 && ( $mode == api || $mode == privileged ) && -x $bin ]] || {
    echo 'usage: bash tests/xfs-rest.sh [api|privileged] [path/to/hivedenz]' >&2
    exit 2
}
for command in curl jq; do command -v "$command" >/dev/null; done
if [[ $mode == privileged ]]; then
    [[ ${HIVEDENZ_DISPOSABLE_XFS_VM:-} == yes && $EUID -eq 0 ]] || {
        echo 'SKIP: requires root inside a disposable VM with dedicated XFS fixtures.' >&2
        exit 77
    }
    # Supply names (not paths) of a disposable XFS whole disk and XFS partition.
    for command in blkid mkfs.xfs xfs_info truncate unshare mount umount; do
        command -v "$command" >/dev/null
    done
    disk=${HIVEDENZ_XFS_TEST_DISK:?expected a disposable XFS whole disk name}
    partition=${HIVEDENZ_XFS_TEST_PARTITION:?expected a disposable XFS partition name}
    for device in "$disk" "$partition"; do
        [[ $device =~ ^[[:alnum:]_][[:alnum:]_.-]*$ && -b /dev/$device ]]
        [[ $(blkid -p -s TYPE -o value "/dev/$device") == xfs ]]
    done
    [[ ! -e /sys/class/block/$disk/partition && -r /sys/class/block/$partition/partition ]]
    if [[ ${HIVEDENZ_XFS_PRIVATE_NS:-} != "$(readlink /proc/self/ns/mnt)" ]]; then
        exec unshare --mount --propagation private bash -c '
            export HIVEDENZ_XFS_PRIVATE_NS=$(readlink /proc/self/ns/mnt)
            exec bash "$@"
        ' _ "$0" "$mode" "$bin"
    fi
fi

umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/hivedenz-xfs.XXXXXXXX")
base="http://127.0.0.1:$port/api/v1/storage"
body="$work/body.json"
read -r token </proc/sys/kernel/random/uuid
printf '%s\n' "$token" >"$work/token"
mkdir "$work/images"
pid=
private_etc=false

stop() {
    if [[ -n $pid ]]; then
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        pid=
    fi
}

cleanup() {
    local status=$?
    trap - EXIT
    stop
    if $private_etc; then umount /etc || status=1; fi
    if (( status )); then
        echo "XFS test failed; logs at $work" >&2
        if [[ -f $work/server.log ]]; then tail -30 "$work/server.log" >&2; fi
    else
        rm -r -- "$work"
    fi
    exit "$status"
}
trap cleanup EXIT

request() {
    local expected=$1 status
    shift
    status=$(curl --noproxy '*' -sS --max-time 5 -o "$body" -w '%{http_code}' "$@")
    if [[ $status != "$expected" ]]; then
        printf 'Expected HTTP %s, got %s: ' "$expected" "$status" >&2
        cat "$body" >&2
        return 1
    fi
}

api() {
    local expected=$1
    shift
    request "$expected" -H "Authorization: Bearer $token" "$@"
}

json() {
    local expected=$1 data=$2
    shift 2
    api "$expected" -H 'Content-Type: application/json' --data "$data" "$@"
}

start() {
    jq -n --arg token "$work/token" --arg mount "$work/mounts" --arg images "$work/images" \
        --argjson port "$port" --argjson allow "$1" \
        '{port:$port,token_file:$token,mount_root:$mount,loop_image_root:$images,allowed_filesystems:$allow}' \
        >"$work/config.json"
    "$bin" serve "$work/config.json" >"$work/server.log" 2>&1 &
    pid=$!
    api 200 --retry 4 --retry-connrefused --retry-delay 1 "$base/mounts"
}

start '["ext4"]'
jq -e 'all(.items[]; (keys | sort) == ["capacity","capacity_errno","capacity_error","device","fs_type","mount_path"])' \
    "$body" >/dev/null
jq -c '.items[] | select(.mount_path == "/") | {device,mount_path,fs_type}' "$body" >"$work/root"
request 401 "$base/mounts?include_xfs_geometry=true"
for invalid in 1 True bogus '' '%GG'; do
    api 400 "$base/mounts?include_xfs_geometry=$invalid"
    jq -e '.error.code == "invalid_request"' "$body" >/dev/null
done
api 200 "$base/mounts?include_xfs_geometry=false"
jq -e 'all(.items[]; (has("xfs_geometry") or has("xfs_geometry_error")) | not)' "$body" >/dev/null
api 200 "$base/mounts?include_xfs_geometry=true"
jq -e --slurpfile root "$work/root" '
    any(.items[]; {device,mount_path,fs_type} == $root[0]) and
    all(.items[]; if .fs_type == "xfs" then has("xfs_geometry") and has("xfs_geometry_error")
        else (has("xfs_geometry") or has("xfs_geometry_error")) | not end)
' "$body" >/dev/null
json 422 '{"device_name":"hivedenz-missing-xfs","name":"blocked","fs_type":"xfs"}' "$base/mounts"
jq -e '.error.code == "invalid_mount"' "$body" >/dev/null
if [[ $mode == api ]]; then
    echo 'XFS REST query, shape, authorization and mount allowlist passed.'
    exit
fi

stop
# Bind a directory, not fstab itself: fstab updates use atomic rename.
mkdir "$work/etc"
printf '# XFS fixture\n' >"$work/etc/fstab"
mount --bind "$work/etc" /etc
private_etc=true
start '["ext4","xfs"]'

geometry() {
    local path=$1 name=$2 info ag blocks blocksize sector uuid
    info=$(xfs_info "$path")
    ag=$(awk -F 'agcount=' '/^meta-data/ {split($2,a,","); print a[1]}' <<<"$info")
    blocks=$(awk -F 'blocks=' '/^data/ {split($2,a,","); print a[1]}' <<<"$info")
    blocksize=$(awk -F 'bsize=' '/^data/ {split($2,a," "); print a[1]}' <<<"$info")
    sector=$(awk -F 'sectsz=' '/sectsz=/ {split($2,a," "); print a[1]; exit}' <<<"$info")
    uuid=$(blkid -p -s UUID -o value "/dev/$name")
    api 200 "$base/mounts?include_xfs_geometry=true"
    jq -e --arg path "$path" --arg uuid "$uuid" --argjson ag "$ag" --argjson blocks "$blocks" \
        --argjson blocksize "$blocksize" --argjson sector "$sector" '
        any(.items[]; .mount_path == $path and .fs_type == "xfs" and .capacity != null and
            .xfs_geometry_error == null and .xfs_geometry == {uuid:$uuid, allocation_groups:$ag,
            data_blocks:$blocks, block_size_bytes:$blocksize, sector_size_bytes:$sector})
    ' "$body" >/dev/null
}

mount_payload() {
    jq -nc --arg name "$1" --arg device "$2" --argjson persist "$3" \
        '{name:$name,device_name:$device,fs_type:"xfs",read_only:false,persistent:$persist}'
}

for spec in "whole:$disk" "partition:$partition"; do
    name=${spec%:*}
    device=${spec#*:}
    path="$work/mounts/$name"
    payload=$(mount_payload "$name" "$device" true)
    json 201 "$payload" "$base/mounts"
    printf 'hivedenz-xfs\n' >"$path/sentinel"
    geometry "$path" "$device"
    grep -Eq "^/dev/$device[[:space:]].*[[:space:]]xfs[[:space:]].*[[:space:]]0 0$" /etc/fstab
    (cd "$path"; api 409 -X DELETE "$base/mounts/$name?remove_persistent=true")
    grep -Fq "x-hivedenz.name=$name" /etc/fstab
    api 204 -X DELETE "$base/mounts/$name"
    json 201 "$payload" "$base/mounts"
    [[ $(<"$path/sentinel") == hivedenz-xfs ]]
    api 204 -X DELETE "$base/mounts/$name?remove_persistent=true"
    [[ $(</etc/fstab) == '# XFS fixture' ]]
done

# Prepare a disposable regular file outside the daemon, then attach it through REST.
truncate -s 512M "$work/images/fixture.img"
mkfs.xfs -q "$work/images/fixture.img"
json 201 '{"image":"fixture.img","read_only":false}' "$base/loops"
loop_id=$(jq -er .id "$body")
loop_name=$(jq -er .device_name "$body")
json 422 "$(mount_payload loop "$loop_name" true)" "$base/mounts"
jq -e '.error.code == "persistent_loop_mount"' "$body" >/dev/null
json 201 "$(mount_payload loop "$loop_name" false)" "$base/mounts"
path="$work/mounts/loop"
geometry "$path" "$loop_name"
api 200 "$base/mounts"
jq -e --arg path "$path" 'any(.items[]; .mount_path == $path and (has("xfs_geometry") | not))' \
    "$body" >/dev/null
mount -t tmpfs tmpfs "$path"
api 200 "$base/mounts?include_xfs_geometry=true"
jq -e --arg path "$path" '
    any(.items[]; .mount_path == $path and .fs_type == "xfs" and .capacity != null and
        .xfs_geometry == null and .xfs_geometry_error == "mount_changed") and
    any(.items[]; .mount_path == $path and .fs_type == "tmpfs" and (has("xfs_geometry") | not))
' "$body" >/dev/null
api 409 -X DELETE "$base/mounts/loop"
umount "$path"
api 204 -X DELETE "$base/mounts/loop"
api 202 -X DELETE "$base/loops/$loop_id"
echo 'XFS disk, partition, persistence, geometry, overmount and loop lifecycle passed.'
