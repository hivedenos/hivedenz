#!/usr/bin/env bash
set -euo pipefail

mode=${1:-api}
bin=${2:-zig-out/bin/hivedenz}
port=${HIVEDENZ_TEST_PORT:-18987}
[[ $# -le 2 && ( $mode == api || $mode == privileged ) ]] || {
    echo 'usage: bash tests/mergerfs-rest.sh [api|privileged] [path/to/hivedenz]' >&2
    exit 2
}

skip() {
    echo "SKIP: $*" >&2
    exit 77
}

for command in curl jq; do command -v "$command" >/dev/null || skip "missing $command."; done

if [[ $mode == privileged ]]; then
    [[ ${HIVEDENZ_DISPOSABLE_MERGERFS_VM:-} == yes ]] ||
        skip 'set HIVEDENZ_DISPOSABLE_MERGERFS_VM=yes in a disposable test environment.'
    for command in unshare realpath findmnt mount mountpoint umount getfattr; do
        command -v "$command" >/dev/null || skip "missing $command."
    done
    [[ -c /dev/fuse && -r /dev/fuse && -w /dev/fuse ]] || skip '/dev/fuse is unavailable.'
    helper=${HIVEDENZ_MERGERFS_EXECUTABLE:-$(command -v mergerfs || true)}
    [[ -n $helper && -x $helper ]] || skip 'no executable mergerfs; set HIVEDENZ_MERGERFS_EXECUTABLE.'
    helper=$(realpath -e -- "$helper")
    if [[ ${HIVEDENZ_MERGERFS_PRIVATE_NS:-} != "$(readlink /proc/self/ns/mnt)" ]]; then
        ns=(--mount --propagation private)
        if (( EUID != 0 )) || ! unshare "${ns[@]}" true 2>/dev/null; then
            ns=(--user --map-root-user "${ns[@]}")
            unshare "${ns[@]}" true 2>/dev/null || skip 'cannot create a private mount namespace.'
        fi
        exec unshare "${ns[@]}" bash -c '
            export HIVEDENZ_MERGERFS_PRIVATE_NS=$(readlink /proc/self/ns/mnt)
            exec bash "$@"
        ' _ "$0" "$mode" "$bin"
    fi
    (( EUID == 0 )) || skip 'requires root (mapped root in a private user namespace is supported).'
fi
[[ -x $bin ]] || { echo "Missing daemon executable: $bin" >&2; exit 2; }
umask 077
default_tmp=/tmp
[[ $mode != privileged ]] || default_tmp=/var/tmp
work=$(mktemp -d "${TMPDIR:-$default_tmp}/hivedenz-mergerfs.XXXXXXXX")
base="http://127.0.0.1:$port/api/v1/storage"
body="$work/body.json"
read -r token </proc/sys/kernel/random/uuid
printf '%s\n' "$token" >"$work/token"
pid=
private_etc=false
pinned_fstab=false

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
    if [[ $mode == privileged ]]; then
        for pool in "$work"/mounts/* "$work/probe"; do
            [[ $pool != "$work/mounts/backing" ]] || continue
            if mountpoint -q "$pool"; then umount "$pool" || status=1; fi
        done
        if mountpoint -q "$work/mounts/backing"; then
            umount "$work/mounts/backing" || status=1
        fi
        if $pinned_fstab; then umount /etc/fstab || status=1; fi
        if $private_etc; then umount /etc || status=1; fi
    fi
    if (( status )); then
        if (( status != 77 )); then
            echo "mergerfs test failed; logs at $work" >&2
            if [[ -f $work/server.log ]]; then tail -30 "$work/server.log" >&2; fi
        else
            rm -r -- "$work"
        fi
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

error_code() {
    jq -e --arg code "$1" '.error.code == $code' "$body" >/dev/null
}

start() {
    local executable=${2:-"$work/no-such-helper"} branches=${3:-[]} disk_ids=${4:-[]} select_mounts=${5:-true}
    jq -n --arg token "$work/token" --arg mount "$work/mounts" \
        --arg images "$work/images" --arg state "$work/state" --arg docker_dir "$work" \
        --argjson port "$port" --argjson allow "$1" \
        --arg executable "$executable" --argjson branches "$branches" --argjson disk_ids "$disk_ids" \
        --argjson select_mounts "$select_mounts" \
        '{port:$port,token_file:$token,mount_root:$mount,allowed_filesystems:$allow,
          loop_image_root:$images,state_root:$state,mergerfs_branches:$branches,
          mergerfs_executable:$executable,
          allow_mergerfs_mounted_branches:$select_mounts,
          enable_ext4_format:($disk_ids|length>0),enable_loop_format:false,format_disk_ids:$disk_ids,
          enable_partition_edits:($disk_ids|length>0),partition_disk_ids:$disk_ids,
          docker:{socket_path:($docker_dir+"/docker.sock"),compose_root:($docker_dir+"/compose")}}' \
        >"$work/config.json"
    "$bin" serve "$work/config.json" >"$work/server.log" 2>&1 &
    pid=$!
    api 200 --retry 4 --retry-connrefused --retry-delay 1 "$base/filesystem-types"
}

mkdir "$work/images"
start '["ext4"]'
jq -e '.mergerfs | .allowed == false and .configured == false and .mounted_branches_allowed' "$body" >/dev/null || {
    echo 'Missing independent mergerfs capability reporting for a disabled configuration.' >&2
    exit 1
}
jq -e '.mount_allowlist == ["ext4"] and
    all(.items[]; .name != "mergerfs") and
    .formatters == [{name:"ext4",supported_targets:["disk","partition"],enabled_targets:[]}]' \
    "$body" >/dev/null

request 401 "$base/mounts?include_mergerfs_info=true"
request 401 -X PATCH "$base/mounts/pool"
request 401 "$base/mounts?include_mergerfs_candidates=true"
api 400 "$base/mounts?include_mergerfs_candidates=1"
error_code invalid_request
api 200 "$base/mounts?include_mergerfs_candidates=true"
jq -e 'all(.items[] | select(.mount_path == "/" or (.fs_type != "ext4" and .fs_type != "xfs")); has("mergerfs_candidate") | not)' "$body" >/dev/null
for invalid in 1 True bogus '' '%GG'; do
    api 400 "$base/mounts?include_mergerfs_info=$invalid"
    error_code invalid_request
done
api 200 "$base/mounts"
jq -e 'all(.items[]; (has("mergerfs_info") or has("mergerfs_info_error")) | not)' "$body" >/dev/null
api 200 "$base/mounts?include_mergerfs_info=false&include_btrfs_info=true&include_xfs_geometry=true"
jq -e 'all(.items[]; (has("mergerfs_info") or has("mergerfs_info_error")) | not)' "$body" >/dev/null
api 200 "$base/mounts?include_mergerfs_info=true&include_btrfs_info=true&include_xfs_geometry=true"
jq -e 'all(.items[] | select(.fs_type != "fuse.mergerfs");
    (has("mergerfs_info") or has("mergerfs_info_error")) | not)' "$body" >/dev/null

pool='"fs_type":"mergerfs","name":"pool"'
block='"fs_type":"ext4","name":"block","device_name":"hivedenz-no-such-block"'
for fields in '' ',"branches":null' ',"branches":[]' ',"branches":[null]' \
    ',"branches":[{"id":"a","mode":null}]' ',"branches":[{"id":"a","mode":0}]' \
    ',"branches":[{"id":"a","mode":"rw"}]' ',"branches":[{"id":[97]}]' \
    ',"branches":[{"id":"a","path":"/tmp"}]' ',"branches":[{"path":"/tmp"}]' \
    ',"branches":[{"id":"a"}],"device_name":null' \
    ',"branches":[{"id":"a"}],"device_name":"sda"' \
    ',"branches":[{"id":"a"}],"subvolume_id":null' \
    ',"branches":[{"id":"a"}],"subvolume_id":5' \
    ',"branches":[{"id":"a"}],"create_policy":null' \
    ',"branches":[{"id":"a"}],"read_only":null' \
    ',"branches":[{"id":"a"}],"persistent":null'; do
    json 400 "{$pool$fields}" "$base/mounts"
    error_code invalid_request
done
for fields in ',"branches":null' ',"branches":[{"id":"a"}]' \
    ',"mounted_branches":[]' ',"create_policy":null' ',"create_policy":"ff"'; do
    json 400 "{$block$fields}" "$base/mounts"
    error_code invalid_request
done
for data in '{}' 'null' '{"branches":null}' '{"create_policy":null}' '{"branches":[]}' \
    '{"branches":[{"id":"a","path":"/tmp"}]}' '{"create_policy":[102,102]}' \
    '{"branches":[{"id":"a"}],"create_policy":"ff"}' \
    '{"branches":null,"create_policy":"ff"}' '{"branches":[{"id":"a"}],"create_policy":null}' \
    '{"create_policy":"ff","persistent":true}' '{"create_policy":"not-allowed"}'; do
    json 400 "$data" -X PATCH "$base/mounts/pool"
    error_code invalid_request
done
api 415 -X PATCH "$base/mounts/pool"
selected='[{"mount_path":"/mnt/missing","mount_ref":"00000000000000000000000000000000:4294967296"}]'
for fields in ',"mounted_branches":null' ',"mounted_branches":[]' \
    ',"mounted_branches":[{"mount_path":"/mnt/data","mount_ref":1}]' \
    ',"mounted_branches":[{"mount_path":"/mnt/data","mount_ref":"1"}]' \
    ',"mounted_branches":[{"mount_path":"/mnt/data:other","mount_ref":"00000000000000000000000000000000:4294967296"}]' \
    ",\"mounted_branches\":$selected,\"branches\":[{\"id\":\"a\"}]"; do
    json 400 "{$pool$fields}" "$base/mounts"
    error_code invalid_request
done
json 422 "{$pool,\"mounted_branches\":$selected,\"persistent\":true}" "$base/mounts"
error_code mergerfs_persistence_unsupported
json 409 "{$pool,\"mounted_branches\":$selected}" "$base/mounts"
error_code mergerfs_branch_changed
json 422 "{$pool,\"branches\":[{\"id\":\"a\"}]}" "$base/mounts"
error_code invalid_mount
json 422 '{"target_id":"00000000000000000000000000000000","fs_type":"mergerfs"}' "$base/format-previews"
jq -e '.error.code == "unsupported_format" and (has("confirmation_token") | not)' "$body" >/dev/null
json 400 '{"confirmation_token":"00000000000000000000000000000000","erase_confirmed":true,"fs_type":"mergerfs"}' \
    "$base/format-jobs"
error_code invalid_request
stop
start '["ext4","mergerfs"]'
jq -e '.mergerfs | .allowed and (.configured | not) and (.helper_available | not) and
    (.fuse_available | type == "boolean")' "$body" >/dev/null
json 503 "{$pool,\"branches\":[{\"id\":\"a\"}]}" "$base/mounts"
error_code mergerfs_unavailable
stop
missing_branches=$(jq -nc --arg path "$work/not-mounted" '[{id:"a",path:$path}]')
start '["ext4","mergerfs"]' "$work/no-such-helper" "$missing_branches" '[]' false
jq -e '.mergerfs | .allowed and .configured and (.helper_available | not) and (.mounted_branches_allowed | not)' "$body" >/dev/null
json 422 "{$pool,\"mounted_branches\":$selected}" "$base/mounts"
error_code invalid_mount
json 503 "{$pool,\"branches\":[{\"id\":\"a\"}]}" "$base/mounts"
error_code mergerfs_unavailable
stop

if [[ $mode == api ]]; then
    echo 'mergerfs REST capabilities, query opt-ins, authorization and request shapes passed.'
    exit
fi

mkdir -p "$work/a" "$work/b" "$work/probe" "$work/etc" "$work/mounts"
mkdir "$work/a/scope"
printf 'a\n' >"$work/a/original"
printf 'b\n' >"$work/b/original"
# Prove the fixture can mount real FUSE in this namespace before testing the daemon.
"$helper" -o category.create=ff "$work/a=RW:$work/b=NC" "$work/probe" \
    >"$work/probe.log" 2>&1 || { cat "$work/probe.log" >&2; skip 'mergerfs cannot mount here.'; }
mountpoint -q "$work/probe" || skip 'the fixture did not create a FUSE mount.'
getfattr --only-values -n user.mergerfs.branches "$work/probe/.mergerfs" >/dev/null ||
    skip 'the fixture does not expose the mergerfs runtime ABI.'
umount "$work/probe"

# Bind the directory because fstab updates use atomic rename.
printf '# mergerfs fixture\n' >"$work/etc/fstab"
mount --bind "$work/etc" /etc
private_etc=true
branch_mount=$(findmnt -rn -T "$work" -o TARGET)
persist=true
if [[ $branch_mount != / ]]; then
    persist=false
    echo "SKIP (boot-stable root branches and fstab writes): $work is on $branch_mount, not /." >&2
fi
branches=$(jq -nc --arg work "$work" --arg mountpoint "$branch_mount" --argjson stable "$persist" \
    '[{id:"a",path:($work+"/a")},{id:"b",path:($work+"/b")}] |
     map(. + (if $stable then {boot_stable:true} else {mountpoint:$mountpoint} end)) +
     [{id:"transient",path:($work+"/mounts/backing"),mountpoint:($work+"/mounts/backing")}]')
start '["ext4","mergerfs"]' "$helper" "$branches"
jq -e '.mergerfs | .allowed and .configured and .helper_available and .fuse_available' \
    "$body" >/dev/null

mount_payload() {
    jq -nc --arg name "$1" --argjson ro "$2" --argjson persist "$3" --argjson branches "$4" \
        '{name:$name,fs_type:"mergerfs",read_only:$ro,persistent:$persist,branches:$branches,create_policy:"ff"}'
}

flags() {
    local options flag
    options=$(findmnt -rn -M "$1" -o OPTIONS)
    for flag in "$2" nodev nosuid noexec; do [[ ,$options, == *,"$flag",* ]]; done
}

readback() {
    local path=$1 first=$2 second=$3 policy=$4 direct_branches direct_policy
    direct_branches=$(getfattr --only-values -n user.mergerfs.branches "$path/.mergerfs")
    direct_policy=$(getfattr --only-values -n user.mergerfs.category.create "$path/.mergerfs")
    [[ $direct_branches == "$work/$first:$work/$second" && $direct_policy == "$policy" ]]
    jq -e --arg branches "$direct_branches" --arg policy "$direct_policy" '
        .mergerfs_info.create_policy == $policy and
        ([.mergerfs_info.branches[] | .path + "=" + .mode +
            (if .min_free_space == null then "" else "," + .min_free_space end)] |
            join(":")) == $branches
    ' "$body" >/dev/null
}

list_pool() {
    api 200 "$base/mounts?include_mergerfs_info=true&include_xfs_geometry=true&include_btrfs_info=true"
    jq -e --arg path "$1" '.items[] | select(.mount_path == $path and .fs_type == "fuse.mergerfs"
        and .mergerfs_info_error == null and .capacity != null)' "$body" >"$work/item.json"
    mv "$work/item.json" "$body"
}

external="$work/mounts/external"
mkdir "$external"
"$helper" -o category.create=ff,fsname=mergerfs-rest-opaque "$work/a=RW,1234567:$work/b=NC" "$external"
api 200 "$base/mounts"
jq -e --arg path "$external" 'any(.items[]; .mount_path == $path and
    .fs_type == "fuse.mergerfs" and (has("mergerfs_info") | not))' "$body" >/dev/null
list_pool "$external"
readback "$external" a=RW,1234567 b=NC ff
jq -e '.device == "mergerfs-rest-opaque"' "$body" >/dev/null
json 409 '{"create_policy":"mfs"}' -X PATCH "$base/mounts/external"
error_code mount_conflict
api 409 -X DELETE "$base/mounts/external"
error_code mount_conflict
scope="$work/mounts/scope"
mkdir "$scope"
mount --bind "$external/scope" "$scope"
api 200 "$base/mounts?include_mergerfs_info=true"
jq -e --arg path "$scope" 'any(.items[]; .mount_path == $path and
    .fs_type == "fuse.mergerfs" and .capacity != null and .mergerfs_info == null and
    (.mergerfs_info_error | type == "string"))' "$body" >/dev/null
umount "$scope"
umount "$external"

json 400 "{$pool,\"branches\":[{\"id\":\"unknown\"}]}" "$base/mounts"
error_code invalid_request
json 400 "{$pool,\"branches\":[{\"id\":\"a\"},{\"id\":\"a\"}]}" "$base/mounts"
error_code invalid_request
# Do not pool the empty directory underneath a missing configured backing mount.
mkdir "$work/mounts/backing"
json 409 "$(mount_payload missing false false '[{"id":"transient"}]')" "$base/mounts"
error_code mount_conflict
rmdir "$work/mounts/backing"
ro="$work/mounts/readonly"
json 201 '{"fs_type":"mergerfs","name":"readonly","branches":[{"id":"a"},{"id":"b","mode":"RO"}],"create_policy":"ff","read_only":true}' \
    "$base/mounts"
jq -e --arg path "$ro" '.name == "readonly" and .mount_path == $path and .read_only and
    (.persistent | not) and (has("device_path") | not)' "$body" >/dev/null
flags "$ro" ro
readback "$ro" a=RW b=RO ff
json 409 '{"create_policy":"mfs"}' -X PATCH "$base/mounts/readonly"
error_code mergerfs_read_only
api 204 -X DELETE "$base/mounts/readonly"

live="$work/mounts/live"
initial='[{"id":"a"},{"id":"b","mode":"NC"}]'
json 201 "$(mount_payload live false "$persist" "$initial")" "$base/mounts"
jq -e --argjson persist "$persist" \
    '.name == "live" and (.read_only | not) and .persistent == $persist and (has("device_path") | not)' \
    "$body" >/dev/null
flags "$live" rw
readback "$live" a=RW b=NC ff
cp /etc/fstab "$work/startup.fstab"
if $persist; then
    grep -Eq 'mergerfs[[:space:]].*[[:space:]]0[[:space:]]+0$' "$work/startup.fstab"
fi
printf 'first\n' >"$live/new-first"
[[ -f $work/a/new-first && ! -e $work/b/new-first ]]
json 200 '{"branches":[{"id":"b"},{"id":"a","mode":"NC"}]}' -X PATCH "$base/mounts/live"
readback "$live" b=RW a=NC ff
printf 'second\n' >"$live/new-second"
[[ -f $work/b/new-second && ! -e $work/a/new-second ]]
json 200 '{"create_policy":"mfs"}' -X PATCH "$base/mounts/live"
readback "$live" b=RW a=NC mfs
list_pool "$live"
readback "$live" b=RW a=NC mfs
cmp "$work/startup.fstab" /etc/fstab
(cd "$live"; api 409 -X DELETE "$base/mounts/live?remove_persistent=true")
cmp "$work/startup.fstab" /etc/fstab
api 204 -X DELETE "$base/mounts/live"
cmp "$work/startup.fstab" /etc/fstab

if $persist; then
    # Restore using the saved source/options, even with no system mount helper.
    read -r saved_source saved_target saved_type saved_options dump pass < <(
        awk -v target="$live" '$2 == target {print; exit}' /etc/fstab
    )
    [[ $saved_target == "$live" && $saved_type == mergerfs && $dump == 0 && $pass == 0 ]]
    startup_options=()
    IFS=, read -ra saved_option_array <<<"$saved_options"
    for option in "${saved_option_array[@]}"; do
        case $option in nofail|x-*) continue ;; esac
        startup_options+=("$option")
    done
    options=$(IFS=,; echo "${startup_options[*]}")
    "$helper" -o "$options" "$saved_source" "$saved_target"
    list_pool "$live"
    readback "$live" a=RW b=NC ff
    json 409 '{"create_policy":"mfs"}' -X PATCH "$base/mounts/live"
    error_code mount_conflict
    umount "$live"
    api 204 -X DELETE "$base/mounts/live?remove_persistent=true"
fi
[[ $(</etc/fstab) == '# mergerfs fixture' ]]
[[ $(<"$work/a/original") == a && $(<"$work/b/original") == b &&
    $(<"$work/a/new-first") == first && $(<"$work/b/new-second") == second ]]

# A different mount at an owned name must not receive control writes or be unmounted.
replaced="$work/mounts/replaced"
json 201 "$(mount_payload replaced false false "$initial")" "$base/mounts"
umount "$replaced"
"$helper" -o category.create=ff "$work/a=RO:$work/b=RW" "$replaced"
json 409 '{"create_policy":"mfs"}' -X PATCH "$base/mounts/replaced"
error_code mount_conflict
api 409 -X DELETE "$base/mounts/replaced"
error_code mount_conflict
list_pool "$replaced"
readback "$replaced" a=RO b=RW ff
umount "$replaced"

if $persist; then
    # An fstab failure after a verified mount must not be reported as a failed mount.
    cp /etc/fstab "$work/pinned.fstab"
    mount --bind "$work/pinned.fstab" /etc/fstab
    pinned_fstab=true
    json 500 "$(mount_payload partial false true "$initial")" "$base/mounts"
    error_code mounted_but_persistence_failed
    list_pool "$work/mounts/partial"
    readback "$work/mounts/partial" a=RW b=NC ff
    umount /etc/fstab
    pinned_fstab=false
    api 204 -X DELETE "$base/mounts/partial?remove_persistent=true"
    [[ $(</etc/fstab) == '# mergerfs fixture' ]]
fi
stop

start '["ext4","mergerfs"]' "$(realpath -e "$(type -P false)")" "$branches"
json 422 "$(mount_payload failed false false "$initial")" "$base/mounts"
error_code invalid_mount
[[ ! -e $work/mounts/failed ]]
stop

if command -v cc >/dev/null; then
    # Deliberately pass a different policy to a real mergerfs mount; launcher
    # success alone must not earn ownership or leave the misconfigured mount.
    cat >"$work/wrong-policy.c" <<'EOF'
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc != 5) return 2;
    char *policy = strstr(argv[2], "category.create=mfs");
    if (!policy) return 2;
    memcpy(policy + sizeof("category.create=") - 1, "lfs", 3);
    return execv(REAL_MERGERFS, argv) == -1;
}
EOF
    cc "-DREAL_MERGERFS=\"$helper\"" "$work/wrong-policy.c" -o "$work/wrong-policy"
    start '["ext4","mergerfs"]' "$work/wrong-policy" "$branches"
    payload=$(mount_payload wrong-policy false false "$initial" | jq -c '.create_policy = "mfs"')
    json 422 "$payload" "$base/mounts"
    error_code invalid_mount
    [[ ! -e $work/mounts/wrong-policy ]]
    stop

    mkfifo "$work/launcher-ready"
    cat >"$work/stalled.c" <<'EOF'
#include <fcntl.h>
#include <unistd.h>
int main(void) {
    int fd = open(READY, O_WRONLY);
    if (fd < 0 || write(fd, "1", 1) != 1) return 2;
    close(fd);
    for (;;) pause();
}
EOF
    cc "-DREADY=\"$work/launcher-ready\"" "$work/stalled.c" -o "$work/stalled-helper"
    start '["ext4","mergerfs"]' "$work/stalled-helper" "$branches"
    curl --noproxy '*' -sS --max-time 10 -o "$work/stalled.json" -w '%{http_code}' \
        -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
        --data "$(mount_payload stalled false false "$initial")" "$base/mounts" \
        >"$work/stalled.status" &
    request_pid=$!
    [[ $(timeout 3 head -c 1 "$work/launcher-ready") == 1 ]]
    api 204 -X DELETE "$base/mounts/unrelated"
    api 409 -X DELETE "$base/mounts/stalled"
    wait "$request_pid"
    [[ $(<"$work/stalled.status") == 503 && ! -e $work/mounts/stalled ]]
    jq -e '.error.code == "mergerfs_unavailable"' "$work/stalled.json" >/dev/null
    stop
else
    echo 'SKIP (readback fault injection): no C compiler.' >&2
fi

if [[ -c /dev/loop-control && -w /dev/loop-control ]] &&
    command -v truncate >/dev/null && command -v mkfs.ext4 >/dev/null &&
    [[ $(< /proc/self/uid_map) =~ ^[[:space:]]*0[[:space:]]+0[[:space:]]+4294967295 ]]; then
    truncate -s 64M "$work/images/backing.img"
    mkfs.ext4 -q "$work/images/backing.img"
    start '["ext4","mergerfs"]' "$helper" "$branches"
    json 201 '{"image":"backing.img","read_only":false}' "$base/loops"
    loop_id=$(jq -er .id "$body")
    device=$(jq -er .device_name "$body")
    json 201 "{\"name\":\"backing\",\"device_name\":\"$device\",\"fs_type\":\"ext4\",\"read_only\":false}" \
        "$base/mounts"
    transient='[{"id":"transient"}]'
    json 422 "$(mount_payload transient false true "$transient")" "$base/mounts"
    error_code mergerfs_persistence_unsupported
    json 201 "$(mount_payload transient false false "$transient")" "$base/mounts"
    api 409 -X DELETE "$base/mounts/backing?remove_persistent=true"
    error_code mergerfs_branch_in_use
    api 409 -X DELETE "$base/loops/$loop_id"
    error_code loop_mounted
    printf 'retained\n' >"$work/mounts/transient/file"
    api 204 -X DELETE "$base/mounts/transient"
    [[ $(<"$work/mounts/backing/file") == retained ]]
    api 204 -X DELETE "$base/mounts/backing"
    api 202 -X DELETE "$base/loops/$loop_id"
    stop
    start '["ext4"]' "$helper"
    json 201 '{"image":"backing.img","read_only":false}' "$base/loops"
    loop_id=$(jq -er .id "$body")
    device=$(jq -er .device_name "$body")
    backing=$(jq -nc --arg device "$device" '{name:"backing",device_name:$device,fs_type:"ext4",read_only:false}')
    json 201 "$backing" "$base/mounts"
    api 200 "$base/mounts?include_mergerfs_candidates=true"
    observed=$(jq -ec --arg path "$work/mounts/backing" '
        .items[] | select(.mount_path == $path) | {mount_path, mount_ref: .mergerfs_candidate.mount_ref}
        | select(.mount_ref != null)' "$body")
    picked=$(jq -nc --argjson branch "$observed" '[ $branch ]')
    json 201 "{$pool,\"mounted_branches\":$picked,\"read_only\":false}" "$base/mounts"
    printf 'picked\n' >"$work/mounts/pool/selected"
    [[ $(<"$work/mounts/backing/selected") == picked ]]
    api 409 -X DELETE "$base/mounts/backing"
    error_code mergerfs_branch_in_use
    api 204 -X DELETE "$base/mounts/pool"
    api 204 -X DELETE "$base/mounts/backing"
    json 201 "$backing" "$base/mounts"
    json 409 "{$pool,\"mounted_branches\":$picked}" "$base/mounts"
    error_code mergerfs_branch_changed
    api 204 -X DELETE "$base/mounts/backing"
    api 202 -X DELETE "$base/loops/$loop_id"
    stop
else
    echo 'SKIP (loop backing): requires initial user namespace, loop control and ext4 tooling.' >&2
fi

if [[ -n ${HIVEDENZ_MERGERFS_TEST_DISK_ID:-} ]]; then
    # Optional disposable ext4 partition with a known parent disk ID for safe
    # preview-only format/GPT checks. This case never formats or edits the disk.
    disk=${HIVEDENZ_MERGERFS_TEST_DISK:?expected a disposable disk kernel name}
    partition=${HIVEDENZ_MERGERFS_TEST_PARTITION:?expected an ext4 partition kernel name}
    [[ $disk =~ ^[A-Za-z0-9_-]+$ && $partition =~ ^[A-Za-z0-9_-]+$ ]]
    disk_ids=$(jq -nc --arg id "$HIVEDENZ_MERGERFS_TEST_DISK_ID" '[$id]')
    start '["ext4","mergerfs"]' "$helper" "$branches" "$disk_ids"
    api 200 "$base/format-targets"
    target_id=$(jq -er --arg name "$partition" \
        '.items[] | select(.device_name == $name and .eligible) | .id' "$body")
    format=$(jq -nc --arg id "$target_id" '{target_id:$id,fs_type:"ext4"}')
    partition_edit=$(jq -nc --arg disk "$disk" --arg partition "$partition" \
        '{operation:"delete",disk_name:$disk,partition_name:$partition}')
    json 200 "$format" "$base/format-previews"
    json 200 "$partition_edit" "$base/partition-previews"
    json 201 "{\"name\":\"backing\",\"device_name\":\"$partition\",\"fs_type\":\"ext4\"}" "$base/mounts"
    json 201 "$(mount_payload transient true false '[{"id":"transient"}]')" "$base/mounts"
    json 409 "$format" "$base/format-previews"
    error_code format_busy
    json 409 "$partition_edit" "$base/partition-previews"
    error_code partition_edit_busy
    api 204 -X DELETE "$base/mounts/transient"
    api 204 -X DELETE "$base/mounts/backing"
    stop
else
    echo 'SKIP (format/GPT backing): supply HIVEDENZ_MERGERFS_TEST_DISK_ID and its disk/partition fixtures.' >&2
fi

echo 'mergerfs REST real-FUSE metadata, ownership, runtime settings and fstab passed.'
