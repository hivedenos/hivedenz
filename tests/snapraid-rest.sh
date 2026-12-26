#!/usr/bin/env bash
set -euo pipefail

mode=${1:-api}
bin=${2:-zig-out/bin/hivedenz}
port=${HIVEDENZ_TEST_PORT:-18985}
[[ $# -le 2 && ( $mode == api || $mode == privileged ) && -x $bin &&
   $port =~ ^[1-9][0-9]{3,4}$ && $port -lt 65533 ]] || {
    echo 'usage: bash tests/snapraid-rest.sh [api|privileged] [path/to/hivedenz]' >&2
    exit 2
}
for tool in jq curl; do command -v "$tool" >/dev/null; done
umask 077
if [[ $mode == privileged ]]; then
    # Only use *new* guest disks. See features.md for sizes, serials and layout.
    [[ ${HIVEDENZ_DISPOSABLE_SNAPRAID_VM:-} == yes && $EUID -eq 0 && -d /run/systemd/system ]] &&
        systemd-detect-virt --vm --quiet || {
        echo 'SKIP: requires explicit opt-in and root in a disposable systemd VM.' >&2
        exit 77
    }
    for tool in busctl snapraidd findmnt lsblk losetup blkid smartctl python3 sha256sum cc mergerfs mkfs.ext4; do
        command -v "$tool" >/dev/null
    done
    work=$(mktemp -d /var/lib/hv-sr.XXXXXXXX)
else
    work=$(mktemp -d "${TMPDIR:-/tmp}/hv-sr.XXXXXXXX")
