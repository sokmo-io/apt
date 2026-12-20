#!/usr/bin/env bash
# Packs a built sokmo-helper binary into a .deb.
#
# Usage: build-deb.sh <binary> <version> <amd64|arm64> <out-dir> [<maintainer-scripts-dir>]
# The package installs /usr/sbin/sokmo-helper, owned by root, mode 0755. The
# optional directory holds postinst/postrm from the same sokmo commit as the
# binary (crates/sokmo-helper/debian), so scripts and binary always match.
set -Eeuo pipefail

binary=$1 version=$2 arch=$3 out=$4 scripts=${5:-}
[[ -x $binary ]] || { echo "No executable at $binary" >&2; exit 2; }
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+([~+][0-9A-Za-z.]+)?$ ]] || { echo "Bad version $version" >&2; exit 2; }
[[ $arch == amd64 || $arch == arm64 ]] || { echo "Bad architecture $arch" >&2; exit 2; }

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
install -D -m 0755 "$binary" "$root/usr/sbin/sokmo-helper"
install -d -m 0755 "$root/DEBIAN"
if [[ -n $scripts ]]; then
    # Without postinst an upgrade would skip `sokmo-helper configure` on every server.
    [[ -f $scripts/postinst && ! -L $scripts/postinst ]] ||
        { echo "No postinst in $scripts: refusing to build a package that skips configure." >&2; exit 2; }
    for name in preinst postinst prerm postrm; do
        [[ ! -L $scripts/$name ]] || { echo "$scripts/$name is a link; refusing it." >&2; exit 2; }
        if [[ -f $scripts/$name ]]; then
            install -m 0755 "$scripts/$name" "$root/DEBIAN/$name"
        fi
    done
fi
size=$(du -k -s "$root/usr" | cut -f1)
cat >"$root/DEBIAN/control" <<CONTROL
Package: sokmo-helper
Version: $version
Architecture: $arch
Maintainer: Sokmo <apt@sokmo.io>
Section: admin
Priority: optional
Installed-Size: $size
Homepage: https://sokmo.io
Description: Root helper for servers managed by Sokmo
 The only program the sokmo-agent user may run as root. It installs and
 controls each site's systemd units, Caddy block and cron entry from
 templates built into it, after checking every request against a
 root-owned registry of the sites on this server.
CONTROL

mkdir -p "$out"
deb="$out/sokmo-helper_${version}_${arch}.deb"
dpkg-deb --root-owner-group -Zxz --build "$root" "$deb" >/dev/null
echo "$deb"
