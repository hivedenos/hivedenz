# syntax=docker/dockerfile:1
FROM node:24-trixie-slim AS frontend
WORKDIR /src/web
COPY web/package.json web/package-lock.json ./
RUN npm ci
COPY api/openapi.yaml ../api/openapi.yaml
COPY web/ ./
RUN npm run build

FROM debian:trixie-slim AS zig
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl xz-utils \
    && rm -rf /var/lib/apt/lists/*
ARG TARGETARCH
RUN case "$TARGETARCH" in \
        amd64) arch=x86_64; sha=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;; \
        arm64) arch=aarch64; sha=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;; \
        *) printf 'Unsupported image architecture: %s\n' "$TARGETARCH" >&2; exit 1 ;; \
    esac \
    && curl -fsSL "https://ziglang.org/download/0.17.1/zig-$arch-linux-0.17.1.tar.xz" -o /tmp/zig.tar.xz \
    && printf '%s  /tmp/zig.tar.xz\n' "$sha" | sha256sum -c - \
    && mkdir -p /opt/zig \
    && tar -xJf /tmp/zig.tar.xz --strip-components=1 -C /opt/zig \
    && rm /tmp/zig.tar.xz
COPY build.zig.zon /tmp/build.zig.zon
RUN sed -nE 's/^[[:space:]]*\.version = "([0-9]+\.[0-9]+\.[0-9]+)",$/\1/p' /tmp/build.zig.zon > /version \
    && test -s /version

FROM scratch AS source
COPY --from=zig /opt/zig /opt/zig
COPY --from=zig /version /src/version
COPY --from=frontend /src/web/dist /src/web/dist
COPY build.zig build.zig.zon /src/
COPY packaging/snapraidd@.service /src/packaging/snapraidd@.service
COPY src/ /src/src/

FROM archlinux:base-devel AS arch-base-amd64

# Bootstrap Arch Linux ARM from its signed generic AArch64 root filesystem.
FROM --platform=$BUILDPLATFORM debian:trixie-slim AS arch-arm-rootfs
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl gpg gpg-agent gpgv libarchive-tools \
    && rm -rf /var/lib/apt/lists/*
RUN install -d -m 700 /tmp/gnupg \
    && curl -fsSL https://raw.githubusercontent.com/archlinuxarm/archlinuxarm-keyring/master/archlinuxarm.gpg -o /tmp/upstream.gpg \
    && gpg --batch --homedir /tmp/gnupg --import /tmp/upstream.gpg \
    && gpg --batch --homedir /tmp/gnupg --export 68B3537F39A313B3E574D06777193F152BDBE6A6 > /tmp/signer.gpg \
    && base=https://ca.us.mirror.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz \
    && curl -fsSL "$base" -o /tmp/rootfs.tar.gz \
    && curl -fsSL "$base.sig" -o /tmp/rootfs.tar.gz.sig \
    && gpgv --keyring /tmp/signer.gpg /tmp/rootfs.tar.gz.sig /tmp/rootfs.tar.gz \
    && mkdir /rootfs \
    && bsdtar -xpf /tmp/rootfs.tar.gz -C /rootfs --exclude='dev/*' --exclude=etc/resolv.conf \
    && rm /tmp/rootfs.tar.gz

FROM scratch AS arch-base-arm64
COPY --from=arch-arm-rootfs /rootfs/ /
RUN printf 'Server = https://ca.us.mirror.archlinuxarm.org/$arch/$repo\n' > /etc/pacman.d/mirrorlist \
    && pacman-key --init && pacman-key --populate archlinuxarm

# Build distributable binaries for the architecture baseline, not the runner's CPU.
FROM arch-base-${TARGETARCH} AS arch-build
ARG TARGETARCH
RUN pacman --disable-sandbox -Syu --noconfirm --needed base-devel btrfs-progs ca-certificates curl e2fsprogs systemd-libs util-linux-libs xfsprogs \
    && useradd --create-home builder
WORKDIR /src
COPY --from=source --chown=builder:builder / /
COPY --chown=builder:builder packaging/PKGBUILD packaging/config.json packaging/generate-token packaging/hivedenz.install packaging/hivedenz.service packaging/snapraidd@.service ./
RUN install -d -o builder -g builder /out
USER builder
RUN --mount=type=cache,id=zig-arch-${TARGETARCH},target=/tmp/zig-cache,mode=0777 \
    ZIG_GLOBAL_CACHE_DIR=/tmp/zig-cache /opt/zig/zig build -Dcpu=baseline -Dweb=true -Doptimize=ReleaseSafe \
    && HIVEDENZ_VERSION="$(cat version)" PKGDEST=/out makepkg --noconfirm

FROM scratch AS arch-package
COPY --from=arch-build /out/ /

FROM debian:trixie-slim AS debian-build
ARG TARGETARCH
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates dpkg-dev libc6-dev libblkid-dev libbtrfsutil-dev libcurl4-openssl-dev \
    libext2fs-dev libfdisk-dev libmount-dev libsystemd-dev linux-libc-dev pkgconf xfslibs-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY --from=source / /
COPY packaging/debian.sh packaging/config.json packaging/generate-token packaging/hivedenz.service packaging/snapraidd@.service ./
RUN --mount=type=cache,id=zig-debian-${TARGETARCH},target=/root/.cache/zig \
    /opt/zig/zig build -Dcpu=baseline -Dweb=true -Doptimize=ReleaseSafe \
    && sh debian.sh "$(cat version)"

FROM scratch AS debian-package
COPY --from=debian-build /out/ /

FROM fedora:44 AS fedora-build
ARG TARGETARCH
RUN dnf install -y btrfs-progs-devel ca-certificates e2fsprogs-devel glibc-devel \
    kernel-headers libblkid-devel libcurl-devel libfdisk-devel libmount-devel \
    pkgconf-pkg-config rpm-build systemd-devel xfsprogs-devel \
    && dnf clean all
WORKDIR /src
COPY --from=source / /
COPY packaging/hivedenz.spec packaging/config.json packaging/generate-token packaging/hivedenz.service packaging/snapraidd@.service ./
RUN --mount=type=cache,id=zig-fedora-${TARGETARCH},target=/root/.cache/zig \
    /opt/zig/zig build -Dcpu=baseline -Dweb=true -Doptimize=ReleaseSafe \
    && install -Dm644 hivedenz.service /src/zig-out/bin/hivedenz.service \
    && install -Dm644 snapraidd@.service /src/zig-out/bin/snapraidd@.service \
    && install -Dm644 config.json /src/zig-out/bin/config.json \
    && install -Dm644 generate-token /src/zig-out/bin/generate-token \
    && rpmbuild -bb --define "hivedenz_version $(cat version)" --define '_rpmfilename %{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}.rpm' \
        --define '_sourcedir /src/zig-out/bin' --define '_rpmdir /out' hivedenz.spec

FROM scratch AS fedora-package
COPY --from=fedora-build /out/ /

FROM debian:trixie-slim AS runtime
# Container deployments supply their own token; never generate one in an image layer.
RUN --mount=type=bind,from=debian-package,source=/,target=/packages \
    apt-get update \
    && HIVEDENZ_SKIP_TOKEN_GENERATION=1 apt-get install -y --no-install-recommends ca-certificates /packages/*.deb \
    && test ! -e /etc/hivedenz/token \
    && rm -rf /var/lib/apt/lists/*
ENTRYPOINT ["/usr/bin/hivedenz"]
CMD ["serve"]