fi
base=http://127.0.0.1:$port/api/v1/storage
sr=/snapraid
media=$sr/arrays/media
body=$work/body
root=$work/mounts
read -r token </proc/sys/kernel/random/uuid
printf '%s\n' "$token" >"$work/token"
mkdir "$root" "$work/journal" "$work/state"
pid= proxy=
units=() mounts=() launcher=()
manager() { busctl call org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager "$@" >/dev/null; }
stop() {
    if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=; fi
}
cleanup() {
    local status=$? name
    trap - EXIT
    stop
    if [[ -n $proxy ]]; then kill "$proxy" 2>/dev/null || true; wait "$proxy" 2>/dev/null || true; fi
    for name in "${units[@]}"; do
        manager StopUnit ss "$name" fail || status=1
        rm -f -- "/run/systemd/system/$name" || status=1
    done
    if (( ${#units[@]} )); then manager Reload || status=1; fi
    for name in "${mounts[@]}"; do
        if mountpoint -q "$root/$name"; then umount "$root/$name" || status=1; fi
    done
    if (( status )); then
        echo "SnapRAID test failed; private logs in $work" >&2
        if [[ -f $work/server.log ]]; then tail -30 "$work/server.log" >&2; fi
    else
        rm -r --one-file-system -- "$work"
    fi
    exit "$status"
}
trap cleanup EXIT

# Never retry a write, including a request whose response may have been lost.
request() {
    local expected=$1 method=$2 path=$3 status
    shift 3
    status=$(curl --noproxy '*' -sS --max-time 60 -X "$method" -D "$work/headers" -o "$body" -w '%{http_code}' "$@" "$base$path")
    if [[ ,$expected, != *,$status,* ]]; then
        echo "$method $path: expected HTTP $expected, got $status" >&2
        jq -Mc '.error' "$body" >&2 || true
        return 1
    fi
}
api() { request "$1" "$2" "$3" -H "Authorization: Bearer $token" "${@:4}"; }
json() { api "$1" "$2" "$3" -H 'Content-Type: application/json' --data "$4" "${@:5}"; }
check() { jq -e "$@" "$body" >/dev/null; }
value() { jq -er "$1" "$body"; }
location() { awk 'tolower($1)=="location:" {sub(/\r$/, "", $2); print $2}' "$work/headers"; }
start() {
    "${launcher[@]}" "$bin" serve "$work/config.json" >>"$work/server.log" 2>&1 &
    pid=$!
    api 200 GET /drives --retry 4 --retry-connrefused --retry-delay 1
    kill -0 "$pid"
}
config() {
    jq -n --arg w "$work" --argjson port "$port" --argjson options "$1" '
        {port:$port, token_file:($w+"/token"), mount_root:($w+"/mounts"), state_root:($w+"/state"),
         snapraid_root:($w+"/journal"),
         docker:{socket_path:($w+"/docker.sock"),compose_root:($w+"/compose")}} + $options' >"$work/config.json"
}
all_flags='include_snapraid_info=true&include_mergerfs_info=true&include_btrfs_info=true&include_xfs_geometry=true'

if [[ $mode == api ]]; then
    config '{}'
    start
    for route in slots targets arrays arrays/media arrays/media/config arrays/media/tasks arrays/media/settings changes/abcd; do
        request 401 GET "$sr/$route"
    done
    for route in arrays array-previews arrays/media/previews arrays/media/jobs arrays/media/changes changes/abcd/confirm; do
        request 401 POST "$sr/$route"
    done
    for method in PUT PATCH DELETE; do request 401 "$method" "$media"; done
    request 401 PATCH "$media/settings"
    for route in arrays slots targets; do api 200 GET "$sr/$route"; check '.items == []'; done
    request 401 GET "$sr/setup-candidates"
    request 401 POST "$sr/setup-previews"
    request 401 POST "$sr/setup"
    api 200 GET "$sr/setup-candidates"
    check 'all(.items[]; if .status != "eligible" then has("mount_ref") | not else true end)'
    json 409 POST "$sr/setup" '{"id":"missing","targets":[]}'
    check '.error.code=="snapraid_confirmation_invalid"'
    json 404 POST "$sr/setup-previews" '{"id":"missing","targets":[{"id":"d1","mount_path":"/mnt/d1","mount_ref":"test","data":"files"}]}'
    check '.error.code=="snapraid_not_found"'
    api 200 GET /filesystem-types
    check '.snapraid == {configured:false,instances:[]} and all(.items[],.formatters[]; .name != "snapraid")'
    api 404 GET "$media/config"
    for route in drives partitions mounts; do
        api 200 GET "/$route"
        check 'all(.items[]; has("snapraid_info") | not)'
        api 400 GET "/$route?include_snapraid_info=bad"
    done
    api 200 GET "/mounts?$all_flags"
    check 'all(.items[]; .snapraid_info == [] and has("capacity"))'
    stop

    # Stored reservations are loaded even when their disks and daemon slot are offline.
    mkdir -m 700 "$work/journal/target-setup"
    jq -nc --arg path "$root/offline" \
        '{version:1,targets:[{id:"offline",disk_id:"offline-wwid",uuid:"offline-uuid",mountpoint:$path,data:($path+"/files")}]} ' \
        >"$work/journal/target-setup/targets.json"
    config '{}'
    start
    api 200 GET "$sr/targets"
    check '(.items|length)==1 and .items[0].id=="offline" and .items[0].mounted==false'
    stop

    # Read a local external file without host devices, credentials or a listening daemon.
    cat >"$work/media.conf" <<EOF
# private-comment
parity $root/p1/parity
content $root/d1/content
content $root/p1/content
data d1 $root/d1/files/
exclude *.tmp
EOF
    config "$(jq -nc --arg w "$work" '{snapraid_root:($w+"/external-journal"),
        snapraid_slots:[{id:"media",config_path:($w+"/media.conf"),origin:"http://127.0.0.1:1"}],
        snapraid_targets:[{id:"d1",disk_id:"test1",uuid:"uuid-1",mountpoint:($w+"/mounts/d1"),data:($w+"/mounts/d1/files"),content:($w+"/mounts/d1/content")},
                          {id:"p1",disk_id:"test2",uuid:"uuid-2",mountpoint:($w+"/mounts/p1"),parity:($w+"/mounts/p1/parity"),content:($w+"/mounts/p1/content")}]}')"
    start
    api 200 GET "$sr/arrays"
    check '.items[0] | .id=="media" and .reachable==false and .stale and .permitted_operations==[]'
    api 200 GET "$sr/slots"
    check '.items[0] | .configured and .managed==false and .allow_management==false and (has("origin") | not)'
    json 403 POST "$sr/setup-previews" '{"id":"media","targets":[{"id":"d1","mount_path":"/mnt/d1","mount_ref":"test","data":"files"}]}'
    json 400 POST "$sr/setup-previews" '{"id":"media","targets":[],"credentials_file":"/etc/passwd"}'
    api 200 GET "$sr/targets"
    check '(.items|length)==2 and all(.items[]; .mounted==false and .available_bytes==null)'
    api 200 GET "$media/config"
    check '.managed==false and .definition.data==[{name:"d1",target_id:"d1"}] and .definition.rules[0].exclude=="*.tmp"'
    if grep -Fq 'private-comment' "$body"; then exit 1; fi
    [[ $(value .revision) == "$(sha256sum "$work/media.conf" | cut -d' ' -f1)" ]]
    api 400 GET "$media?limit_diffs=101"
    api 400 GET "$media/tasks?limit_history=-1"
    json 400 POST "$sr/array-previews" '{"id":"media","action":"adopt","config_path":"/etc/passwd"}'
    json 400 POST "$media/jobs" '{"operation":"diff","args":["--force-empty"]}'
    json 400 POST "$media/previews" '{"operation":"settings","settings":{"hook_script":"/bad"}}'
    json 403 POST "$sr/array-previews" '{"action":"adopt","id":"media"}'
    json 403 POST "$media/jobs" '{"operation":"diff"}'
    api 503 GET "$media/tasks"
    check '.error.code=="snapraid_unreachable"'
    echo 'future_private_do_not_publish = secret' >>"$work/media.conf"
    api 200 GET "$media/config"
    check '.compatible==false and .definition.unknown_directives==1 and (tostring|contains("secret")|not)'
    echo "data d1 $root/d1/files" >>"$work/media.conf"
    api 200 GET "$media/config"
    check '.compatible==false and .definition==null'
    echo 'SnapRAID authentication, disabled integration, opt-ins and offline external inspection passed.'
    exit
fi

# Fixture identity is independent of /dev assignment. Refuse occupied or reused disks.
fixture_disk() {
    local file disk= name serial
    for file in /sys/block/vd*/serial /sys/block/nvme*n1/device/serial; do
        [[ -r $file ]] || continue
        read -r serial <<<"$(<"$file")"
        [[ $serial == "hv-sr-$1" ]] || continue
        name=${file#/sys/block/}; name=${name%%/*}
        [[ -z $disk && $name =~ ^(vd[a-z]+|nvme[0-9]+n1)$ && -b /dev/$name ]] || return 1
        disk=$name
    done
    [[ -n $disk && $(<"/sys/block/$disk/size") == "$2" ]] || return 1
    if lsblk -nr -o MOUNTPOINTS "/dev/$disk" | grep -q '[^[:space:]]'; then return 1; fi
    printf '%s\n' "$disk"
}
declare -A disk part
targets='[]'
fixtures=(d1 d2 spare empty retire aux p1 p2 mirror)
for name in "${fixtures[@]}"; do
    role=data sectors=262144
    case $name in p1|p2|mirror) role=parity sectors=524288;; esac
    disk[$name]=$(fixture_disk "$name" "$sectors")
    [[ ${disk[$name]} == nvme* ]]
    part[$name]=${disk[$name]}p1
    device=/dev/${part[$name]}
    [[ -b $device && $(blkid -p -s TYPE -o value "$device") == ext4 ]]
    uuid=$(blkid -p -s UUID -o value "$device")
    wwid=$(<"/sys/block/${disk[$name]}/wwid")
    targets=$(jq -nc --argjson old "$targets" --arg n "$name" --arg disk "$wwid" --arg u "$uuid" --arg m "$root/$name" --arg role "$role" '
        $old + [{id:$n,disk_id:$disk,uuid:$u,mountpoint:$m,content:($m+"/content"),
                 ($role):($m + (if $role=="data" then "/files" else "/parity" end))}]')
done
scratch=$(fixture_disk scratch 196608)
[[ $scratch == vd* ]]
[[ $(lsblk -nr -o NAME "/dev/$scratch") == "$scratch" ]]
if blkid -p "/dev/$scratch"; then echo 'Scratch must be blank.' >&2; exit 1; else [[ $? == 2 ]]; fi
scratch_hash=$(sha256sum "/dev/$scratch")
cmp -n $((96*1024*1024)) "/dev/$scratch" /dev/zero

# Give systemd two separate instances. The data plane runs only through snapraidd.
# Neither the forced command failures nor the HTTP proxy can affect other services.
slots='[]'
for name in media other; do
    if [[ $name == media ]]; then upstream=$((port+1)); origin=$((port+3)); else upstream=$((port+2)); origin=$upstream; fi
    unit=snapraidd-hv-${work##*.}-$name.service
    unit_path=/run/systemd/system/$unit
    [[ ! -e $unit_path && ! -L $unit_path ]]
    mkdir "$work/$name.logs"
    read -r password </proc/sys/kernel/random/uuid
    printf 'fixture:%s\n' "$password" >"$work/$name.auth"
    cat >"$work/$name.daemon" <<EOF
sys_log_directory = $work/$name.logs
net_enabled = 1
net_port = 127.0.0.1:$upstream
net_web_root =
maintenance_schedule =
probe_interval_minutes = 0
sync_threshold_deletes = 5
sync_threshold_updates = 5
scrub_percentage = 0
scrub_older_than = 0
EOF
    snapraidd -g "fixture:$password" | grep '^net_auth_credential =' >>"$work/$name.daemon"
    cat >"$unit_path" <<EOF
[Unit]
ConditionPathExists=$work/$name.conf
ConditionPathExists=!$work/$name.block-start
[Service]
Type=exec
ExecStart=$(command -v snapraidd) -f -i $name -c $work/$name.daemon -C $work/$name.conf -p $work/$name.pid
EOF
    units+=("$unit")
    slots=$(jq -nc --argjson old "$slots" --arg n "$name" --arg w "$work" --arg unit "$unit" --arg origin "http://127.0.0.1:$origin" '
       $old + [{id:$n,config_path:($w+"/"+$n+".conf"),origin:$origin,unit:$unit,credentials_file:($w+"/"+$n+".auth"),
                allow_management:true,allow_jobs:true,allow_settings:true,allow_recovery:true}]')
done
manager Reload
helper=$(realpath "$(command -v mergerfs)")
mkdir "$work/images"
config "$(jq -nc --argjson slots "$slots" --argjson targets "$targets" --arg w "$work" --arg helper "$helper" \
    '{snapraid_slots:$slots,snapraid_targets:$targets,loop_image_root:($w+"/images"),
    allowed_filesystems:["ext4","mergerfs"],mergerfs_executable:$helper,
    mergerfs_branches:[{id:"files",path:($w+"/mounts/d1/files"),mountpoint:($w+"/mounts/d1")},
                       {id:"metadata",path:($w+"/mounts/p1"),mountpoint:($w+"/mounts/p1")}],
    enable_ext4_format:true,format_disk_ids:[$targets[0].disk_id,"hv-sr-scratch"],
    enable_partition_edits:true,partition_disk_ids:[$targets[0].disk_id,"hv-sr-scratch"]}')"

# Register the disposable data/parity pair before using the hand-provisioned scenario below.
cp "$work/config.json" "$work/config-with-targets.json"
jq --arg root "$work/setup-journal" '.snapraid_root=$root | .snapraid_targets=[]' \
    "$work/config-with-targets.json" >"$work/config.json"
start
setup_mount() {
    json 201 POST /mounts "$(jq -nc --arg name "$1" --arg device "${part[$1]}" \
        '{name:$name,device_name:$device,fs_type:"ext4",read_only:false}')"
}
for mount_name in d1 p1; do
    setup_mount "$mount_name"
    mounts+=("$mount_name")
done
mkdir "$root/d1/files"
setup_request() {
    api 200 GET "$sr/setup-candidates"
    jq -ce --arg root "$root" '
        .items | map(select(.status=="eligible")) as $mounts |
        {id:"media",targets:[
            ($mounts[] | select(.mount_path==$root+"/d1") | {mount_path,mount_ref,id:"d1",data:"files",content:"content"}),
            ($mounts[] | select(.mount_path==$root+"/p1") | {mount_path,mount_ref,id:"p1",parity:{level:1,path:"parity"},content:"content"})
        ]} | select(.targets|length==2)' "$body"
}
setup_body=$(setup_request)
json 200 POST "$sr/setup-previews" "$setup_body"
stale_token=$(value .confirmation_token)
api 204 DELETE /mounts/p1
setup_mount p1
json 409 POST "$sr/setup" "$setup_body" -H "X-Confirmation-Token: $stale_token"
check '.error.code=="snapraid_target_mismatch"'
setup_body=$(setup_request)
json 200 POST "$sr/setup-previews" "$setup_body"
check --arg root "$root" '.targets[0].data==$root+"/d1/files" and .targets[1].parity==$root+"/p1/parity" and .definition.content==["d1","p1"]'
setup_token=$(value .confirmation_token)
api 200 GET "$sr/targets"
check '.items==[]'
json 200 POST "$sr/setup" "$setup_body" -H "X-Confirmation-Token: $setup_token"
check '.definition.data==[{name:"d1",target_id:"d1"}]'
api 404 GET "$media/config"
api 409 DELETE /mounts/d1
check '.error.code=="snapraid_protected"'
stop
start
api 200 GET "$sr/targets"
check '(.items|length)==2 and all(.items[]; .mounted and .arrays==[])'
stop
rmdir "$root/d1/files"
for mount_name in d1 p1; do umount "$root/$mount_name"; rmdir "$root/$mount_name"; done
mounts=()
mv "$work/config-with-targets.json" "$work/config.json"

# Forward only to the fixture's real media daemon. Failures are injected *after* its response.
: >"$work/fault"
python3 - "$work" "$port" >"$work/proxy.log" 2>&1 <<'PY' &
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json, sys, time
root, port = Path(sys.argv[1]), int(sys.argv[2])
class Proxy(BaseHTTPRequestHandler):
    def forward(self):
        fault = (root/'fault').read_text().strip()
        auth = self.headers.get('Authorization', '')
        if not auth.startswith('Basic ') or not self.path.startswith('/snapraid/'):
            self.send_error(403)
            return
        payload = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        conn = HTTPConnection('127.0.0.1', port+1, timeout=5)
        try:
            conn.request(self.command, self.path, payload, {'Authorization':auth,'Content-Type':'application/json'})
            response = conn.getresponse()
            data = response.read()
        except OSError:
            self.send_error(503)
            return
        finally:
            conn.close()
        if self.command == 'POST':
            with (root/'posts').open('a') as log:
                print(json.dumps([self.path, response.status, json.loads(payload)]), file=log)
            if fault == 'lost':
                return
            if fault == 'interrupt' and self.path == '/snapraid/v1/schedule' and response.status == 202:
                (root/'interrupt').touch()
        if self.path.startswith('/snapraid/v1/array') and response.status == 200:
            if fault == 'version': data = json.dumps(dict(json.loads(data),daemon_version='1.0')).encode()
            if fault == 'binding': data = json.dumps(dict(json.loads(data),engine_conf='/wrong')).encode()
            if fault == 'malformed': data = data[:1]
            if fault == 'oversized': data += b' ' * (2**21)
            if fault == 'timeout': time.sleep(4)
        self.send_response(response.status)
        if delay := response.getheader('Retry-After'):
            self.send_header('Retry-After', delay)
        self.send_header('Content-Type','application/json')
        self.send_header('Content-Length',str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    do_GET = do_POST = do_PATCH = forward
with ThreadingHTTPServer(('127.0.0.1',port+3),Proxy) as server:
    server.serve_forever()
PY
proxy=$!

# Fail just the next config staging fsync or rename; never inject into systemd or snapraidd.
cc -x c -fPIC -shared -o "$work/io.so" - -ldl <<'C'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <linux/filter.h>
#include <linux/seccomp.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <stddef.h>
// Install after the ELF loader has started Hivedenz. Landlock would also
// prevent mount(2) and the cross-process systemd namespace checks.
__attribute__((constructor)) static void restrict_exec(void) {
    if (!getenv("HV_NO_EXEC")) return;
    struct sock_filter rules[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, offsetof(struct seccomp_data, nr)),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_execve, 1, 0),
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_execveat, 0, 1),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_KILL_PROCESS),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
    struct sock_fprog prog = {sizeof rules / sizeof *rules, rules};
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) ||
        prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog)) _exit(87);
}
static int fail(const char *op) {
    char path[512];
    snprintf(path, sizeof path, "%s/%s", getenv("HV_TEST_ROOT"), op);
    if (unlink(path)) return 0;
    errno = EIO;
    return 1;
}
int fsync(int fd) {
    char link[64], path[512], prefix[512];
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    snprintf(prefix, sizeof prefix, "%s/.hivedenz.", getenv("HV_TEST_ROOT"));
    ssize_t n = readlink(link, path, sizeof path);
    if (n >= (ssize_t)strlen(prefix) && !memcmp(path, prefix, strlen(prefix)) && fail("fsync")) return -1;
    return ((int (*)(int))dlsym(RTLD_NEXT,"fsync"))(fd);
}
int renameat2(int a,const char *src,int b,const char *dest,unsigned flags) {
    if (!strcmp(dest,"media.conf") && fail("rename")) return -1;
    if (!strcmp(dest,"media.json") && fail("interrupt")) {
        // Crash before recording completion, after the upstream submission.
        _exit(86);
    }
    return ((int (*)(int,const char*,int,const char*,unsigned))dlsym(RTLD_NEXT,"renameat2"))(a,src,b,dest,flags);
}
C
launcher=(env "LD_PRELOAD=$work/io.so" "HV_TEST_ROOT=$work")
start
kill -0 "$proxy"

