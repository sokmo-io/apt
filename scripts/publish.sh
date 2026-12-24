#!/usr/bin/env bash
# Adds a new version to the repository and signs its lists, or signs the lists that are there again.
#
# Usage: publish.sh add <dir-with-debs> <package> <version>
#        publish.sh resign
# Environment: APT_KEY_FINGERPRINT (the key in the GnuPG keyring that signs), and for the storage
# R2_ACCOUNT_ID, R2_BUCKET, AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY. With APT_STORAGE=<folder>
# that folder is the storage; scripts/test-publish.sh uses it. NEWEST_RELEASE is the newest version of
# sokmo-agent that has a release on GitHub: lists without it are older than they should be.
#
# The lists that are published now, with our signature on them, say what belongs to the repository.
# A new list is the old one plus the packages that this run was given. What else lies in the
# storage is never added.
#
# A published package never changes: servers and the CDN keep the old one. Bump the version instead.
set -Eeuo pipefail

fail() { echo "::error::$*" >&2; exit 3; }

mode=${1:-}
case "$mode:$#" in
    add:4) new=$(cd "$2" && pwd) package=$3 version=$4 ;;
    resign:1) ;;
    *) echo "Usage: publish.sh add <dir-with-debs> <package> <version> | publish.sh resign" >&2; exit 2 ;;
esac
: "${APT_KEY_FINGERPRINT:?}"

if [[ -n ${APT_STORAGE:-} ]]; then
    storage=$(cd "$APT_STORAGE" && pwd)
    get() { cp "$storage/$1" "$2"; }
    put() { install -D -m 0644 "$1" "$storage/$2"; }
    names() { (cd "$storage" && find "$1/" -type f); }
else
    : "${R2_ACCOUNT_ID:?}" "${R2_BUCKET:?}"
    export AWS_DEFAULT_REGION=auto AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
    endpoint=https://$R2_ACCOUNT_ID.r2.cloudflarestorage.com
    get() { aws s3 cp --only-show-errors --endpoint-url "$endpoint" "s3://$R2_BUCKET/$1" "$2"; }
    put() { aws s3 cp --only-show-errors --endpoint-url "$endpoint" --cache-control "$3" "$1" "s3://$R2_BUCKET/$2"; }
    names() {
        aws s3api list-objects-v2 --endpoint-url "$endpoint" --bucket "$R2_BUCKET" --prefix "$1/" \
            --query 'Contents[].[Key]' --output text | sed '/^None$/d'
    }
fi

suite=stable
lists=dists/$suite
arches=(amd64 arm64)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir now next

# --- What is published now ---
gpg --batch --export "$APT_KEY_FINGERPRINT" >key.gpg
[[ -s key.gpg ]] || fail "The key $APT_KEY_FINGERPRINT is not in the keyring."
get "$lists/InRelease" now/InRelease || fail "The storage has no $lists/InRelease."
gpgv --keyring "$work/key.gpg" --output now/Release now/InRelease 2>gpgv.log ||
    { cat gpgv.log >&2; fail "The published $lists/InRelease does not have our signature."; }

# The checksum that a signed Release gives for one file.
signed_sum() {
    awk -v file="$2" -v kind="${3:-SHA256}:" '/^[^ ]/ {part = $1} part == kind && $3 == file {print $1}' "$1"
}
sum_of() { sha256sum "$1" | cut -d' ' -f1; }
for arch in "${arches[@]}"; do
    file=main/binary-$arch/Packages
    sum=$(signed_sum now/Release "$file")
    [[ $sum =~ ^[0-9a-f]{64}$ ]] || fail "The signed Release does not name $file."
    # The copy under its checksum stays right while a publication is under way, or when one broke off.
    get "$lists/main/binary-$arch/by-hash/SHA256/$sum" "now/$arch" 2>/dev/null ||
        get "$lists/$file" "now/$arch" || fail "The storage has no list for $arch."
    [[ $(sum_of "now/$arch") == "$sum" ]] || fail "The published list for $arch is not the one that we signed."
done

# Name, version, file, size and checksum of each package in a list, one per line.
entries() {
    awk -F': ' '
        function out() { if (name != "") print name, version, file, size, sum; name = version = file = size = sum = "" }
        /^Package: /{name = $2} /^Version: /{version = $2} /^Filename: /{file = $2}
        /^Size: /{size = $2} /^SHA256: /{sum = $2}
        /^$/{out()} END {out()}' "$1"
}

