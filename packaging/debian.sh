#!/bin/sh
set -eu

version=$1-1
arch=$(dpkg --print-architecture)
root=debian/hivedenz
install -Dm755 zig-out/bin/hivedenz "$root/usr/bin/hivedenz"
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
Depends: ${shlibs#shlibs:Depends=}
Suggests: mergerfs
Description: Linux storage manager with an embedded web interface
EOF
dpkg-deb --root-owner-group --build "$root" "/out/hivedenz_${version}_${arch}.deb"
