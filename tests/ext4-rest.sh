#!/usr/bin/env bash
set -euo pipefail

mode=${1:-api}
bin=${2:-zig-out/bin/hivedenz}
port=${HIVEDENZ_TEST_PORT:-18983}
[[ $# -le 2 && ( $mode == api || $mode == privileged ) && -x $bin ]] || {
    echo 'usage: bash tests/ext4-rest.sh [api|privileged] [path/to/hivedenz]' >&2
    exit 2
}

# Only the API mode may run on a development host. See privileged() below.
for command in curl jq; do command -v "$command" >/dev/null; done
umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/hivedenz-ext4.XXXXXXXX")
base="http://127.0.0.1:$port/api/v1/storage"
read -r token </proc/sys/kernel/random/uuid
printf '%s\n' "$token" >"$work/token"
pid=
mount_namespace_pid=
swap_path=
holder=
cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n $mount_namespace_pid ]]; then
        kill "$mount_namespace_pid" 2>/dev/null || true
        wait "$mount_namespace_pid" 2>/dev/null || true
    fi
    if [[ -n $swap_path ]]; then swapoff "$swap_path" || status=1; fi
    if [[ -n $holder ]]; then dmsetup remove --noudevsync "$holder" || status=1; fi
    if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
    if (( status )); then
        echo "ext4 test failed; logs at $work" >&2
        if [[ -f $work/server.log ]]; then tail -30 "$work/server.log" >&2; fi
        if [[ -s $work/body ]]; then jq -Mc 'del(.confirmation_token)' "$work/body" >&2 || true; fi
    else
        rm -r -- "$work"
    fi
    exit "$status"
}
trap cleanup EXIT

start() {
    local enabled=$1 ids=$2
    jq -n --arg token "$work/token" --arg mount "$work/mounts" --arg state "$work/state" \
        --arg docker_dir "$work" --argjson port "$port" --argjson enabled "$enabled" --argjson ids "$ids" \
        '{port:$port,token_file:$token,mount_root:$mount,state_root:$state,
          loop_image_root:null,enable_ext4_format:$enabled,enable_loop_format:false,format_disk_ids:$ids,
          docker:{socket_path:($docker_dir+"/docker.sock"),compose_root:($docker_dir+"/compose")},
          allowed_filesystems:["ext4","xfs"]}' >"$work/config.json"
    "$bin" serve "$work/config.json" >"$work/server.log" 2>&1 &
    pid=$!
    api 200 --retry 4 --retry-connrefused --retry-delay 1 "$base/filesystem-types"
}

