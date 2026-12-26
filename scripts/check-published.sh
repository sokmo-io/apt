#!/usr/bin/env bash
# Reads apt.sokmo.io as a server does: our signature, the lists that it names, and the packages that
# the lists name.
#
# Usage: check-published.sh [version]   With a version, that one must be the newest for each processor.
# SIGNED_SUM is the SHA256 of the InRelease that publish.sh uploaded. It waits some minutes for that one.
set -Eeuo pipefail

version=${1:-}
url=${APT_URL:-https://apt.sokmo.io}
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "::error::$*" >&2; exit 1; }
sum_of() { sha256sum "$1" | cut -d' ' -f1; }
cd "$work"

gpg --batch --quiet --homedir "$work" --dearmor -o key.gpg "$here/sokmo-archive-keyring.asc"
curl -fsS "$url/sokmo-archive-keyring.gpg" -o published.gpg
cmp -s key.gpg published.gpg || fail "The published key is not the one in this repository."
for try in {1..25}; do
    curl -fsS "$url/dists/stable/InRelease" -o InRelease
    [[ -n ${SIGNED_SUM:-} && $(sum_of InRelease) != "$SIGNED_SUM" ]] || break
    [[ $try -lt 25 ]] || fail "The lists are published, but after $((24 * ${WAIT:-20})) seconds visitors still get another InRelease."
    sleep "${WAIT:-20}" # The CDN keeps the old lists for a minute, and some of its edges for four.
done
gpgv --keyring "$work/key.gpg" --output Release InRelease 2>gpgv.log || { cat gpgv.log >&2; fail "InRelease does not have our signature."; }
until=$(sed -n 's/^Valid-Until: //p' Release)
[[ -n $until && $(date -u -d "$until" +%s) -gt $(date -u -d '+50 days' +%s) ]] || fail "The lists were not signed in the last days: valid until ${until:-unknown}."

for arch in amd64 arm64; do
    file=main/binary-$arch/Packages
    sum=$(awk -v file="$file" '/^[^ ]/ {part = $1} part == "SHA256:" && $3 == file {print $1}' Release)
    curl -fsS "$url/dists/stable/$file" -o "$arch"
    [[ -n $sum && $(sum_of "$arch") == "$sum" ]] || fail "The list for $arch is not the signed one."
    for kind in SHA256 SHA512; do
        curl -fsS "$url/dists/stable/main/binary-$arch/by-hash/$kind/$("${kind,,}sum" "$arch" | cut -d' ' -f1)" -o hashed ||
            fail "The list for $arch is missing under its $kind."
        cmp -s hashed "$arch" || fail "The list for $arch is another one under its $kind."
    done
    newest=$(awk '/^Package: /{name = $2} /^Version: /{if (name == "sokmo-agent") print $2}' "$arch" | sort -V | tail -n 1)
    [[ -z $version || $newest == "$version" ]] || fail "The newest sokmo-agent for $arch is $newest, not $version."
    count=0
    while read -r package sum; do
        curl -fsS "$url/$package" -o package.deb || fail "Cannot read $package."
        [[ $(sum_of package.deb) == "$sum" ]] || fail "$package is not the one in the signed list."
        count=$((count + 1))
    done < <(awk -F': ' '/^Filename: /{file = $2} /^SHA256: /{print file, $2}' "$arch")
    echo "$arch: $count packages match the signed list. The newest sokmo-agent is $newest."
done
echo "Valid until $until."