# An old list still has our signature. Signing it again would hide the updates that came after it.
newest_of() { entries "$1" | awk '$1 == "sokmo-agent" {print $2}' | sort -V | tail -n 1; }
if [[ -n ${NEWEST_RELEASE:-} ]]; then
    for arch in "${arches[@]}"; do
        newest=$(newest_of "now/$arch")
        [[ $(printf '%s\n' "$newest" "$NEWEST_RELEASE" | sort -V | tail -n 1) == "$newest" ]] ||
            fail "The published list for $arch ends at sokmo-agent $newest, but $NEWEST_RELEASE is released. It is an old one."
    done
fi

# --- What this run adds ---
added=()
if [[ $mode == add ]]; then
    [[ $package =~ ^[a-z][a-z0-9-]+$ && $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "Bad package or version: $package $version"
    shopt -s nullglob
    debs=("$new"/*.deb)
    [[ ${#debs[@]} -eq ${#arches[@]} ]] || fail "Expected one package for each of ${arches[*]}, found ${#debs[@]}."
    for arch in "${arches[@]}"; do
        newest=$(entries "now/$arch" | awk -v p="$package" '$1 == p {print $2}' | sort -V | tail -n 1)
        [[ $(printf '%s\n' "$newest" "$version" | sort -V | tail -n 1) == "$version" ]] ||
            fail "$package $version is older than $newest, which is published for $arch."
        deb=$new/${package}_${version}_$arch.deb
        [[ -f $deb ]] || fail "There is no ${deb##*/}. A version comes for all processors or for none."
        is=$(dpkg-deb -f "$deb" Package Version Architecture | sort | tr '\n' ' ')
        [[ $is == "Architecture: $arch Package: $package Version: $version " ]] || fail "${deb##*/} says it is: $is"
        file=pool/main/${package:0:1}/$package/${deb##*/}
        listed=$(entries "now/$arch" | awk -v p="$package" -v v="$version" '$1 == p && $2 == v {print $5}')
        if [[ -n $listed ]]; then
            [[ $listed == "$(sum_of "$deb")" ]] || fail "${deb##*/} is already published with other contents. Bump the version."
            echo "Already published: ${deb##*/}"
            continue
        fi
        install -D -m 0644 "$deb" "next/$arch/$file"
        added+=("$file")
    done
fi

names pool >pool.txt || fail "Cannot list the packages in the storage."
for arch in "${arches[@]}"; do
    while read -r _ _ file _ sum; do
        grep -qxF -- "$file" pool.txt ||
            fail "$file is in the signed list, but not in the storage. Put back the one with the SHA256 $sum."
    done < <(entries "now/$arch")
done

# A file in no signed list came from a publication that broke off, or from somebody else.
stray=()
while read -r file; do
    [[ -n $file ]] || continue
    if ! { for arch in "${arches[@]}"; do entries "now/$arch"; done | awk -v f="$file" '$3 == f {found = 1} END {exit !found}'; }; then
        for arch in "${arches[@]}"; do
            [[ -f next/$arch/$file ]] || continue
            # The same bytes that this run brings: its first try uploaded them.
            get "$file" stray.deb && cmp -s stray.deb "next/$arch/$file" && continue 2
        done
        stray+=("$file")
    fi
done <pool.txt
if [[ $mode == add && ${#stray[@]} -gt 0 ]]; then
    fail "The storage holds files that are in no signed list: ${stray[*]}. Find out where they are from, then delete them."
fi

# --- The new lists ---
for arch in "${arches[@]}"; do
    dir=$lists/main/binary-$arch
    mkdir -p "$dir"/by-hash/{SHA256,SHA512}
    cp "now/$arch" "$dir/Packages"
    if [[ -d next/$arch ]]; then
        (cd "next/$arch" && apt-ftparchive --arch "$arch" packages pool) >fresh
        [[ -s fresh ]] || fail "apt-ftparchive wrote no entry for $arch."
        if [[ -s $dir/Packages && -n $(tail -n 1 "$dir/Packages") ]]; then echo >>"$dir/Packages"; fi
        cat fresh >>"$dir/Packages"
    fi
    entries "$dir/Packages" | cut -d' ' -f1,2 | sort >"have-$arch"
    [[ -z $(uniq -d "have-$arch") ]] || fail "The list for $arch would name a version twice."
    # Without the name and the time, the same list always gives the same file.
    gzip -9n <"$dir/Packages" >"$dir/Packages.gz"
done
cmp -s have-amd64 have-arm64 ||
    fail "The versions for amd64 and arm64 would not be the same: $(comm -3 have-amd64 have-arm64 | tr -s '\t\n' ' ')"

apt-ftparchive \
    -o APT::FTPArchive::Release::Origin=Sokmo \
    -o APT::FTPArchive::Release::Label=Sokmo \
    -o APT::FTPArchive::Release::Suite=$suite \
    -o APT::FTPArchive::Release::Codename=$suite \
    -o APT::FTPArchive::Release::Architectures="${arches[*]}" \
    -o APT::FTPArchive::Release::Components=main \
    -o APT::FTPArchive::Release::Description="Packages for servers managed by Sokmo" \
    release "$lists" >Release.unsigned
# Valid-Until: apt refuses lists older than this, so nobody who serves an old one can hold back an
# update for long. The Resign workflow signs again every week, and sokmo-io/sokmo's CI fails when
# fewer than 14 days are left. Acquire-By-Hash: a server that reads while we publish gets the list
# that belongs to its Release.
valid_until=$(date -u -d '+60 days' '+%a, %d %b %Y %H:%M:%S UTC')
awk -v v="$valid_until" '{ print } /^Date: / { print "Valid-Until: " v; print "Acquire-By-Hash: yes" }' \
    Release.unsigned >"$lists/Release"
grep -q '^Valid-Until: ' "$lists/Release" || fail "No Valid-Until in Release."
gpg --batch --yes --local-user "$APT_KEY_FINGERPRINT" --clearsign -o "$lists/InRelease" "$lists/Release"
gpg --batch --yes --local-user "$APT_KEY_FINGERPRINT" --armor --detach-sign -o "$lists/Release.gpg" "$lists/Release"
gpg --batch --armor --export "$APT_KEY_FINGERPRINT" >key.asc
for arch in "${arches[@]}"; do
    for name in Packages Packages.gz; do
        file=main/binary-$arch/$name
        # apt asks for the strongest checksum that the Release gives.
        for kind in SHA256 SHA512; do
            sum=$("${kind,,}sum" "$lists/$file" | cut -d' ' -f1)
            [[ $(signed_sum "$lists/Release" "$file" "$kind") == "$sum" ]] || fail "The new Release does not match $file."
            cp "$lists/$file" "$lists/main/binary-$arch/by-hash/$kind/$sum"
        done
    done
done

# --- Upload: packages, then the lists that name them, then the signed file that names the lists ---
# The CDN keeps a package for a year, because it never changes, and the lists for a minute.
forever='public, max-age=31536000, immutable'
minute='public, max-age=60'
hour='public, max-age=3600'
if [[ ${#added[@]} -gt 0 ]]; then
    for file in "${added[@]}"; do
        for arch in "${arches[@]}"; do
            if [[ -f next/$arch/$file ]]; then put "next/$arch/$file" "$file" "$forever"; fi
        done
        echo "Added ${file##*/}"
    done
fi
for arch in "${arches[@]}"; do
    for file in "$lists/main/binary-$arch"/by-hash/*/*; do put "$file" "$file" "$forever"; done
done
put "$lists/InRelease" "$lists/InRelease" "$minute"
put "$lists/Release" "$lists/Release" "$minute"
put "$lists/Release.gpg" "$lists/Release.gpg" "$minute"
for arch in "${arches[@]}"; do
    for name in Packages Packages.gz; do
        put "$lists/main/binary-$arch/$name" "$lists/main/binary-$arch/$name" "$minute"
    done
done
put key.gpg sokmo-archive-keyring.gpg "$hour"
put key.asc sokmo-archive-keyring.asc "$hour"
# For check-published.sh: the file that visitors must get from now on.
if [[ -n ${GITHUB_ENV:-} ]]; then echo "SIGNED_SUM=$(sum_of "$lists/InRelease")" >>"$GITHUB_ENV"; fi
echo "Signed $lists with $(wc -l <have-amd64 | tr -d ' ') versions for each processor. The newest sokmo-agent is $(newest_of "$lists/main/binary-amd64/Packages")."
if [[ ${#stray[@]} -gt 0 ]]; then
    fail "The lists are signed, but the storage holds files that are in no signed list: ${stray[*]}. Find out where they are from."
fi