partition_request() { jq -nc --arg disk "$1" '{operation:"create",disk_name:$disk,start_bytes:1048576,size_bytes:33554432}'; }
format_request() { jq -nc --arg id "$1" '{target_id:$id,fs_type:"ext4"}'; }
# Prove unrelated blank storage is eligible, then introduce an unresolved external config.
api 200 GET /format-targets
protected=$(value '.items[]|select(.serial=="hv-sr-d1" and .kind=="partition" and .eligible==false and .reason=="protected_device")|.id')
free=$(value '.items[]|select(.disk_id=="hv-sr-scratch" and .eligible)|.id')
json 422 POST /format-previews "$(format_request "$protected")"
json 422 POST /partition-previews "$(partition_request "${disk[d1]}")"
json 200 POST /format-previews "$(format_request "$free")"
check --arg disk "$scratch" '.target.device_name==$disk and .target.disk_id=="hv-sr-scratch"'
fmt_token=$(value .confirmation_token)
json 200 POST /partition-previews "$(partition_request "$scratch")"
check --arg disk "$scratch" '.target.disk_name==$disk and .target.disk_id=="hv-sr-scratch"'
part_token=$(value .confirmation_token)
printf 'data foreign /unregistered\n' >"$work/media.conf"
json 409,422 POST /format-jobs "{\"confirmation_token\":\"$fmt_token\",\"erase_confirmed\":true}"
api 409,422 POST /partitions -H "X-Confirmation-Token: $part_token"
[[ $(sha256sum "/dev/$scratch") == "$scratch_hash" ]]
rm "$work/media.conf"
json 200 POST /partition-previews "$(partition_request "$scratch")"
check --arg disk "$scratch" '.target.disk_name==$disk and .target.disk_id=="hv-sr-scratch" and .target.partition_number==1'
api 201 POST /partitions -H "X-Confirmation-Token: $(value .confirmation_token)"
api 200 GET /format-targets
free=$(jq -er --arg name "${scratch}1" '.items[]|select(.device_name==$name and .disk_id=="hv-sr-scratch" and .eligible)|.id' "$body")
json 200 POST /format-previews "$(format_request "$free")"
check --arg name "${scratch}1" '.target.device_name==$name and .target.disk_id=="hv-sr-scratch"'
json 202 POST /format-jobs "{\"confirmation_token\":\"$(value .confirmation_token)\",\"erase_confirmed\":true}"
format_job=$(value .id)
for attempt in {1..120}; do
    api 200 GET "/format-jobs/$format_job"
    if check '.state=="succeeded"'; then break; fi
    check '.state=="queued" or .state=="running"'
    sleep 0.25