request() {
    local expected=$1 status
    shift
    status=$(curl --noproxy '*' -sS --max-time 5 -o "$work/body" -w '%{http_code}' "$@")
    [[ $status == "$expected" ]] || {
        printf 'Expected HTTP %s, got %s: ' "$expected" "$status" >&2
        cat "$work/body" >&2
        return 1
    }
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

reject_xfs_format() {
    json 422 '{"target_id":"00000000000000000000000000000000","fs_type":"xfs"}' "$base/format-previews"
    jq -e '.error.code == "unsupported_format" and (has("confirmation_token") | not)' "$work/body" >/dev/null
    json 400 '{"confirmation_token":"00000000000000000000000000000000","erase_confirmed":true,"fs_type":"xfs"}' "$base/format-jobs"
    jq -e '.error.code == "invalid_request" and (has("id") | not)' "$work/body" >/dev/null
}

if [[ $mode == api ]]; then
    start false '[]'
    jq -e '(.items | type == "array") and .mount_allowlist == ["ext4","xfs"]
        and .formatters == [{name:"ext4",supported_targets:["disk","partition"],enabled_targets:[]}]' \
        "$work/body" >/dev/null
    request 401 "$base/partitions"
    api 200 "$base/partitions"
    jq -e '(.items | type == "array") and
        ([.items[].name] | . == sort) and
        all(.items[];
            .device_path == ("/dev/" + .name) and
            (.parent_name | type == "string" and length > 0) and
            (.partition_number | type == "number" and . > 0) and
            (.size_bytes | type == "number" and . >= 0) and
            (.start_bytes | type == "number" and . >= 0) and
            (.read_only | type == "boolean"))' "$work/body" >/dev/null
    request 401 "$base/format-targets"
    request 401 -X POST "$base/format-previews"
    request 401 -X POST "$base/format-jobs"
    request 401 "$base/format-jobs/00000000000000000000000000000000"
    api 503 "$base/format-targets"
    jq -e '.error.code == "format_disabled"' "$work/body" >/dev/null
    api 415 --data 'a=b' "$base/format-previews"
    json 400 '{"target_id":"a","fs_type":"ext4","device_path":"/dev/sda"}' "$base/format-previews"
    json 503 '{"target_id":"00000000000000000000000000000000","fs_type":"ext4"}' "$base/format-previews"
    reject_xfs_format
    json 400 '{"confirmation_token":"a"}' "$base/format-jobs"
    json 400 '{"confirmation_token":"00000000000000000000000000000000","erase_confirmed":false}' "$base/format-jobs"
    json 503 '{"confirmation_token":"00000000000000000000000000000000","erase_confirmed":true}' "$base/format-jobs"
    api 503 "$base/format-jobs/00000000000000000000000000000000"
    json 400 '{"device_name":"/dev/sdb1","name":"test","fs_type":"ext4"}' "$base/mounts"
    json 404 '{"device_name":"hivedenz-missing-partition","name":"test","fs_type":"ext4"}' "$base/mounts"
    kill "$pid" && wait "$pid" || true
    pid=
    start true '["no-test-disk-authorized"]'
    jq -e '.formatters == [{name:"ext4",supported_targets:["disk","partition"],enabled_targets:["disk","partition"]}]' \
        "$work/body" >/dev/null
    reject_xfs_format
    api 200 "$base/format-targets"
    jq -e 'all(.items[]; .eligible == false)' "$work/body" >/dev/null
    api 404 "$base/format-jobs/00000000000000000000000000000000"
    json 409 '{"confirmation_token":"00000000000000000000000000000000","erase_confirmed":true}' "$base/format-jobs"
    jq -e '.error.code == "format_confirmation_invalid"' "$work/body" >/dev/null
    echo 'Partition inventory and ext4 API discovery, authentication and validation passed.'
    exit
fi

# Disposable VM fixtures (unique virtio serials):
#   hv-ext4-root      the guest's ext4 boot disk (rejection only)
#   hv-ext4-whole     blank whole disk without partitions
#   hv-ext4-parts     GPT disk with two disposable Linux data partitions
#   hv-ext4-firmware  GPT disk with an unmounted EFI system partition (rejection only)
[[ ${HIVEDENZ_DISPOSABLE_EXT4_VM:-} == yes && $EUID -eq 0 ]] || {
    echo 'SKIP: requires root inside a disposable VM with dedicated fixture disks.' >&2
    exit 77
}
for command in blkid dumpe2fs e2fsck sfdisk sha256sum mount umount unshare mkswap swapon swapoff partx blockdev dmsetup; do
    command -v "$command" >/dev/null
done
start true '["hv-ext4-root","hv-ext4-whole","hv-ext4-parts","hv-ext4-firmware"]'
jq -e '.formatters[0].enabled_targets == ["disk","partition"]' "$work/body" >/dev/null

find_target() {
    api 200 "$base/format-targets"
    jq -cer --arg serial "$1" --arg kind "$2" --argjson number "${3:-null}" \
        '.items | map(select(.serial == $serial and .kind == $kind and .partition_number == $number)) |
         select(length == 1) | .[0]' "$work/body"
}

preview_target() {
    local id
    id=$(jq -er '.id' <<<"$1")
    json "$2" "$(jq -nc --arg id "$id" '{target_id:$id,fs_type:"ext4"}')" "$base/format-previews"
}

submit_preview() {
    local submission
    submission=$(jq -nc --arg token "$1" '{confirmation_token:$token,erase_confirmed:true}')
    json 202 "$submission" "$base/format-jobs"
    job_id=$(jq -er '.id' "$work/body")
    json 409 "$submission" "$base/format-jobs"
    jq -e '.error.code == "format_confirmation_invalid"' "$work/body" >/dev/null
}

wait_for_job() {
    local expected=$1 state
    for ((attempt = 0; attempt < 120; attempt++)); do
        api 200 "$base/format-jobs/$job_id"
        state=$(jq -er '.state' "$work/body")
        if [[ $state == "$expected" ]]; then return; fi
        case "$state" in
            succeeded|failed) cat "$work/body" >&2; return 1 ;;
        esac
        sleep 0.25
    done
    echo 'format job timed out' >&2
    return 1
}

job_for() {
    preview_target "$1" 200
    submit_preview "$(jq -er '.confirmation_token' "$work/body")"
    wait_for_job succeeded
}

