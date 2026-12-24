#!/usr/bin/env bash
set -euo pipefail

mode=${1:-api}
bin=${2:-zig-out/bin/hivedenz}
port=${HIVEDENZ_TEST_PORT:-18986}
[[ $# -le 2 && ( $mode == api || $mode == privileged ) && -x $bin ]] || {
    echo 'usage: bash tests/btrfs-rest.sh [api|privileged] [path/to/hivedenz]' >&2
    exit 2
}
for command in curl jq; do command -v "$command" >/dev/null; done

skip() { echo "SKIP: $*" >&2; exit 77; }

if [[ $mode == privileged ]]; then
    [[ ${HIVEDENZ_DISPOSABLE_BTRFS_VM:-} == yes && $EUID -eq 0 ]] ||
        skip 'requires root inside a disposable VM (HIVEDENZ_DISPOSABLE_BTRFS_VM=yes).'
    for command in awk blkid btrfs findmnt grep losetup mkfs.btrfs mount mountpoint sfdisk truncate umount unshare; do
        command -v "$command" >/dev/null || skip "missing $command."
    done
    [[ -c /dev/loop-control && -w /dev/loop-control ]] || skip 'loop control is unavailable.'
    if [[ ${HIVEDENZ_BTRFS_PRIVATE_NS:-} != "$(readlink /proc/self/ns/mnt)" ]]; then
        unshare --mount --propagation private true 2>/dev/null || skip 'cannot create a private mount namespace.'
        exec unshare --mount --propagation private bash -c '
            export HIVEDENZ_BTRFS_PRIVATE_NS=$(readlink /proc/self/ns/mnt)
            exec bash "$@"
        ' _ "$0" "$mode" "$bin"
    fi
fi

umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/hivedenz-btrfs.XXXXXXXX")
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
    local status=$? path image device
    trap - EXIT
    if [[ $mode == privileged ]]; then
        for path in "$work"/mounts/* "$work/setup" "$work/pool"; do
            while mountpoint -q "$path"; do
                if ! umount "$path"; then status=1; break; fi
            done
        done
    fi
    stop
    if $private_etc; then umount /etc || status=1; fi
    if [[ $mode == privileged ]]; then
        for image in "$work"/images/*.img; do
            [[ -f $image ]] || continue
            while IFS=: read -r device _; do
                losetup --detach "$device" || status=1
            done < <(losetup --associated "$image")
        done
    fi
    if (( status != 0 && status != 77 )); then
        echo "Btrfs test failed; logs at $work" >&2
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
        --arg state "$work/state" --argjson port "$port" --argjson allow "$1" \
        --arg docker_dir "$work" --argjson disk_ids "${2:-[]}" \
        '{port:$port,token_file:$token,mount_root:$mount,loop_image_root:$images,
          state_root:$state,allowed_filesystems:$allow,enable_ext4_format:($disk_ids|length>0),
          enable_loop_format:false,format_disk_ids:$disk_ids,enable_partition_edits:($disk_ids|length>0),
          partition_disk_ids:$disk_ids,
          docker:{socket_path:($docker_dir+"/docker.sock"),compose_root:($docker_dir+"/compose")}}' \
        >"$work/config.json"
    "$bin" serve "$work/config.json" >"$work/server.log" 2>&1 &
    pid=$!
    api 200 --retry 4 --retry-connrefused --retry-delay 1 "$base/mounts"
}

start '["ext4","xfs"]'
jq -e 'all(.items[]; (has("btrfs_info") or has("btrfs_info_error")) | not)' "$body" >/dev/null
jq -c '.items[] | select(.mount_path == "/") | {device,mount_path,fs_type}' "$body" >"$work/root"
request 401 "$base/mounts?include_btrfs_info=true"
for invalid in 1 True bogus '' '%GG'; do
    api 400 "$base/mounts?include_btrfs_info=$invalid"
    jq -e '.error.code == "invalid_request"' "$body" >/dev/null
done
api 200 "$base/mounts?include_btrfs_info=false"
jq -e 'all(.items[]; (has("btrfs_info") or has("btrfs_info_error")) | not)' "$body" >/dev/null
for xfs in false true; do
    api 200 "$base/mounts?include_btrfs_info=true&include_xfs_geometry=$xfs"
    jq -e --slurpfile root "$work/root" --argjson xfs "$xfs" '
        any(.items[]; {device,mount_path,fs_type} == $root[0]) and
        all(.items[];
            (has("btrfs_info") == (.fs_type == "btrfs")) and
            (has("btrfs_info_error") == (.fs_type == "btrfs")) and
            (has("xfs_geometry") == ($xfs and .fs_type == "xfs")) and
            (has("xfs_geometry_error") == ($xfs and .fs_type == "xfs")))
    ' "$body" >/dev/null
done
api 200 "$base/filesystem-types"
jq -e '.mount_allowlist == ["ext4","xfs"] and
    .formatters == [{name:"ext4",supported_targets:["disk","partition"],enabled_targets:[]}]' "$body" >/dev/null
json 422 '{"device_name":"hivedenz-missing-btrfs","name":"blocked","fs_type":"btrfs"}' "$base/mounts"
jq -e '.error.code == "invalid_mount"' "$body" >/dev/null
for fs in ext4 xfs; do
    json 400 "{\"device_name\":\"hivedenz-missing-btrfs\",\"name\":\"blocked\",\"fs_type\":\"$fs\",\"subvolume_id\":5}" "$base/mounts"
    jq -e '.error.code == "invalid_request"' "$body" >/dev/null
done
json 422 '{"target_id":"00000000000000000000000000000000","fs_type":"btrfs"}' "$base/format-previews"
jq -e '.error.code == "unsupported_format" and (has("confirmation_token") | not)' "$body" >/dev/null
json 400 '{"confirmation_token":"00000000000000000000000000000000","erase_confirmed":true,"fs_type":"btrfs"}' "$base/format-jobs"
jq -e '.error.code == "invalid_request" and (has("id") | not)' "$body" >/dev/null
stop

if [[ $mode == privileged ]]; then
    # Bind a directory, not fstab itself: fstab updates use atomic rename.
    mkdir "$work/etc" "$work/setup" "$work/pool"
    printf '# Btrfs fixture\n' >"$work/etc/fstab"
    mount --bind "$work/etc" /etc
    private_etc=true
fi
start '["ext4","btrfs"]'
api 200 "$base/filesystem-types"
jq -e '.mount_allowlist == ["ext4","btrfs"] and [.formatters[].name] == ["ext4"]' "$body" >/dev/null
for invalid in 0 -1 1.5 5e0 '"5"' true null '[]' '{}' 18446744073709551616; do
    # Do not let jq round the out-of-range integer before it reaches the daemon.
    json 400 "{\"device_name\":\"hivedenz-missing-btrfs\",\"name\":\"blocked\",\"fs_type\":\"btrfs\",\"subvolume_id\":$invalid}" "$base/mounts"
    jq -e '.error.code == "invalid_request"' "$body" >/dev/null
done
json 404 '{"device_name":"hivedenz-missing-btrfs","name":"missing","fs_type":"btrfs","subvolume_id":5}' "$base/mounts"
jq -e '.error.code == "not_found"' "$body" >/dev/null
json 404 '{"device_name":"hivedenz-missing-btrfs","name":"missing","fs_type":"btrfs","subvolume_id":18446744073709551615}' "$base/mounts"
jq -e '.error.code == "not_found"' "$body" >/dev/null
if [[ $mode == api ]]; then
    echo 'Btrfs REST query, shape, authorization, selector validation and ext4-only formatting passed.'
    exit
fi

mount_payload() {
    jq -nc --arg name "$1" --arg device "${2##*/}" --argjson persist "$3" --argjson ro "$4" \
        --argjson subvol "${5:-null}" '
        {name:$name,device_name:$device,fs_type:"btrfs",read_only:$ro,persistent:$persist} +
        (if $subvol == null then {} else {subvolume_id:$subvol} end)'
}

