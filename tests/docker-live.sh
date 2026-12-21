#!/usr/bin/env bash
# Requires Linux, dockerd, Docker Compose, curl, a static C toolchain, and Zig.
# Default to user namespaces; rootful mode is only for a disposable VM.
# Neither mode uses the host Docker socket.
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
namespace_flags=(--mount --net --pid --fork --mount-proc --kill-child)
if [[ ${HIVEDENZ_DISPOSABLE_DOCKER_VM:-} == yes ]]; then
    if (( EUID != 0 )); then
        printf 'Rootful disposable Docker mode must run as root inside the disposable VM.\n' >&2
        exit 1
    fi
else
    namespace_flags+=(--user --map-root-user)
fi
unshare "${namespace_flags[@]}" \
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
cc -static -x c - -o "$work/rootfs/fixture" <<'EOF'
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static void stop(int signal_number) {
    (void)signal_number;
    _exit(0);
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "interactive") == 0) {
        char line[64];
        if (fputs("fixture ready\r\n", stdout) == EOF || fflush(stdout) == EOF) return 1;
        if (!fgets(line, sizeof(line), stdin) || strcmp(line, "fixture input\n") != 0) return 2;
        return fputs("fixture accepted\n", stdout) == EOF ? 1 : 7;
    }
    if (argc == 2 && strcmp(argv[1], "hold") == 0) {
        if (signal(SIGTERM, stop) == SIG_ERR) return 1;
        for (;;) pause();
    }
    if (argc == 2 && strcmp(argv[1], "seed") == 0) {
        FILE *file = fopen("/state/sentinel", "wb");
        if (!file) return 1;
        if (fputs("retained data", file) == EOF) return 1;
        return fclose(file) != 0;
    }
    if (argc == 2 && strcmp(argv[1], "read") == 0) {
        FILE *file = fopen("/state/sentinel", "rb");
        if (!file) return 1;
        for (int c; (c = fgetc(file)) != EOF;)
            if (putchar(c) == EOF) return 1;
        return ferror(file) || fclose(file) != 0;
    }
    return 0;
}
EOF
mkdir "$work/rootfs/nested"
printf '\000\377\n' >"$work/rootfs/nested/sample.bin"
tar --owner=0 --group=0 -C "$work/rootfs" -cf - fixture nested |
    "${engine[@]}" import --change 'CMD ["/fixture"]' - hivedenz-teardown-fixture:local >/dev/null
if ! "${engine[@]}" run --rm --network none hivedenz-teardown-fixture:local; then
    printf 'The isolated Docker Engine could not start a minimal OCI workload.\n' >&2
    if [[ ${HIVEDENZ_DISPOSABLE_DOCKER_VM:-} != yes ]]; then
        printf 'If user namespaces cannot start OCI workloads here, run as root in a disposable VM with HIVEDENZ_DISPOSABLE_DOCKER_VM=yes.\n' >&2
    fi
    tail -n 40 "$work/daemon.log" >&2
    exit 1
fi
tar --owner=0 --group=0 -C "$work/rootfs" -cf - fixture |
    "${engine[@]}" import --change 'CMD ["/fixture"]' --change 'VOLUME ["/anonymous"]' \
        - hivedenz-anonymous-fixture:local >/dev/null
if zig build test-docker -Ddocker-test-socket="$socket" --summary all; then
    exit 0
else
    status=$?
    tail -n 40 "$work/daemon.log" >&2
    exit "$status"
fi
