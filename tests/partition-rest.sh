#!/usr/bin/env bash
set -euo pipefail

mode=${1:-api}
bin=${2:-zig-out/bin/hivedenz}
port=${HIVEDENZ_TEST_PORT:-18984}
[[ $# -le 2 && ( $mode == api || $mode == privileged ) && -x $bin ]] || {
    echo 'usage: bash tests/partition-rest.sh [api|privileged] [path/to/hivedenz]' >&2
    exit 2
}

for command in curl jq; do command -v "$command" >/dev/null; done
umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/hivedenz-partitions.XXXXXXXX")
base="http://127.0.0.1:$port/api/v1/storage"
read -r token </proc/sys/kernel/random/uuid
printf '%s\n' "$token" >"$work/token"
pid=
mounted=
cleanup() {
    local status=$?
    trap - EXIT
    if [[ -n $mounted && -n $pid ]]; then
        api 204 -X DELETE "$base/mounts/$mounted?remove_persistent=true" || status=1
    fi
    if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
    if (( status )); then
        echo "Partition test failed; logs at $work" >&2
        if [[ -f $work/server.log ]]; then tail -30 "$work/server.log" >&2; fi
        if [[ -s $work/body ]]; then jq -Mc 'del(.confirmation_token)' "$work/body" >&2 || true; fi
    else
        rm -r -- "$work"
    fi
    exit "$status"
}
trap cleanup EXIT

start() {
    jq -n --arg token "$work/token" --arg mount "$work/mounts" --arg state "$work/state" \
        --argjson port "$port" --argjson enabled "$1" --argjson ids "$2" \
        '{port:$port,token_file:$token,mount_root:$mount,state_root:$state,
          enable_partition_edits:$enabled,partition_disk_ids:$ids}' >"$work/config.json"
    "$bin" serve "$work/config.json" >"$work/server.log" 2>&1 &
    pid=$!
    api 200 --retry 4 --retry-connrefused --retry-delay 1 "$base/partitions"
}

request() {
    local expected=$1 status
    shift
    status=$(curl --noproxy '*' -sS --max-time 10 -o "$work/body" -w '%{http_code}' "$@")
    if [[ $status != "$expected" ]]; then
        printf 'Expected HTTP %s, got %s: ' "$expected" "$status" >&2
        jq -Mc 'del(.confirmation_token)' "$work/body" >&2 || true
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

check_error() { jq -e --arg code "$1" '.error.code == $code' "$work/body" >/dev/null; }

if [[ $mode == api ]]; then
    start false '[]'
    request 401 -X POST "$base/partition-previews"
    request 401 -X POST "$base/partitions"
    request 401 -X DELETE "$base/partitions/sda1"
    api 400 -X POST "$base/partitions"
    api 400 -H 'X-Confirmation-Token: invalid' -X DELETE "$base/partitions/sda1"
    api 415 --data 'a=b' "$base/partition-previews"
    json 400 '{"operation":"create","disk_name":"/dev/sda","start_bytes":1048576,"size_bytes":33554432}' "$base/partition-previews"
    json 400 '{"operation":"create","disk_name":"sda"}' "$base/partition-previews"
    json 400 '{"operation":"delete","disk_name":"sda","partition_name":"sda1","size_bytes":1}' "$base/partition-previews"
    json 503 '{"operation":"create","disk_name":"sda","start_bytes":1048576,"size_bytes":33554432}' "$base/partition-previews"
    check_error partition_edits_disabled
    api 503 -H 'X-Confirmation-Token: 00000000000000000000000000000000' -X POST "$base/partitions"
    api 503 -H 'X-Confirmation-Token: 00000000000000000000000000000000' -X DELETE "$base/partitions/sda1"
    echo 'Partition edit authentication, request validation, and opt-in gate passed.'
    exit
fi

# Fixtures: blank 96 MiB virtio disk hv-gpt-edit, ext4 boot disk hv-ext4-root,
# and GPT disk with an unmounted EFI partition hv-ext4-firmware (rejection only).
[[ ${HIVEDENZ_DISPOSABLE_GPT_VM:-} == yes && $EUID -eq 0 ]] || {
    echo 'SKIP: requires root inside a disposable VM with a dedicated GPT fixture disk.' >&2
    exit 77
}
for command in blkid sha256sum dd sfdisk mkfs.ext4; do command -v "$command" >/dev/null; done
fixture_disk() {
    local path
    for path in /sys/block/vd*/serial; do
        if [[ -r $path ]] && [[ $(<"$path") == "$1" ]]; then
            path=${path%/serial}
            printf '%s\n' "${path##*/}"
            return
        fi
    done
    return 1
}

disk=$(fixture_disk hv-gpt-edit)
boot_disk=$(fixture_disk hv-ext4-root)
firmware_disk=$(fixture_disk hv-ext4-firmware)
[[ $disk =~ ^vd[a-z]+$ && $disk != "$boot_disk" && -b /dev/$disk ]]
[[ $(<"/sys/block/$disk/size") == 196608 ]]
if blkid -p "/dev/$disk"; then echo 'Fixture disk must be blank.' >&2; exit 1; fi
start true '["hv-gpt-edit","hv-ext4-root","hv-ext4-firmware"]'

preview_create() {
    json "$1" "$(jq -nc --arg disk "${3:-$disk}" --argjson start "$2" \
        '{operation:"create",disk_name:$disk,start_bytes:$start,size_bytes:33554432}')" \
        "$base/partition-previews"
}

preview_delete() {
    json "$1" "$(jq -nc --arg disk "$disk" --arg part "$2" \
        '{operation:"delete",disk_name:$disk,partition_name:$part}')" "$base/partition-previews"
}

confirm() {
    api "$1" -H "X-Confirmation-Token: $2" -X "$3" "$base/$4"
}

partition_name() {
    api 200 "$base/partitions"
    jq -er --arg disk "$disk" --argjson number "$1" \
        '.items | map(select(.parent_name == $disk and .partition_number == $number)) | select(length == 1) | .[0].name' \
        "$work/body"
}

preview_create 422 1048576 "$boot_disk"
check_error partition_target_ineligible
preview_create 422 1048576 "$firmware_disk"
check_error partition_target_ineligible
before=$(sha256sum "/dev/$disk")
preview_create 422 1048577
check_error invalid_partition_layout
preview_create 200 1048576
jq -e --arg disk "$disk" '.target == {
    disk_name:$disk, disk_id:"hv-gpt-edit", disk_size_bytes:100663296,
    partition_number:1, start_bytes:1048576, size_bytes:33554432}' "$work/body" >/dev/null
