#!/usr/bin/env bash
# Tests publish.sh with a folder as the storage and a key made for this run. Needs Ubuntu with
# apt-utils and gpgv. Touches nothing outside its own temporary folder.
set -Eeuo pipefail

publish=$(cd "$(dirname "$0")" && pwd)/publish.sh
work=$(mktemp -d)
trap 'gpgconf --kill all; rm -rf "$work"' EXIT
export GNUPGHOME=$work/gnupg APT_STORAGE=$work/storage
install -d -m 0700 "$GNUPGHOME"
lists=dists/stable
failures=0
ok() { echo "[ok]   $1"; }
bad() { echo "[FAIL] $1"; failures=$((failures + 1)); }
check() { if "${@:2}"; then ok "$1"; else bad "$1"; fi; }

key() {
    gpg --batch --quiet --passphrase '' --quick-generate-key "$1" ed25519 sign 1d
    gpg --batch --with-colons --list-keys "$1" | awk -F: '/^fpr/ {print $10; exit}'
}
ours=$(key 'Ours <ours@example.com>')
other=$(key 'Other <other@example.com>')
export APT_KEY_FINGERPRINT=$ours

# deb <folder> <version> <arch> [text]
deb() {
    local root=$work/root
    rm -rf "$root"
    mkdir -p "$1" "$root/DEBIAN" "$root/usr/share/demo"
    echo "${4:-$2}" >"$root/usr/share/demo/text"
    printf 'Package: sokmo-agent\nVersion: %s\nArchitecture: %s\nMaintainer: Test <test@example.com>\nDescription: Test\n' \
        "$2" "$3" >"$root/DEBIAN/control"
    dpkg-deb --root-owner-group --build "$root" "$1/sokmo-agent_$2_$3.deb" >/dev/null
}
both() { deb "$1" "$2" amd64 "${3:-$2}"; deb "$1" "$2" arm64 "${3:-$2}"; }
pool=pool/main/s/sokmo-agent
versions() { awk '/^Version: /{print $2}' "$APT_STORAGE/$lists/main/binary-$1/Packages" | sort -V | tr '\n' ' '; }
has() { [[ $(versions amd64) == "$1 " && $(versions arm64) == "$1 " ]]; }
state() { (cd "$APT_STORAGE" && find . -type f -exec sha256sum {} + | sort); }

# The first state is made here, as the older script did it: without by-hash.
fresh() {
    rm -rf "$APT_STORAGE"
    mkdir -p "$APT_STORAGE/$pool"
    both "$APT_STORAGE/$pool" 1.0.0
    (
        cd "$APT_STORAGE"
        for arch in amd64 arm64; do
            mkdir -p "$lists/main/binary-$arch"
            apt-ftparchive --arch "$arch" packages pool >"$lists/main/binary-$arch/Packages"
            gzip -9nk "$lists/main/binary-$arch/Packages"
        done
        apt-ftparchive release "$lists" >"$work/Release"
        cp "$work/Release" "$lists/Release"
        gpg --batch --yes --local-user "$ours" --clearsign -o "$lists/InRelease" "$lists/Release"
    )
}
# refused <name> <words in the message> <arguments of publish.sh>
refused() {
    local name=$1 words=$2 before code=0
    shift 2
    before=$(state)
    bash "$publish" "$@" >"$work/out" 2>&1 || code=$?
    if [[ $code -ne 0 && $(state) == "$before" ]] && grep -qF "$words" "$work/out"; then ok "$name"; else
        bad "$name (exit $code)"
        sed 's/^/       /' "$work/out"
    fi
}
run() { bash "$publish" "$@" >"$work/out" 2>&1 || { sed 's/^/       /' "$work/out"; return 1; }; }

echo "== Sign again"
fresh
before=$(cat "$APT_STORAGE/$lists/main/binary-amd64/Packages")
check "signs the lists that are there" run resign
check "the list stays the same" test "$before" = "$(cat "$APT_STORAGE/$lists/main/binary-amd64/Packages")"
check "it is valid for some weeks" grep -q '^Valid-Until: ' "$APT_STORAGE/$lists/InRelease"
check "a second time works too" run resign

fresh
deb "$APT_STORAGE/$pool" 99.0.0 amd64
if bash "$publish" resign >"$work/out" 2>&1; then bad "a package from somewhere else is reported"; else
    check "a package from somewhere else is reported" grep -q '99.0.0_amd64' "$work/out"
fi
check "and stays out of the lists" has 1.0.0
check "which are signed again all the same" grep -q '^Valid-Until: ' "$APT_STORAGE/$lists/InRelease"

both "$work/new" 1.1.0
echo "== What the lists name must be there"
fresh
rm "$APT_STORAGE/$pool/sokmo-agent_1.0.0_arm64.deb"
refused "a package that is gone stops the signature" "sokmo-agent_1.0.0_arm64.deb is in the signed list, but not in the storage" resign
refused "and a new version as well" "not in the storage" add "$work/new" sokmo-agent 1.1.0
fresh
mv "$APT_STORAGE/pool" "$APT_STORAGE/elsewhere"
ln -s "$work/nowhere" "$APT_STORAGE/pool"
refused "a storage that does not say what it holds" "Cannot list the packages" resign

echo "== Add a version"
fresh
check "adds both packages" run add "$work/new" sokmo-agent 1.1.0
check "the lists name the old and the new version" has "1.0.0 1.1.0"
check "a second run changes nothing in them" run add "$work/new" sokmo-agent 1.1.0
check "and they still name each version once" has "1.0.0 1.1.0"
check "signing again keeps the new version" run resign
check "with both versions" has "1.0.0 1.1.0"