done
check '.state=="succeeded"'
[[ $(blkid -p -s TYPE -o value "/dev/${scratch}1") == ext4 ]]
json 200 POST /partition-previews "{\"operation\":\"delete\",\"disk_name\":\"$scratch\",\"partition_name\":\"${scratch}1\"}"
api 204 DELETE "/partitions/${scratch}1" -H "X-Confirmation-Token: $(value .confirmation_token)"

# An out-of-band loop mount on a reserved path must not be detached or accepted as a member.
truncate -s 32M "$work/images/test.img"
mkfs.ext4 -q "$work/images/test.img"
json 201 POST /loops '{"image":"test.img","read_only":true}'
loop_id=$(value .id)
loop_dev=$(value .device_path)
[[ $loop_dev =~ ^/dev/loop[0-9]+$ ]]
api 200 GET /loops
check --arg id "$loop_id" 'any(.items[]; .id==$id)'
mkdir "$root/d1"
mounts+=(d1)
mount -o ro "$loop_dev" "$root/d1"
api 200 GET "$sr/setup-candidates"
check --arg path "$root/d1" 'any(.items[]; .mount_path==$path and .status=="loop_backed" and (has("mount_ref")|not))'
api 409 DELETE "/loops/$loop_id"
api 200 GET "$sr/targets"
check 'any(.items[]; .id=="d1" and .mounted==false)'
umount "$root/d1"
rmdir "$root/d1"
api 202 DELETE "/loops/$loop_id"

