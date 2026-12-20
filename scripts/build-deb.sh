#!/usr/bin/env bash
# Packs a built sokmo-helper binary into a .deb.
#
# Usage: build-deb.sh <binary> <version> <amd64|arm64> <out-dir>
# The package installs /usr/sbin/sokmo-helper, owned by root, mode 0755.
set -Eeuo pipefail

binary=$1 version=$2 arch=$3 out=$4
[[ -x $binary ]] || { echo "No executable at $binary" >&2; exit 2; }
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+([~+][0-9A-Za-z.]+)?$ ]] || { echo "Bad version $version" >&2; exit 2; }
[[ $arch == amd64 || $arch == arm64 ]] || { echo "Bad architecture $arch" >&2; exit 2; }

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
install -D -m 0755 "$binary" "$root/usr/sbin/sokmo-helper"
install -d -m 0755 "$root/DEBIAN"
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