echo "== What must not be published"
fresh
deb "$APT_STORAGE/$pool" 99.0.0 amd64
refused "beside a package from somewhere else" "99.0.0_amd64" add "$work/new" sokmo-agent 1.1.0

fresh
deb "$work/one" 1.1.0 amd64
refused "a version for one processor" "Expected one package for each" add "$work/one" sokmo-agent 1.1.0
refused "another version than the one asked for" "There is no sokmo-agent_1.2.0_amd64.deb" add "$work/new" sokmo-agent 1.2.0
both "$work/named" 1.1.0
mv "$work/named/sokmo-agent_1.1.0_amd64.deb" "$work/named/sokmo-agent_1.2.0_amd64.deb"
mv "$work/named/sokmo-agent_1.1.0_arm64.deb" "$work/named/sokmo-agent_1.2.0_arm64.deb"
refused "a package that is not what its name says" "says it is" add "$work/named" sokmo-agent 1.2.0
both "$work/older" 0.9.0
refused "a version below the published one" "is older than 1.0.0" add "$work/older" sokmo-agent 0.9.0
both "$work/changed" 1.0.0 changed
refused "other contents for a published version" "Bump the version" add "$work/changed" sokmo-agent 1.0.0

fresh
echo "$(cat "$APT_STORAGE/$lists/main/binary-amd64/Packages")
Package: x" >"$APT_STORAGE/$lists/main/binary-amd64/Packages"
refused "a list that was changed after we signed it" "not the one that we signed" resign
fresh
gpg --batch --yes --local-user "$other" --clearsign -o "$APT_STORAGE/$lists/InRelease" "$APT_STORAGE/$lists/Release"
refused "a list with the signature of somebody else" "does not have our signature" resign
fresh
rm "$APT_STORAGE/$lists/InRelease"
refused "a storage without a signed list" "has no $lists/InRelease" resign
fresh
export NEWEST_RELEASE=1.0.1
refused "an old list with our signature" "It is an old one" resign
export NEWEST_RELEASE=1.0.0
check "but not the list of the newest release" run resign
unset NEWEST_RELEASE
fresh
deb "$APT_STORAGE/$pool" 1.0.5 amd64
(
    cd "$APT_STORAGE"
    apt-ftparchive --arch amd64 packages pool >"$lists/main/binary-amd64/Packages"
    apt-ftparchive release "$lists" >"$work/Release"
    cp "$work/Release" "$lists/Release"
    gpg --batch --yes --local-user "$ours" --clearsign -o "$lists/InRelease" "$lists/Release"
)
refused "lists with different versions for the two processors" "would not be the same" resign

echo "== A publication that broke off"
fresh
cp "$work/new/sokmo-agent_1.1.0_amd64.deb" "$APT_STORAGE/$pool/"
check "goes on with the same packages" run add "$work/new" sokmo-agent 1.1.0
check "and is then complete" has "1.0.0 1.1.0"
# The lists are up, the signed file is not: the old one still finds its list by checksum.
fresh
run resign
old=$work/InRelease.old
cp "$APT_STORAGE/$lists/InRelease" "$old"
run add "$work/new" sokmo-agent 1.1.0
cp "$old" "$APT_STORAGE/$lists/InRelease"
check "goes on when the signed file is still the old one" run add "$work/new" sokmo-agent 1.1.0
check "and is complete as well" has "1.0.0 1.1.0"

echo "== apt reads it"
apt=$work/apt
mkdir -p "$apt"/{lists/partial,cache/archives/partial,etc/apt.conf.d,etc/preferences.d,etc/trusted.gpg.d}
: >"$apt/status"
gpg --batch --export "$ours" >"$apt/key.gpg"
echo "deb [arch=amd64 signed-by=$apt/key.gpg] file:$APT_STORAGE stable main" >"$apt/etc/sources.list"
options=(-o "Dir::Etc=$apt/etc" -o "Dir::State=$apt" -o "Dir::State::status=$apt/status" -o "Dir::Cache=$apt/cache"
    -o Dir::Etc::sourceparts=- -o APT::Sandbox::User=root -o APT::Architecture=amd64)
check "apt accepts the lists" apt-get "${options[@]}" -qq update
policy=$(apt-cache "${options[@]}" policy sokmo-agent)
check "and offers the newest version" grep -q 'Candidate: 1.1.0' <<<"$policy"
# While a publication is under way the plain lists are still the old ones. "file:" never asks for a
# checksum, so this part goes over HTTP, as on a server.
rm -r "$apt/lists" && mkdir -p "$apt/lists/partial"
rm "$APT_STORAGE/$lists"/main/binary-*/Packages*
port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -m http.server --bind 127.0.0.1 --directory "$APT_STORAGE" "$port" >"$work/http.log" 2>&1 &
server=$!
for _ in {1..50}; do curl -fs "http://127.0.0.1:$port/$lists/InRelease" >/dev/null && break; sleep 0.1; done
echo "deb [arch=amd64 signed-by=$apt/key.gpg] http://127.0.0.1:$port stable main" >"$apt/etc/sources.list"
check "apt needs only the lists under their checksums" apt-get "${options[@]}" -o APT::Update::Error-Mode=any -qq update
policy=$(apt-cache "${options[@]}" policy sokmo-agent)
check "and finds the newest version there" grep -q 'Candidate: 1.1.0' <<<"$policy"
kill "$server"

echo "failures: $failures"
[[ $failures -eq 0 ]]