info() {
    local path=$1 device=$2 count=$3 subvol=$4 uuid super sector node
    uuid=$(blkid -p -s UUID -o value "$device")
    super=$(btrfs inspect-internal dump-super "$device")
    sector=$(awk '$1 == "sectorsize" {print $2; exit}' <<<"$super")
    node=$(awk '$1 == "nodesize" {print $2; exit}' <<<"$super")
    api 200 "$base/mounts?include_btrfs_info=true"
    jq -e --arg path "$path" --arg uuid "$uuid" --argjson count "$count" --argjson subvol "$subvol" \
        --argjson sector "$sector" --argjson node "$node" '
        any(.items[]; .mount_path == $path and .fs_type == "btrfs" and .capacity != null and
            .btrfs_info_error == null and .btrfs_info == {uuid:$uuid, device_count:$count,
            sector_size_bytes:$sector, node_size_bytes:$node, subvolume_id:$subvol})
    ' "$body" >/dev/null
}

fstab_entry() {
    local path=$1 device=$2 selector=$3
    awk -v target="$path" -v device="$device" -v selector="$selector" '
        $2 == target {
            if ($1 != device || $3 != "btrfs" || $5 != 0 || $6 != 0) exit 1
            n = split($4, options, ",")
            for (i = 1; i <= n; i++) {
                if (options[i] == "ro") ro = 1
                if (options[i] == "norecovery" || options[i] == "nologreplay") no_replay = 1
                if (options[i] ~ /^subvolid=/) actual = options[i]
            }
            if (!ro || !no_replay || actual != selector) exit 1
            matched++
        }
        END {if (matched != 1) exit 1}
    ' /etc/fstab
}

