#!/usr/bin/env bash
# Run from any directory. Requires Linux user namespaces, dockerd, Docker Compose,
# curl, a static C toolchain, and Zig. The host Docker socket is never used.
set -euo pipefail
cd "$(dirname -- "$0")/.."

for tool in cc curl docker dockerd ip tar unshare zig; do
    command -v "$tool" >/dev/null || { printf 'Missing %s\n' "$tool" >&2; exit 1; }
done
unset DOCKER_CONTEXT DOCKER_HOST DOCKER_TLS_VERIFY DOCKER_CERT_PATH DOCKER_API_VERSION
work=$(mktemp -d /tmp/hivedenz-docker-test.XXXXXX)
pid=
cleanup() {
    if [[ -n "$pid" ]]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT

socket=$work/engine.sock
unshare --user --map-root-user --mount --net --pid --fork --mount-proc --kill-child \
    bash -ec '
        ip link set lo up
        mount -t tmpfs tmpfs /run
        exec dockerd --group 0 --config-file /dev/null --host "unix://$1/engine.sock" \
            --data-root "$1/data" --exec-root "$1/exec" --pidfile "$1/engine.pid" \
            --storage-driver vfs --bridge none --iptables=false --ip6tables=false \
            --ip-forward=false --ip-masq=false --userland-proxy=false
    ' bash "$work" >"$work/daemon.log" 2>&1 &
pid=$!
for ((i = 0; i < 100; ++i)); do
    if [[ $(curl -fs --max-time 1 --unix-socket "$socket" http://localhost/_ping) == OK ]]; then break; fi
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 0.1
done
engine=(docker --host "unix://$socket")
if [[ $("${engine[@]}" info --format '{{.DockerRootDir}}' 2>/dev/null) != "$work/data" ]]; then
    cat "$work/daemon.log" >&2
    exit 1
fi
"${engine[@]}" version --format 'Docker Engine {{.Server.Version}} (API {{.Server.APIVersion}})'
"${engine[@]}" compose version

mkdir "$work/rootfs"
printf 'int main(void) { return 0; }\n' | cc -static -x c - -o "$work/rootfs/fixture"
tar --owner=0 --group=0 -C "$work/rootfs" -cf - fixture |
    "${engine[@]}" import --change 'CMD ["/fixture"]' - hivedenz-teardown-fixture:local >/dev/null
HIVEDENZ_DISPOSABLE_DOCKER_SOCKET="$socket" zig build test-docker --summary all
