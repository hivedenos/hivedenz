#!/usr/bin/env bash
set -euo pipefail

usage() {
    echo "usage: bash tests/loop-rest.sh [api|privileged] [path/to/hivedenz]" >&2
    exit 2
}

mode=${1:-api}
bin=${2:-zig-out/bin/hivedenz}
port=${HIVEDENZ_TEST_PORT:-18982}
[[ $# -le 2 && ( $mode == api || $mode == privileged ) ]] || usage
[[ -x $bin ]] || { echo "Build hivedenz with zig build first." >&2; exit 2; }
for command in curl jq; do command -v "$command" >/dev/null; done
if [[ $mode == privileged ]]; then
    if [[ $EUID -ne 0 || ! -c /dev/loop-control || ! -w /dev/loop-control ]]; then
        echo "SKIP: privileged loop test requires root and accessible /dev/loop-control." >&2
        exit 77
    fi
    for command in losetup mkfs.ext4 blkid truncate; do command -v "$command" >/dev/null; done
fi

umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/hivedenz-loop.XXXXXXXX")
base="http://127.0.0.1:$port/api/v1/storage"
read -r token </proc/sys/kernel/random/uuid
pid=
mount_cleanup=

cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n $mount_cleanup && -n $pid ]]; then
        curl --noproxy '*' -fsS --max-time 3 -H "Authorization: Bearer $token" \
            -X DELETE "$base/mounts/$mount_cleanup" >/dev/null || status=1
    fi
    if [[ -n $pid ]]; then
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    if [[ $status == 0 ]]; then
        rm -rf -- "$work"
    else
        echo "Loop test failed; retained test workspace: $work" >&2
        if [[ -e $work/server.log ]]; then tail -20 "$work/server.log" >&2; fi
    fi
    exit "$status"
}
trap cleanup EXIT

mkdir "$work/images"
printf '%s\n' "$token" >"$work/token"
ln -s /etc/passwd "$work/images/symlink.img"
mkdir "$work/images/directory.img"
mkfifo "$work/images/pipe.img"
image="$work/images/disk.img"

jq -n --arg token "$work/token" --arg mount "$work/mounts" --arg images "$work/images" \
    --argjson port "$port" '{token_file:$token,mount_root:$mount,loop_image_root:$images,port:$port}' \
    >"$work/config.json"
"$bin" serve "$work/config.json" >"$work/server.log" 2>&1 &
pid=$!
body="$work/body.json"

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

api 200 --retry 4 --retry-connrefused --retry-delay 1 "$base/loops"
jq -e '.items == []' "$body" >/dev/null
request 401 "$base/loops"
request 401 -X POST "$base/loops"
request 401 -X DELETE "$base/loops/00000000000000000000000000000000"
api 404 -X DELETE "$base/loops/00000000000000000000000000000000"
api 415 --data 'image=disk.img' "$base/loops"
json 400 '{"image":"disk.img"}' "$base/loops"
json 400 '{"read_only":false}' "$base/loops"
for invalid in /etc/passwd ../disk.img sub/disk.img symlink.img directory.img pipe.img; do
    json 400 "$(jq -nc --arg image "$invalid" '{image:$image,read_only:false}')" "$base/loops"
    jq -e '.error.code == "invalid_loop_image"' "$body" >/dev/null
done
json 404 '{"image":"missing.img","read_only":false}' "$base/loops"
api 200 "$base/loops"
jq -e '.items == []' "$body" >/dev/null

if [[ $mode == api ]]; then
    api 200 "$base/mounts"
    jq -e 'all(.items[]; has("block_device_path") and
        (.block_device_path | . == null or startswith("/dev/")))' "$body" >/dev/null
    echo "Loop REST authorization, validation and empty inventory passed."
    exit
fi

