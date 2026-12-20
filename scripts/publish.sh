#!/usr/bin/env bash
# Adds .deb files to the repository in R2 and re-signs its indexes.
#
# Usage: publish.sh <dir-with-debs>
# Environment: R2_ACCOUNT_ID, R2_BUCKET, AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY,
# APT_KEY_FINGERPRINT (the key in the GnuPG keyring that signs).
#
# A published package never changes: a file already in pool/ with other
# contents fails the run, because servers and the CDN cache keep the old one.
# Bump the version instead.
set -Eeuo pipefail

new=$(cd "$1" && pwd)
shopt -s nullglob
: "${R2_ACCOUNT_ID:?}" "${R2_BUCKET:?}" "${APT_KEY_FINGERPRINT:?}"
export AWS_DEFAULT_REGION=auto AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
s3() { aws s3 --endpoint-url "https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com" "$@"; }
bucket="s3://$R2_BUCKET"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

# Every published package, so the new indexes list them all.
s3 sync --only-show-errors "$bucket/pool" pool

added=0
for deb in "$new"/*.deb; do
    name=$(basename "$deb")
    package=$(dpkg-deb -f "$deb" Package)
    dest="pool/main/${package:0:1}/$package/$name"
    if [[ -f $dest ]]; then
        if cmp -s "$deb" "$dest"; then
            echo "Already published: $name"
            continue
        fi
        echo "::error::$name is already published with other contents. Bump the version." >&2
        exit 3
    fi
    install -D -m 0644 "$deb" "$dest"
    echo "Adding $name"
    added=$((added + 1))
done

suite=stable
for arch in amd64 arm64; do
    dir="dists/$suite/main/binary-$arch"
    mkdir -p "$dir"
    apt-ftparchive --arch "$arch" packages pool >"$dir/Packages"
    gzip -9nk "$dir/Packages"
done
apt-ftparchive \
    -o APT::FTPArchive::Release::Origin=Sokmo \
    -o APT::FTPArchive::Release::Label=Sokmo \
    -o APT::FTPArchive::Release::Suite=$suite \
    -o APT::FTPArchive::Release::Codename=$suite \
    -o APT::FTPArchive::Release::Architectures="amd64 arm64" \
    -o APT::FTPArchive::Release::Components=main \
    -o APT::FTPArchive::Release::Description="Packages for servers managed by Sokmo" \
    release "dists/$suite" >"dists/$suite/Release.unsigned"
# Valid-Until: apt refuses indexes older than this, so whoever controls the bucket
# or the CDN cannot keep serving an old signed index to hold back an update. The
# Resign workflow signs fresh indexes every week, and sokmo-io/sokmo's CI fails
# when fewer than 14 days are left, so an expiry cannot go unnoticed.
valid_until=$(date -u -d '+60 days' '+%a, %d %b %Y %H:%M:%S UTC')
awk -v v="$valid_until" '{ print } /^Date: / { print "Valid-Until: " v }' \
    "dists/$suite/Release.unsigned" >"dists/$suite/Release"
rm "dists/$suite/Release.unsigned"
grep -q '^Valid-Until: ' "dists/$suite/Release" || { echo "::error::No Valid-Until in Release." >&2; exit 3; }
gpg --batch --yes --local-user "$APT_KEY_FINGERPRINT" --clearsign -o "dists/$suite/InRelease" "dists/$suite/Release"
gpg --batch --yes --local-user "$APT_KEY_FINGERPRINT" --armor --detach-sign -o "dists/$suite/Release.gpg" "dists/$suite/Release"
gpg --export "$APT_KEY_FINGERPRINT" >sokmo-archive-keyring.gpg
gpg --armor --export "$APT_KEY_FINGERPRINT" >sokmo-archive-keyring.asc

# Packages first, then the indexes that point at them, so a server never
# sees an index that names a file not uploaded yet.
# Cache-Control tells the CDN how long to keep each file: a package never
# changes, so it can stay a year; the indexes change on every publish, so
# servers see a new version within a minute instead of whenever the edge
# copy happens to expire.
s3 sync --only-show-errors --size-only --cache-control 'public, max-age=31536000, immutable' pool "$bucket/pool"
s3 cp --only-show-errors --recursive --cache-control 'public, max-age=60' dists "$bucket/dists"
s3 cp --only-show-errors --cache-control 'public, max-age=3600' sokmo-archive-keyring.gpg "$bucket/sokmo-archive-keyring.gpg"
s3 cp --only-show-errors --cache-control 'public, max-age=3600' sokmo-archive-keyring.asc "$bucket/sokmo-archive-keyring.asc"
echo "Published $added new package(s) to $suite."