mount_target() {
    json 201 POST /mounts "$(jq -nc --arg n "$1" --arg dev "${part[$1]}" '{name:$n,device_name:$dev,fs_type:"ext4",read_only:false}')"
    mounts+=("$1")
    # The kernel can report the daemon's pinned /proc/.../fd source.
    [[ $(findmnt -rn -o MAJ:MIN -M "$root/$1") == "$(cat "/sys/class/block/${part[$1]}/dev")" ]]
    [[ -z $(find "$root/$1" -mindepth 1 -maxdepth 1 ! -name lost+found -print -quit) ]]
    mkdir "$root/$1/files"
}
for name in "${fixtures[@]}"; do mount_target "$name"; done
api 409 DELETE '/mounts/d1?remove_persistent=true'
check '.error.code=="snapraid_protected"'
api 200 GET "$sr/targets"
check 'all(.items[]; .mounted and .available_bytes>0)'
printf 'recover these bytes\n' >"$root/d1/files/sample"
printf 'surviving file\n' >"$root/d1/files/keep"
sha256sum "$root/d1/files/sample" >"$work/original.sha256"
cat >"$work/other.conf" <<EOF
# keep these exact bytes
parity $root/mirror/parity
content $root/aux/content
content $root/mirror/content
data external $root/aux/files/
EOF
chmod 640 "$work/other.conf"
cp -p "$work/other.conf" "$work/original.conf"
manager StartUnit ss "${units[1]}" fail
other=$sr/arrays/other

# Poll the actual workload, not just the command acknowledgement.
idle() {
    local url=$1 deadline=$((SECONDS+60))
    while (( SECONDS < deadline )); do
        api 200,503,502 GET "$url/tasks?limit_history=32&limit_messages=4"
        if check '.tasks.active==[] and .tasks.pending==[]'; then return; fi
        sleep 0.2
    done
    echo "No idle task snapshot for $url" >&2
    return 1
}
preview() {
    proposal=$1
    json 200 POST "$sr/array-previews" "$proposal"
    confirmation=$(value .token)
    revision=$(value .revision)
    condition="If-Match: \"$revision\""
    if [[ $revision == absent ]]; then condition='If-None-Match: *'; fi
}
apply() {
    json "$1" "$2" "$3" "$proposal" -H "X-Confirmation-Token: $confirmation" -H "$condition"
    if [[ $1 == 202 ]]; then
        change=$(value .change_id)
        [[ $(location) == "/api/v1/storage/snapraid/changes/$change" ]]
    fi
}
# Exercise durable stage boundaries without replaying the POST on restart.
declare -A restarted=()
advance() {
    local url=$1 expected=$2
    if [[ -z ${restarted[$expected]:-} ]]; then
        stop
        start
        restarted[$expected]=yes
    fi
    idle "$url"
    api 200 GET "$sr/changes/$change"
    check --arg expected "$expected" '.stage==$expected'
    local action=confirm
    if [[ $expected == needs_acceptance ]]; then action=finish_recovery; fi
    preview "$(jq -nc --arg id "${url##*/}" --arg change "$change" --arg action "$action" \
        '{id:$id,action:$action,change_id:$change,writers_quiescent:true}')"
    if [[ $action == finish_recovery ]]; then
        apply 202 POST "$url/changes"
    else
        apply 202 POST "$sr/changes/$change/confirm"
        if [[ $expected == needs_mount ]]; then
            check '.stage=="needs_fix"'
        elif [[ $expected != verifying ]]; then
            check '.stage=="verifying"'
            advance "$url" verifying
        fi
    fi
}
expect_stage() {
    idle "$1"
    api 200 GET "$sr/changes/$change"
    check --arg stage "$2" '.stage==$stage'
}
idle "$other"
api 200 GET "$other/config"
check '.managed==false and .stage=="external"'
preview '{"action":"adopt","id":"other"}'
printf '# concurrent edit\n' >>"$work/other.conf"
apply 412 POST "$other/changes"
grep -qx '# concurrent edit' "$work/other.conf"
cp -p "$work/original.conf" "$work/other.conf"
preview '{"action":"adopt","id":"other"}'
apply 202 POST "$other/changes"
check '.managed'
cmp "$work/original.conf" "$work/other.conf"
[[ $(stat -c %a "$work/other.conf") == 640 ]]
echo 'independent fixture' >"$root/aux/files/external"
preview '{"action":"edit","id":"other","patch":{"rules":[{"exclude":"*.tmp"}]}}'
apply 202 PATCH "$other"
grep -qx '# keep these exact bytes' "$work/other.conf"
[[ $(stat -c %a "$work/other.conf") == 640 ]]
advance "$other" needs_diff
advance "$other" needs_sync
expect_stage "$other" active
cp -p "$work/other.conf" "$work/released.conf"
preview '{"action":"release","id":"other"}'
apply 202 POST "$other/changes"
check '.managed==false'
cmp "$work/released.conf" "$work/other.conf"

create='{"id":"media","action":"create","definition":{"data":[{"name":"d1","target_id":"d1"}],"parity":[{"level":1,"targets":["p1"]}],"content":["d1","p1"]}}'
preview "$create"
[[ ! -e $work/media.conf && ! -e $root/p1/parity ]]
ln -s "$work/other.conf" "$work/media.conf"
apply 409 POST "$sr/arrays"
[[ -L $work/media.conf ]]
cmp "$work/released.conf" "$work/other.conf"
rm "$work/media.conf"
for failure in fsync rename; do
    preview "$create"
    touch "$work/$failure"
    apply 500 POST "$sr/arrays"
    [[ ! -e $work/$failure && ! -e $work/media.conf && ! -e $root/p1/parity ]]