check_fs() {
    local device=$1
    [[ $(blkid -p -s TYPE -o value "$device") == ext4 ]]
    dumpe2fs -h "$device" 2>/dev/null | grep -q '^Journal inode:'
    e2fsck -fn "$device"
}

whole=$(find_target hv-ext4-whole disk)
parent=$(find_target hv-ext4-parts disk)
part=$(find_target hv-ext4-parts partition 1)
sibling=$(find_target hv-ext4-parts partition 2)
whole_path=$(jq -er '.device_path' <<<"$whole")
parent_path=$(jq -er '.device_path' <<<"$parent")
part_path=$(jq -er '.device_path' <<<"$part")
sibling_path=$(jq -er '.device_path' <<<"$sibling")
# Guard against fixture mixups even if the API incorrectly labels disks.
for path in "$whole_path" "$parent_path" "$part_path" "$sibling_path"; do
    [[ $path =~ ^/dev/vd[a-z]+[0-9]*$ && -b $path ]]
done
[[ $part_path == "${parent_path}1" && $sibling_path == "${parent_path}2" && $whole_path != "$parent_path" ]]
[[ $(<"/sys/block/${whole_path##*/}/serial") == hv-ext4-whole ]]
[[ $(<"/sys/block/${parent_path##*/}/serial") == hv-ext4-parts ]]
api 200 "$base/partitions"
jq -e --arg parent "${parent_path##*/}" --arg part "$part_path" --arg sibling "$sibling_path" '
    [.items[] | select(.parent_name == $parent)] |
    length == 2 and
    any(.[]; .device_path == $part and .partition_number == 1 and
        .size_bytes == 67108864 and .start_bytes == 1048576 and .read_only == false) and
    any(.[]; .device_path == $sibling and .partition_number == 2)
' "$work/body" >/dev/null
api 200 "$base/drives"
jq -e --arg parent "$parent_path" --arg part "$part_path" '
    .items | any(.device_path == $parent) and all(.device_path != $part)
' "$work/body" >/dev/null
[[ $(jq -r '.reason' <<<"$parent") == has_partitions ]]
base_layout=$(sfdisk --dump "$parent_path")
base_sibling=$(sha256sum "$sibling_path")
preview_target "$parent" 422
root_disk=$(find_target hv-ext4-root disk)
[[ $(jq -r '.reason' <<<"$root_disk") == protected_device ]]
preview_target "$root_disk" 422
firmware_partition=$(find_target hv-ext4-firmware partition 1)
[[ $(jq -r '.reason' <<<"$firmware_partition") == protected_device ]]
preview_target "$firmware_partition" 422

job_for "$whole"
check_fs "$whole_path"
job_for "$part"
check_fs "$part_path"
[[ $(sfdisk --dump "$parent_path") == "$base_layout" && $(sha256sum "$sibling_path") == "$base_sibling" ]]