# Fresh sparse images only; never format or attach a caller-supplied device.
truncate -s 256M "$work/images/whole.img"
mkfs.btrfs -q "$work/images/whole.img"
if ! whole=$(losetup --find --show "$work/images/whole.img"); then
    skip 'cannot attach a disposable loop device.'
fi
if ! mount -i -t btrfs -o subvolid=5 "$whole" "$work/setup"; then
    grep -qw btrfs /proc/filesystems || skip 'Btrfs kernel support is unavailable.'
    exit 1
fi
 api 200 "$base/filesystem-types"
 jq -e 'any(.items[]; .name == "btrfs" and .requires_device == true)' "$body" >/dev/null
btrfs subvolume create "$work/setup/default"
btrfs subvolume create "$work/setup/other"
default_id=$(btrfs inspect-internal rootid "$work/setup/default")
other_id=$(btrfs inspect-internal rootid "$work/setup/other")
printf 'default\n' >"$work/setup/default/sentinel"
printf 'other\n' >"$work/setup/other/sentinel"
btrfs subvolume set-default "$default_id" "$work/setup"
umount "$work/setup"

for spec in "default:$default_id" "explicit:$other_id" 'top:5'; do
    name=${spec%:*}
    id=${spec#*:}
    path="$work/mounts/$name"
    selector=$id
    [[ $name != default ]] || selector=
    payload=$(mount_payload "$name" "$whole" true true "$selector")
    json 201 "$payload" "$base/mounts"
    info "$path" "$whole" 1 "$id"
    fstab_entry "$path" "$whole" "${selector:+subvolid=$selector}"
    options=$(findmnt -rn -o OPTIONS --mountpoint "$path")
    [[ ,$options, == *,ro,* && $options =~ (^|,)(norecovery|nologreplay|rescue=nologreplay)(,|$) ]]
    case $name in
        default) [[ $(<"$path/sentinel") == default ]] ;;
        explicit) [[ $(<"$path/sentinel") == other ]] ;;
        top) [[ -d $path/default && -d $path/other ]] ;;
    esac
    json 409 "$(mount_payload duplicate "$whole" false true 5)" "$base/mounts"
    (cd "$path"; api 409 -X DELETE "$base/mounts/$name?remove_persistent=true")
    fstab_entry "$path" "$whole" "${selector:+subvolid=$selector}"
    api 204 -X DELETE "$base/mounts/$name"
    if [[ $name == explicit ]]; then
        json 409 "$(mount_payload "$name" "$whole" true true 5)" "$base/mounts"
    fi
    json 201 "$payload" "$base/mounts"
    api 204 -X DELETE "$base/mounts/$name?remove_persistent=true"
    [[ $(</etc/fstab) == '# Btrfs fixture' ]]