done
preview "$create"
touch "$work/media.block-start"
apply 503 POST "$sr/arrays"
[[ ! -e $work/media.conf && ! -e $root/p1/parity ]]
rm "$work/media.block-start"
preview "$create"
apply 202 POST "$sr/arrays"
check '.stage=="needs_sync"'
[[ ! -e $root/p1/parity && ! -e $root/d1/content ]]
apply 409 POST "$sr/arrays"
stop
start
advance "$media" needs_sync
expect_stage "$media" active
[[ -s $root/p1/parity && -s $root/d1/content && -s $root/p1/content ]]
api 200 GET "$media?limit_diffs=1&limit_fixes=0"
check '.differences_cached and (.array.daemon_version=="2.2" or .array.daemon_version=="2.3") and (.array|has("engine_conf")|not) and .disks.data_disks[0].name=="d1"'
for route in drives partitions; do
    api 200 GET "/$route?include_snapraid_info=true"
    check 'any(.items[].snapraid_info[]; .array_id=="media" and .logical_name=="d1" and .role=="data")'
done
mounts=(pool "${mounts[@]}")
json 201 POST /mounts '{"name":"pool","fs_type":"mergerfs","branches":[{"id":"files"}],"create_policy":"ff","read_only":false}'
json 409 PATCH /mounts/pool '{"branches":[{"id":"metadata"}]}'
check '.error.code=="snapraid_protected"'
api 200 GET "/mounts?$all_flags"
check --arg mount "$root/p1" 'any(.items[]; .mount_path==$mount and .fs_type=="ext4" and .capacity.total_bytes>0 and any(.snapraid_info[]; .role=="parity"))'
check --arg mount "$root/pool" 'any(.items[]; .mount_path==$mount and .fs_type=="fuse.mergerfs" and
    any(.snapraid_info[]; .role=="data" and .target_id=="d1" and .relationship=="branch"))'
api 204 DELETE /mounts/pool
stop
launcher+=(HV_NO_EXEC=1)
start

# Version/schema/binding faults affect media only. Preserve the active file throughout.
sha256sum "$work/media.conf" >"$work/config.sha256"
for fault in version binding malformed oversized; do
    echo "$fault" >"$work/fault"
    api 502 GET "$media"
    check '.error.code=="snapraid_incompatible"'
    api 200 GET "$sr/arrays"
    check 'any(.items[]; .id=="other" and .compatible) and any(.items[]; .id=="media" and .stale and (.compatible|not))'
done
echo timeout >"$work/fault"
api 504 GET "$media"
: >"$work/fault"
cp "$work/media.auth" "$work/saved.auth"
echo 'fixture:wrong' >"$work/media.auth"
api 502 GET "$media/settings"
check '.error.code=="snapraid_auth"'
mv "$work/saved.auth" "$work/media.auth"
sha256sum -c "$work/config.sha256"

job_preview() {
    json 200 POST "$media/previews" "$1"
    job_header="X-Confirmation-Token: $(value .confirmation_token)"
}
settings() {
    job_preview "{\"operation\":\"settings\",\"settings\":$1}"
    json 200 PATCH "$media/settings" "$1" -H "$job_header"
    check --argjson update "$1" '.settings | contains($update) and (has("hook_script")|not)'
}
job() {
    job_preview "$1"
    json 202 POST "$media/jobs" "$1" -H "$job_header"
    [[ $(location) == "/api/v1/storage$media/tasks" && $(value .tasks_url) == "$(location)" ]]
    idle "$media"
}
settings '{"sync_threshold_deletes":1}'
json 409 PATCH "$media/settings" '{"sync_threshold_deletes":1}' -H "$job_header"
json 400 POST "$media/previews" '{"operation":"settings","settings":{"sync_threshold_deletes":0}}'
json 400 POST "$media/previews" '{"operation":"undelete","writers_quiescent":true}'
json 400 POST "$media/previews" '{"operation":"undelete","writers_quiescent":true,"filter_disks":["*"]}'
json 422 POST "$media/jobs" '{"operation":"fix"}'
json 409 POST "$media/jobs" '{"operation":"maintenance"}'

# Simulate another authorized daemon client. Its task must invalidate our preview
# whether still queued, active or already complete by the time of confirmation.
direct() {
    curl --noproxy '*' -fsS --max-time 10 -u "$(<"$work/media.auth")" -X "$1" \
        -H 'Content-Type: application/json' --data "$3" "http://127.0.0.1:$((port+1))/snapraid/$2" |
        jq -e '.success==true' >/dev/null
}
job_preview '{"operation":"scrub"}'
direct POST v1/schedule '{"tasks":[{"command":"diff"}]}'
json 409 POST "$media/jobs" '{"operation":"scrub"}' -H "$job_header"
idle "$media"
check 'any(.tasks.history[]; .command=="diff" and .number>0 and (.messages | length)<=4 and (has("log_file")|not))'
job '{"operation":"sync"}'
check 'any(.tasks.history[]; .command=="sync" and .status=="terminated" and .exit_code==0)'

# A submission whose acknowledgement disappeared must never be dispatched twice.
echo lost >"$work/fault"
before=$(wc -l <"$work/posts")
json 502 POST "$media/jobs" '{"operation":"diff"}'
check '.error.code=="snapraid_outcome_unknown"'
: >"$work/fault"
idle "$media"
[[ $(wc -l <"$work/posts") == $((before+1)) ]]
check 'any(.tasks.history[]; .command=="diff" and .status=="terminated")'

# Abort at a one-file deletion threshold, then restore and compare actual bytes.
sha256sum "$root/p1/parity" >"$work/baseline.sha256"
mv "$root/d1/files/sample" "$work/missing"
json 202 POST "$media/jobs" '{"operation":"diff"}'
idle "$media"
json 409 POST "$media/previews" '{"operation":"sync"}'
job '{"operation":"maintenance"}'
check 'any(.tasks.history[]; .command=="sync" and .high_command=="maintenance" and (.status=="canceled" or .exit_code!=0))'
sha256sum -c "$work/baseline.sha256"
job '{"operation":"undelete","writers_quiescent":true,"filter_disks":["d1"],"filters":["sample"]}'
sha256sum -c "$work/original.sha256"
json 409 POST "$media/jobs" '{"operation":"maintenance"}' -H "$job_header"
api 200 GET "$media/config"
change=$(value .change_id)
advance "$media" needs_check
advance "$media" needs_acceptance
expect_stage "$media" active
settings '{"sync_threshold_deletes":5}'
schedule=$(date -d '+5 hours' +%H:%M)
settings "{\"maintenance_schedule\":\"$schedule\"}"

