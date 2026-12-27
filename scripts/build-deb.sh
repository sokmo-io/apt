#!/usr/bin/env bash
# Packs a built sokmo-agent binary into a .deb.
#
# Usage: build-deb.sh <binary> <version> <amd64|arm64> <out-dir> <licences.txt> [<maintainer-scripts-dir>]
# The package installs /usr/sbin/sokmo-agent, owned by root, mode 0755, and the
# licences of everything in it as /usr/share/doc/sokmo-agent/copyright. The
# optional directory holds postinst/postrm from the same sokmo commit as the
# binary (crates/sokmo-agent/debian), so scripts and binary always match.
set -Eeuo pipefail

binary=$1 version=$2 arch=$3 out=$4 licences=$5 scripts=${6:-}
[[ -x $binary ]] || { echo "No executable at $binary" >&2; exit 2; }
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+([~+][0-9A-Za-z.]+)?$ ]] || { echo "Bad version $version" >&2; exit 2; }
[[ $arch == amd64 || $arch == arm64 ]] || { echo "Bad architecture $arch" >&2; exit 2; }

[[ -s $licences ]] || { echo "No licences at $licences" >&2; exit 2; }

root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
install -D -m 0755 "$binary" "$root/usr/sbin/sokmo-agent"
install -D -m 0644 "$licences" "$root/usr/share/doc/sokmo-agent/copyright"
install -d -m 0755 "$root/DEBIAN"
if [[ -n $scripts ]]; then
    # Without postinst an upgrade would skip `sokmo-agent configure` on every server.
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
Package: sokmo-agent
Version: $version
Conflicts: sokmo-helper
Replaces: sokmo-helper
Architecture: $arch
Depends: nftables, libatomic1
Maintainer: Sokmo <apt@sokmo.io>
Section: admin
Priority: optional
Installed-Size: $size
Homepage: https://sokmo.io
Description: The Sokmo agent: the root program on servers managed by Sokmo
 The only program the sokmo account may run as root. It installs and
 controls each site's systemd units, Caddy block and cron entry from
 templates built into it, after checking every request against a
 root-owned registry of the sites on this server.
CONTROL

mkdir -p "$out"
deb="$out/sokmo-agent_${version}_${arch}.deb"
dpkg-deb --root-owner-group -Zxz --build "$root" "$deb" >/dev/null
echo "$deb"