done

truncate -s 320M "$work/images/partitioned.img"
printf 'label: gpt\nstart=2048\n' | sfdisk "$work/images/partitioned.img" >/dev/null
parent=$(losetup --find --show --partscan "$work/images/partitioned.img")
partition=${parent}p1
[[ -b $partition ]] || skip 'loop partition nodes are unavailable.'
mkfs.btrfs -q "$partition"
json 201 "$(mount_payload partition "$partition" false false)" "$base/mounts"
path="$work/mounts/partition"
printf 'writable\n' >"$path/sentinel"
info "$path" "$partition" 1 5
api 204 -X DELETE "$base/mounts/partition"
json 201 "$(mount_payload partition "$partition" false true)" "$base/mounts"
[[ $(<"$path/sentinel") == writable ]]
api 204 -X DELETE "$base/mounts/partition"

attach() {
    json 201 "{\"image\":\"$1.img\",\"read_only\":false}" "$base/loops"
    loop_id=$(jq -er .id "$body")
    loop_device=$(jq -er '.device_path | select(test("^/dev/loop[0-9]+$"))' "$body")
}

truncate -s 256M "$work/images/managed.img"
mkfs.btrfs -q "$work/images/managed.img"
attach managed
json 422 "$(mount_payload managed "$loop_device" true true)" "$base/mounts"
jq -e '.error.code == "persistent_loop_mount"' "$body" >/dev/null
json 201 "$(mount_payload managed "$loop_device" false true)" "$base/mounts"
path="$work/mounts/managed"
info "$path" "$loop_device" 1 5
api 409 -X DELETE "$base/loops/$loop_id"
api 200 "$base/mounts"
jq -e --arg path "$path" 'any(.items[]; .mount_path == $path and (has("btrfs_info") | not))' "$body" >/dev/null
mount -t tmpfs tmpfs "$path"
api 200 "$base/mounts?include_btrfs_info=true"
jq -e --arg path "$path" '
    any(.items[]; .mount_path == $path and .fs_type == "btrfs" and .capacity != null and
        .btrfs_info == null and .btrfs_info_error == "mount_changed") and
    any(.items[]; .mount_path == $path and .fs_type == "tmpfs" and (has("btrfs_info") | not))
' "$body" >/dev/null
api 409 -X DELETE "$base/mounts/managed"
umount "$path"
api 204 -X DELETE "$base/mounts/managed"
api 202 -X DELETE "$base/loops/$loop_id"

# Both pool members are disposable managed loops. Mount externally using only
# these two explicit devices; never run a global btrfs device scan.
truncate -s 256M "$work/images/pool-a.img" "$work/images/pool-b.img"
attach pool-a
pool_a=$loop_device
pool_a_id=$loop_id
attach pool-b
pool_b=$loop_device
pool_b_id=$loop_id
mkfs.btrfs -q -d raid1 -m raid1 "$pool_a" "$pool_b"
for device in "$pool_a" "$pool_b"; do
    json 422 "$(mount_payload unsupported "$device" false true)" "$base/mounts"
    jq -e '.error.code == "unsupported_btrfs_source"' "$body" >/dev/null
done
mount -i -t btrfs -o "ro,norecovery,device=$pool_b" "$pool_a" "$work/pool"
info "$work/pool" "$pool_a" 2 5
for device in "$pool_a" "$pool_b"; do
    json 409 "$(mount_payload active "$device" false true)" "$base/mounts"
    # The safety check must use live membership, not the requested filesystem.
    payload=$(mount_payload active "$device" false true | jq -c '.fs_type = "ext4"')
    json 409 "$payload" "$base/mounts"