# Grow the array, migrate metadata in two commits, and retire only the highest parity.
edit() {
    local def field=definition
    api 200 GET "$media/config"
    if [[ $1 == PATCH ]]; then field=patch; fi
    def=$(jq -c ".definition | del(.unknown_directives) | $2" "$body")
    preview "{\"action\":\"edit\",\"id\":\"media\",\"$field\":$def}"
    apply 202 "$1" "$media"
    advance "$media" needs_diff
    advance "$media" needs_sync
    expect_stage "$media" active
}
# Rollback must target a real private revision and must not imply parity rollback.
api 200 GET "$media/config"
saved=$(value .revision)
edit PATCH '{rules:[{exclude:"*.scratch"}]}'
api 200 GET "$media/settings"
check --arg schedule "$schedule" '.settings.maintenance_schedule==$schedule'
settings '{"maintenance_schedule":""}'
preview "{\"action\":\"rollback\",\"id\":\"media\",\"revision\":\"$saved\"}"
apply 202 POST "$media/changes"
advance "$media" needs_check
advance "$media" needs_sync
expect_stage "$media" active
api 200 GET "$media/config"
check --arg saved "$saved" '.revision==$saved'
edit PUT '.rules=[{exclude:"*.tmp"}] | .data+=[{name:"d2",target_id:"d2"}] | .content+=["d2"]'
[[ -s $root/d2/content ]]
edit PATCH '{parity:(.parity+[{level:2,targets:["p2"]}]),content:["d2","p1","p2"]}'
[[ -s $root/p2/parity && -s $root/p2/content ]]
sha256sum "$root/p2/parity" >"$work/retired.sha256"
preview '{"action":"retire","id":"media","member":"2-parity","writers_quiescent":true}'
apply 202 POST "$media/changes"
advance "$media" needs_diff
advance "$media" needs_sync
expect_stage "$media" active
sha256sum -c "$work/retired.sha256"

# The real 2.2 daemon refuses even diff/fix after a recorded UUID changes.
# Reject both remaps before activation, without touching either destination.
cp -a "$root/d1/files/." "$root/spare/files/"
sha256sum "$work/media.conf" "$root/p1/parity" >"$work/remap.sha256"
before=$(wc -l <"$work/posts")
json 422 POST "$sr/array-previews" '{"action":"replace","id":"media","member":"d1","target_id":"spare","writers_quiescent":true}'
check '.error.code=="snapraid_uuid_change_unsupported"'
json 422 POST "$sr/array-previews" '{"action":"recover","id":"media","member":"d1","target_id":"empty","writers_quiescent":true}'
check '.error.code=="snapraid_uuid_change_unsupported"'
[[ $(wc -l <"$work/posts") == "$before" && ! -e $root/empty/files/sample ]]
sha256sum -c "$work/remap.sha256"
sha256sum -c "$work/original.sha256"
cmp "$work/missing" "$root/spare/files/sample"

# Relocate the replica, then retire the verified empty member in place.
edit PATCH '{content:(.content+["retire"])}'
[[ -s $root/retire/content ]]
edit PATCH '{content:["retire","p1"]}'
preview '{"action":"retire","id":"media","member":"d2","target_id":"d2","writers_quiescent":true}'
apply 202 POST "$media/changes"
advance "$media" needs_diff
advance "$media" needs_sync
expect_stage "$media" active
api 200 GET "$media/config"
check '.definition.data==[{name:"d1",target_id:"d1"}]'

# Decommission, restart the API, verify offline guards and restore without erasing any data.
sha256sum "$root/d1/files/sample" "$root/p1/parity" "$root/retire/content" "$root/p1/content" >"$work/retained.sha256"
preview '{"action":"delete","id":"media"}'
apply 202 DELETE "$media"
[[ ! -e $work/media.conf ]]
sha256sum -c "$work/retained.sha256"
stop
start
api 200 GET "$sr/changes/$change"
check '.stage=="archived"'
api 200 GET /format-targets
check 'any(.items[]; .serial=="hv-sr-d1" and .eligible==false and .reason=="protected_device")'
preview '{"action":"restore","id":"media"}'
apply 202 POST "$media/changes"
idle "$media"
sha256sum -c "$work/retained.sha256"
api 200 GET "$media/config"
check '.managed and any(.definition.data[]; .name=="d1" and .target_id=="d1")'
# Do not overwrite an administrator's later schedule. Reconcile before resuming.
future=$(date -d '+6 hours' +%H:%M)
direct PATCH v2/config "{\"maintenance_schedule\":\"$future\"}"
api 200 GET "$media/settings"
json 409 POST "$sr/array-previews" "{\"action\":\"confirm\",\"id\":\"media\",\"change_id\":\"$change\"}"
api 200 GET "$media/settings"
check --arg scheduled "$future" '.settings.maintenance_schedule==$scheduled'
direct PATCH v2/config '{"maintenance_schedule":""}'
api 200 GET "$media/settings"
advance "$media" needs_check
advance "$media" needs_sync
expect_stage "$media" active