for path in "$whole_path" "$part_path"; do
    mount_name=${path##*/}
    point="$work/mounts/$mount_name"
    payload=$(jq -nc --arg name "$mount_name" \
        '{name:$name,device_name:$name,fs_type:"ext4",read_only:false}')
    json 201 "$payload" "$base/mounts"
    jq -e --arg dev "$path" --arg point "$point" \
        '.device_path == $dev and .mount_path == $point and .read_only == false' "$work/body" >/dev/null
    api 200 "$base/mounts"
    jq -e --arg dev "$path" --arg point "$point" \
        '.items | any(.device == $dev and .mount_path == $point)' "$work/body" >/dev/null
    if [[ $path == "$part_path" ]]; then
        api 200 "$base/partitions"
        jq -e --arg dev "$path" '.items | any(.device_path == $dev)' "$work/body" >/dev/null
    fi
    json 409 "$(jq -c '.name = "duplicate"' <<<"$payload")" "$base/mounts"
    printf 'hivedenz-ext4\n' >"$point/sentinel"
    if [[ $path == "$whole_path" ]]; then
        preview_target "$(find_target hv-ext4-whole disk)" 409
    else
        preview_target "$(find_target hv-ext4-parts partition 1)" 409
    fi
    jq -e '.error.code == "format_busy"' "$work/body" >/dev/null
    api 204 -X DELETE "$base/mounts/$mount_name"
    json 201 "$(jq -c 'del(.read_only)' <<<"$payload")" "$base/mounts"
    jq -e '.read_only == false' "$work/body" >/dev/null
    [[ $(<"$point/sentinel") == hivedenz-ext4 ]]
    api 204 -X DELETE "$base/mounts/$mount_name"
    json 201 "$(jq -c '.read_only = true' <<<"$payload")" "$base/mounts"
    jq -e '.read_only == true' "$work/body" >/dev/null
    [[ $(<"$point/sentinel") == hivedenz-ext4 ]]
    if (printf 'unexpected write\n' >"$point/readonly") 2>/dev/null; then
        echo 'Read-only mount accepted a write.' >&2
        exit 1
    fi
    api 204 -X DELETE "$base/mounts/$mount_name"
done
# A persistent partition mount keeps its partition source and blocks formatting.
persistent=$(jq -nc --arg name "${part_path##*/}" \
    '{name:"persisted",device_name:$name,fs_type:"ext4",persistent:true}')
json 201 "$persistent" "$base/mounts"
api 204 -X DELETE "$base/mounts/persisted"
preview_target "$(find_target hv-ext4-parts partition 1)" 409
jq -e '.error.code == "format_persistent_mount"' "$work/body" >/dev/null
json 201 "$persistent" "$base/mounts"
api 204 -X DELETE "$base/mounts/persisted?remove_persistent=true"
preview_target "$(find_target hv-ext4-parts partition 1)" 200

# Mount after preview in a different namespace. The daemon must lose the
# exclusive kernel claim even though /proc/self/mountinfo cannot see that mount.
preview_target "$(find_target hv-ext4-whole disk)" 200
confirmation=$(jq -er '.confirmation_token' "$work/body")
before_busy=$(sha256sum "$whole_path")
mkdir "$work/private_mount"
mkfifo "$work/release"
exec {release_fd}<>"$work/release"
unshare --mount --propagation private bash -ec '
    mount -t ext4 -o ro,noload "$1" "$2/private_mount"
    printf "%s\n" ready >"$2/private_ready"
    read -r line <"$2/release"
    umount "$2/private_mount"
' bash "$whole_path" "$work" &
mount_namespace_pid=$!
for ((attempt = 0; attempt < 30; attempt++)); do
    [[ -s $work/private_ready ]] && break
    sleep 0.1
done
[[ -s $work/private_ready ]]
submit_preview "$confirmation"
wait_for_job failed
jq -e '.failure == {code:"target_busy",target_may_have_changed:false}' "$work/body" >/dev/null
printf '%s\n' release >&"$release_fd"
exec {release_fd}>&-
wait "$mount_namespace_pid"
mount_namespace_pid=
[[ $(sha256sum "$whole_path") == "$before_busy" ]]

# Re-create the kernel partition node after confirmation, without touching disk bytes.
preview_target "$(find_target hv-ext4-parts partition 2)" 200
confirmation=$(jq -er '.confirmation_token' "$work/body")
partx --delete --nr 2 "$parent_path"
partx --add --nr 2 "$parent_path"
submit_preview "$confirmation"
wait_for_job failed
jq -e '.failure == {code:"target_changed",target_may_have_changed:false}' "$work/body" >/dev/null
[[ $(sha256sum "$sibling_path") == "$base_sibling" ]]

blockdev --setro "$whole_path"
readonly_target=$(find_target hv-ext4-whole disk)
[[ $(jq -r '.reason' <<<"$readonly_target") == read_only ]]
preview_target "$readonly_target" 422
blockdev --setrw "$whole_path"

# A live device-mapper consumer holds the backing block device without mounting it.
holder_name=hivedenz-ext4-holder
dmsetup create --noudevsync "$holder_name" --table "0 2048 linear $whole_path 0"
holder=$holder_name
preview_target "$(find_target hv-ext4-whole disk)" 409
jq -e '.error.code == "format_busy"' "$work/body" >/dev/null
dmsetup remove --noudevsync "$holder"
holder=

# Use the known disposable second partition, after checking sibling isolation.
mkswap "$sibling_path" >/dev/null
swapon "$sibling_path"
swap_path=$sibling_path
preview_target "$(find_target hv-ext4-parts partition 2)" 409
jq -e '.error.code == "format_busy"' "$work/body" >/dev/null
swapoff "$swap_path"
swap_path=

first_uuid=$(blkid -p -s UUID -o value "$whole_path")
job_for "$(find_target hv-ext4-whole disk)"
check_fs "$whole_path"
[[ $(blkid -p -s UUID -o value "$whole_path") != "$first_uuid" ]]
echo 'Partition inventory, ext4 jobs, fsck and REST mount round trips passed.'
