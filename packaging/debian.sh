#!/bin/sh
set -eu

version=$1-1
arch=$(dpkg --print-architecture)
root=debian/hivedenz
install -Dm755 zig-out/bin/hivedenz "$root/usr/bin/hivedenz"
install -Dm644 hivedenz.service "$root/usr/lib/systemd/system/hivedenz.service"
install -Dm644 snapraidd@.service "$root/etc/systemd/system/snapraidd@.service"
install -Dm644 config.json "$root/etc/hivedenz/config.json"
install -Dm755 generate-token "$root/usr/lib/hivedenz/generate-token"
mkdir -p "$root/DEBIAN" /out

cat > debian/control <<'EOF'
Source: hivedenz
Section: admin
Priority: optional
Maintainer: Hivedenz contributors

Package: hivedenz
Architecture: any
EOF
shlibs=$(dpkg-shlibdeps -O -e"$root/usr/bin/hivedenz")
cat > "$root/DEBIAN/control" <<EOF
Package: hivedenz
Version: $version
Architecture: $arch
Section: admin
Priority: optional
Maintainer: Hivedenz contributors
Depends: ${shlibs#shlibs:Depends=}, snapraid
Suggests: mergerfs, snapraid-daemon
Description: Linux storage manager with an embedded web interface
EOF
printf '%s\n' '/etc/hivedenz/config.json' '/etc/systemd/system/snapraidd@.service' > "$root/DEBIAN/conffiles"

cat > "$root/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
    if [ "${HIVEDENZ_SKIP_TOKEN_GENERATION:-0}" != 1 ]; then
        /usr/lib/hivedenz/generate-token /etc/hivedenz/token
    fi
    if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
fi
EOF
chmod 755 "$root/DEBIAN/postinst"

cat > "$root/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload >/dev/null 2>&1 || true
fi
EOF
chmod 755 "$root/DEBIAN/postrm"

dpkg-deb --root-owner-group --build "$root" "/out/hivedenz_${version}_${arch}.deb"