truncate -s 64M -- "$image"
ln -- "$image" "$work/images/alias.img"
json 201 '{"image":"disk.img","read_only":false}' "$base/loops"
id=$(jq -er '.id | select(test("^[0-9a-f]{32}$"))' "$body")
device=$(jq -er '.device_path | select(test("^/dev/loop[0-9]+$"))' "$body")
name=${device##*/}
jq -e --arg name "$name" '.device_name == $name and .image == "disk.img" and .read_only == false' \
    "$body" >/dev/null
api 200 "$base/loops"
jq -e --arg id "$id" '.items | length == 1 and .[0].id == $id' "$body" >/dev/null
json 409 '{"image":"alias.img","read_only":true}' "$base/loops"
jq -e '.error.code == "duplicate_loop_image"' "$body" >/dev/null
api 200 "$base/drives"
jq -e --arg device "$device" '.items | any(.device_path == $device and .size_bytes == 67108864)' \
    "$body" >/dev/null

# Format through a descriptor only after independently checking that it holds our new image.
exec {held}<>"$device"
backing=$(losetup --noheadings --raw --output BACK-FILE -- "$device")
[[ $backing -ef $image ]]
mkfs.ext4 -q "/proc/$$/fd/$held"
[[ $(blkid -p -s TYPE -o value "/proc/$$/fd/$held") == ext4 ]]

mount_payload=$(jq -nc --arg name "$name" \
    '{name:$name,device_name:$name,fs_type:"ext4",read_only:false}')
point="$work/mounts/$name"
mkdir "$point"
printf 'keep\n' >"$point/.keep"
json 409 "$mount_payload" "$base/mounts"
jq -e '.error.code == "mount_conflict" and (.error.message | contains("not empty"))' "$body" >/dev/null
[[ $(<"$point/.keep") == keep ]]
rm -- "$point/.keep"
mount_cleanup=$name
json 201 "$mount_payload" "$base/mounts"
api 200 "$base/mounts"
jq -e --arg point "$point" --arg device "$device" \
    'any(.items[]; .mount_path == $point and .block_device_path == $device)' "$body" >/dev/null
json 409 "$mount_payload" "$base/mounts"
jq -e '.error.code == "mount_conflict" and (.error.message | contains("mount name is already in use"))' "$body" >/dev/null
json 409 "$(jq -c '.name = "duplicate"' <<<"$mount_payload")" "$base/mounts"
jq -e '.error.code == "mount_conflict" and (.error.message | contains("device is already mounted"))' "$body" >/dev/null
printf 'hivedenz-loop\n' >"$point/sentinel"
api 409 -X DELETE "$base/loops/$id"
jq -e '.error.code == "loop_mounted"' "$body" >/dev/null
api 204 -X DELETE "$base/mounts/$name"
json 201 "$(jq -c '.read_only = true' <<<"$mount_payload")" "$base/mounts"
[[ $(<"$point/sentinel") == hivedenz-loop ]]
if (printf 'unexpected write\n' >"$point/readonly") 2>/dev/null; then
    echo 'Read-only mount accepted a write.' >&2
    exit 1
fi
api 204 -X DELETE "$base/mounts/$name"
mount_cleanup=

api 202 -X DELETE "$base/loops/$id"
jq -e '.state == "detach_requested"' "$body" >/dev/null
api 404 -X DELETE "$base/loops/$id"
backing=$(losetup --noheadings --raw --output BACK-FILE -- "$device")
[[ $backing -ef $image ]]
exec {held}>&-
associated=$(losetup --associated "$image")
[[ -z $associated ]]

json 201 '{"image":"disk.img","read_only":true}' "$base/loops"
readonly_id=$(jq -er '.id' "$body")
jq -e '.read_only == true' "$body" >/dev/null
api 202 -X DELETE "$base/loops/$readonly_id"
associated=$(losetup --associated "$image")
[[ -z $associated ]]
if [[ ${HIVEDENZ_DISPOSABLE_EXT4_VM:-} == yes ]]; then
    # The disposable guest loads loop with max_part=8 to expose partition nodes.
    partitioned="$work/images/partitioned.img"
    truncate -s 80M -- "$partitioned"
    printf 'label: gpt\nunit: sectors\n\nstart=2048, size=131072, type=L\n' | sfdisk --quiet "$partitioned"
    mkfs.ext4 -q -b 4096 -E offset=1048576 "$partitioned" 16384
    json 201 '{"image":"partitioned.img","read_only":false}' "$base/loops"
    part_loop_id=$(jq -er '.id' "$body")
    part_device=$(jq -er '.device_path | select(test("^/dev/loop[0-9]+$"))' "$body")
    backing=$(losetup --noheadings --raw --output BACK-FILE -- "$part_device")
    [[ $backing -ef $partitioned && -b ${part_device}p1 ]]
    api 200 "$base/partitions"
    jq -e --arg parent "${part_device##*/}" --arg part "${part_device}p1" \
        '.items | any(.parent_name == $parent and .device_path == $part and .partition_number == 1)' \
        "$body" >/dev/null
    part_payload=$(jq -nc --arg dev "${part_device##*/}p1" \
        '{name:"loop-partition",device_name:$dev,fs_type:"ext4"}')
    json 422 "$(jq -c '.persistent = true' <<<"$part_payload")" "$base/mounts"
    jq -e '.error.code == "persistent_loop_mount"' "$body" >/dev/null
    mount_cleanup=loop-partition
    json 201 "$part_payload" "$base/mounts"
    api 409 -X DELETE "$base/loops/$part_loop_id"
    jq -e '.error.code == "loop_mounted"' "$body" >/dev/null
    api 204 -X DELETE "$base/mounts/loop-partition"
    mount_cleanup=
    api 202 -X DELETE "$base/loops/$part_loop_id"
    echo "Managed loop partition lifecycle and persistence guard passed."
fi
echo "Loop REST writable and read-only attach, ext4 mount cycle and deferred release passed."