first=$(jq -er '.confirmation_token' "$work/body")
preview_create 200 42991616
stale=$(jq -er '.confirmation_token' "$work/body")
[[ $(sha256sum "/dev/$disk") == "$before" ]]
confirm 201 "$first" POST partitions
confirm 409 "$first" POST partitions
check_error partition_confirmation_invalid
confirm 409 "$stale" POST partitions
check_error partition_target_changed
first_name=$(partition_name 1)
preview_create 422 1048576
check_error invalid_partition_layout
preview_create 200 42991616
confirm 201 "$(jq -er '.confirmation_token' "$work/body")" POST partitions
second_name=$(partition_name 2)
[[ $first_name == "${disk}1" && $second_name == "${disk}2" && -b /dev/$second_name ]]
sfdisk --verify "/dev/$disk"

# A file system on the verified second fixture partition lets us test active users and fstab.
mkfs.ext4 -q "/dev/$second_name"
mount_payload=$(jq -nc --arg device "$second_name" \
    '{name:"partition-sibling",device_name:$device,fs_type:"ext4",persistent:true}')
preview_delete 200 "$first_name"
busy=$(jq -er '.confirmation_token' "$work/body")
json 201 "$mount_payload" "$base/mounts"
mounted=partition-sibling
confirm 409 "$busy" DELETE "partitions/$first_name"
check_error partition_edit_busy
api 204 -X DELETE "$base/mounts/$mounted"
preview_delete 409 "$first_name"
check_error partition_persistent_mount
api 204 -X DELETE "$base/mounts/$mounted?remove_persistent=true"
mounted=

# Mark the selected partition so a delete that wiped its payload cannot pass.
[[ -b /dev/$first_name ]]
marker='payload must survive GPT entry deletion'
printf '%s' "$marker" | dd of="/dev/$first_name" bs=4096 conv=notrunc,fsync status=none
[[ $(dd if="/dev/$disk" iflag=skip_bytes,count_bytes skip=1048576 count="${#marker}" status=none) == "$marker" ]]
payload_hash=$(dd if="/dev/$disk" bs=4096 skip=256 count=1 status=none | sha256sum)
sibling_hash=$(sha256sum "/dev/$second_name")
preview_delete 200 "$first_name"
delete=$(jq -er '.confirmation_token' "$work/body")
confirm 409 "$delete" POST partitions
check_error partition_confirmation_invalid
confirm 409 "$delete" DELETE "partitions/$second_name"
check_error partition_confirmation_invalid
confirm 204 "$delete" DELETE "partitions/$first_name"
confirm 409 "$delete" DELETE "partitions/$first_name"
check_error partition_confirmation_invalid
api 200 "$base/partitions"
jq -e --arg disk "$disk" --arg sibling "$second_name" \
    '[.items[] | select(.parent_name == $disk) | .name] == [$sibling]' "$work/body" >/dev/null
[[ $(sha256sum "/dev/$second_name") == "$sibling_hash" ]]
[[ $(dd if="/dev/$disk" bs=4096 skip=256 count=1 status=none | sha256sum) == "$payload_hash" ]]
sfdisk --verify "/dev/$disk"
preview_delete 200 "$second_name"
confirm 204 "$(jq -er '.confirmation_token' "$work/body")" DELETE "partitions/$second_name"
api 200 "$base/partitions"
jq -e --arg disk "$disk" '.items | all(.parent_name != $disk)' "$work/body" >/dev/null
[[ $(blkid -p -s PTTYPE -o value "/dev/$disk") == gpt ]]
echo 'GPT create/delete, rescan, stale confirmation, protected and busy rejection, and data preservation passed.'