# Replace a member in place without editing snapraid.conf or reusing its disk.
recover_member() {
    local target=$1 member=$2 serial=$3 sectors=$4 replacement original_uuid replacement_wwid original_bytes
    local recover controller removed_serial replacement_id unrelated_id duplicate_loop format_job attempt before_fix
    replacement=$(fixture_disk "$serial" "$sectors")
    [[ $replacement == nvme* && -b /dev/${replacement}p1 ]]
    original_uuid=$(blkid -p -s UUID -o value "/dev/${part[$target]}")
    replacement_wwid=$(<"/sys/block/$replacement/wwid")
    original_bytes=$(( $(<"/sys/class/block/${part[$target]}/size") * 512 ))
    sha256sum "$work/media.conf" >"$work/recovery-conf.sha256"
    stop
    jq --arg target "$target" --arg disk "$replacement_wwid" --argjson bytes "$original_bytes" '
        (.snapraid_targets[]|select(.id==$target)) |= (.retired_disk_id=.disk_id | .disk_id=$disk | .replacement_min_bytes=$bytes)
        | .format_disk_ids += [$disk]
    ' "$work/config.json" >"$work/retarget.json"
    mv "$work/retarget.json" "$work/config.json"
    start
    recover=$(jq -nc --arg target "$target" --arg member "$member" \
        '{action:"recover",id:"media",member:$member,target_id:$target,writers_quiescent:true,preserve_uuid:true}')
    json 409 POST "$sr/array-previews" "$recover"
    check '.error.code=="snapraid_protected"'
    umount "$root/$target"
    controller=${disk[$target]%n1}
    read -r removed_serial <<<"$(<"/sys/class/nvme/$controller/serial")"
    [[ $removed_serial == hv-sr-"$target" ]]
    printf '1\n' >"/sys/class/nvme/$controller/device/remove"
    for attempt in {1..20}; do
        [[ -e /sys/block/${disk[$target]} || -b /dev/${part[$target]} ]] || break
        sleep 0.1
    done
    [[ ! -e /sys/block/${disk[$target]} && ! -b /dev/${part[$target]} ]]

    if [[ $target == d1 ]]; then
        # The original is absent, but another device with its UUID still blocks recovery.
        truncate -s 32M "$work/images/duplicate.img"
        mkfs.ext4 -q -U "$original_uuid" "$work/images/duplicate.img"
        duplicate_loop=$(losetup --find --show --read-only "$work/images/duplicate.img")
        json 409 POST "$sr/array-previews" "$recover"
        check '.error.code=="snapraid_protected"'
        losetup --detach "$duplicate_loop"
    fi
    preview "$recover"
    apply 202 POST "$media/changes"
    check --arg target "$target" '.stage=="needs_replacement" and .replacement_target_id==$target'
    json 409 POST "$media/previews" '{"operation":"maintenance"}'
    api 200 GET /format-targets
    replacement_id=$(jq -er --arg name "${replacement}p1" '.items[]|select(.device_name==$name and .reason=="protected_device")|.id' "$body")
    unrelated_id=$(jq -er '.items[]|select(.disk_id=="hv-sr-scratch" and .kind=="disk")|.id' "$body")
    json 422 POST /format-previews "$(format_request "$replacement_id")"
    json 409 POST /format-previews "$(recovery_format "$unrelated_id")"
    json 200 POST /format-previews "$(recovery_format "$replacement_id")"
    check --arg uuid "$original_uuid" '.preserved_uuid==$uuid'
    json 202 POST /format-jobs "{\"confirmation_token\":\"$(value .confirmation_token)\",\"erase_confirmed\":true}"
    format_job=$(value .id)
    for attempt in {1..120}; do
        api 200 GET "/format-jobs/$format_job"
        if check '.state=="succeeded"'; then break; fi
        check '.state=="queued" or .state=="running"'
        sleep 0.25
    done
    check --arg uuid "$original_uuid" '.state=="succeeded" and .uuid==$uuid'
    [[ $(blkid -p -s UUID -o value "/dev/${replacement}p1") == "$original_uuid" ]]
    disk[$target]=$replacement
    part[$target]=${replacement}p1
    json 201 POST /mounts "$(jq -nc --arg n "$target" --arg dev "${part[$target]}" '{name:$n,device_name:$dev,fs_type:"ext4",read_only:false}')"
    if [[ $target == d1 ]]; then mkdir "$root/$target/files"; fi
    advance "$media" needs_mount
    before_fix=$(wc -l <"$work/posts")
    advance "$media" needs_fix
    sed -n "$((before_fix+1))p" "$work/posts" |
        jq -e --arg member "$member" '.[0]=="/snapraid/v1/schedule" and .[2].tasks==[{command:"fix",args:["--filter-disk",$member]}]' >/dev/null
    advance "$media" needs_check
    if [[ $target == d1 ]]; then
        cmp "$work/missing" "$root/d1/files/sample"
    else
        sha256sum -c "$work/original-parity.sha256"
    fi
    advance "$media" needs_acceptance
    advance "$media" needs_sync
    expect_stage "$media" active
    sha256sum -c "$work/recovery-conf.sha256"
    sha256sum -c "$work/original.sha256"
}
recovery_format() {
    jq -nc --arg target "$1" --arg change "$change" \
        '{target_id:$target,fs_type:"ext4",snapraid_recovery:{array_id:"media",change_id:$change}}'
}
recover_member d1 d1 new 393216
[[ -s $root/p1/parity ]]
sha256sum "$root/p1/parity" >"$work/original-parity.sha256"
recover_member p1 parity new-parity 786432
sha256sum -c "$work/original-parity.sha256"
echo 'UUID-preserving data and parity replacement passed.'

# Crash only the fixture Hivedenz process between a real accepted sync and the
# final journal rename. The new server must hold, not repeat or undo, that sync.
preview '{"action":"edit","id":"media","patch":{"rules":[{"exclude":"*.later"}]}}'
apply 202 PATCH "$media"
advance "$media" needs_diff
expect_stage "$media" needs_sync
preview "{\"action\":\"confirm\",\"id\":\"media\",\"change_id\":\"$change\"}"
before=$(wc -l <"$work/posts")
echo interrupt >"$work/fault"
if curl --noproxy '*' -sS --max-time 60 -o "$body" -H "Authorization: Bearer $token" \
    -H 'Content-Type: application/json' -H "X-Confirmation-Token: $confirmation" -H "$condition" \
    --data "$proposal" "$base$sr/changes/$change/confirm"; then
    echo 'Expected connection loss after journal interruption.' >&2
    exit 1
fi
if wait "$pid"; then exit 1; else [[ $? == 86 ]]; fi
pid=
: >"$work/fault"
start
expect_stage "$media" reconciliation_required
[[ $(wc -l <"$work/posts") == $((before+1)) ]]
api 200 GET "$media/config"
check '.definition.rules[0].exclude=="*.later" and .stage=="reconciliation_required"'
json 409 POST "$media/previews" '{"operation":"maintenance"}'
cmp "$work/missing" "$root/d1/files/sample"
echo 'SnapRAID daemon REST, identity guards, sequencing, migration and preservation checks passed.'