done
api 409 -X DELETE "$base/loops/$pool_b_id"
api 409 -X DELETE "$base/loops/$pool_a_id"
umount "$work/pool"
api 202 -X DELETE "$base/loops/$pool_b_id"
api 202 -X DELETE "$base/loops/$pool_a_id"
echo 'Btrfs standalone, subvolume, persistence, overmount and external pool safety passed.'

# Optional extra fixtures: boot from an ext4 device and attach two disposable
# 384 MiB blank virtio disks with serials hv-btrfs-a and hv-btrfs-b.
if [[ ${HIVEDENZ_BTRFS_BLOCK_FIXTURES:-} != yes ]]; then exit; fi
stop
fixture_disk() {
    local path disk
    for path in /sys/block/vd*/serial; do
        [[ -r $path && $(<"$path") == "$1" ]] || continue
        disk=${path%/serial}
        disk=${disk##*/}
        [[ $(<"/sys/block/$disk/size") == 786432 && -b /dev/$disk ]] || return 1
        if blkid -p "/dev/$disk"; then
            echo "Btrfs fixture $1 is not blank." >&2
            return 1
        fi
        printf '%s\n' "$disk"
        return
    done
    return 1
}

disk_a=$(fixture_disk hv-btrfs-a)
disk_b=$(fixture_disk hv-btrfs-b)
for disk in "$disk_a" "$disk_b"; do
    printf 'label: gpt\nstart=2048, size=640000\n' | sfdisk "/dev/$disk" >/dev/null
    [[ -b /dev/${disk}1 ]]
done
mkfs.btrfs -q -d raid1 -m raid1 "/dev/${disk_a}1" "/dev/${disk_b}1"
start '["ext4","btrfs"]' '["hv-btrfs-a","hv-btrfs-b"]'

api 200 "$base/format-targets"
target_id=$(jq -er --arg name "${disk_b}1" '
    .items[] | select(.device_name == $name and .eligible) | .id
' "$body")
format_request=$(jq -nc --arg id "$target_id" '{target_id:$id,fs_type:"ext4"}')
json 200 "$format_request" "$base/format-previews"
format_token=$(jq -er '.confirmation_token' "$body")
partition_request=$(jq -nc --arg disk "$disk_b" --arg name "${disk_b}1" '
    {operation:"delete",disk_name:$disk,partition_name:$name}
')
json 200 "$partition_request" "$base/partition-previews"
partition_token=$(jq -er '.confirmation_token' "$body")

mount -i -t btrfs -o "ro,norecovery,device=/dev/${disk_b}1" "/dev/${disk_a}1" "$work/pool"
api 200 "$base/format-targets"
jq -e --arg a "${disk_a}1" --arg b "${disk_b}1" '
    [.items[] | select((.device_name == $a or .device_name == $b) and
        .eligible == false and .reason == "busy")] | length == 2
' "$body" >/dev/null
json 409 "$format_request" "$base/format-previews"
jq -e '.error.code == "format_busy"' "$body" >/dev/null
json 409 "$partition_request" "$base/partition-previews"
jq -e '.error.code == "partition_edit_busy"' "$body" >/dev/null
api 409 -H "X-Confirmation-Token: $partition_token" -X DELETE "$base/partitions/${disk_b}1"
jq -e '.error.code == "partition_edit_busy"' "$body" >/dev/null

json 202 "$(jq -nc --arg token "$format_token" \
    '{confirmation_token:$token,erase_confirmed:true}')" "$base/format-jobs"
job_id=$(jq -er '.id' "$body")
for ((attempt=0; attempt<40; ++attempt)); do
    api 200 "$base/format-jobs/$job_id"
    case $(jq -er '.state' "$body") in
        failed|succeeded) break ;;
        *) sleep 0.1 ;;
    esac
done
jq -e '.state == "failed" and .failure == {code:"target_busy",target_may_have_changed:false}' "$body" >/dev/null
umount "$work/pool"
[[ $(blkid -p -s TYPE -o value "/dev/${disk_b}1") == btrfs ]]
echo 'Btrfs primary and secondary members block format and GPT edits before writing.'
