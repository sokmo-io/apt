# Sokmo APT repository

Signed Debian packages for servers managed by [Sokmo](https://sokmo.io), published at **https://apt.sokmo.io**.

Sokmo adds this repository to a server when it provisions it, so you never need to do it by hand. This page is for checking what it does.

## Packages

| Package | What it is |
|---|---|
| `sokmo-agent` | The only program the `sokmo` account may run as root. It installs and controls each site's systemd units, Caddy block and cron entry from templates built into it, after checking every request against a root-owned registry of the sites on the server. |

Builds for Ubuntu 24.04 on `amd64` and `arm64`.

## Signing key

```
Sokmo APT Signing Key <apt@sokmo.io>
ed25519, expires 2031-12-19
Fingerprint: 8597 670E 8529 2A56 A2DA  FC9F 4B46 6E8D F9B5 96A7
```

The public key is in [`sokmo-archive-keyring.asc`](sokmo-archive-keyring.asc) and at https://apt.sokmo.io/sokmo-archive-keyring.gpg. Sokmo checks the fingerprint above before it trusts the key.

## Adding the repository by hand

```bash
curl -fsSL https://apt.sokmo.io/sokmo-archive-keyring.gpg -o /tmp/sokmo.gpg
gpg --show-keys --with-colons /tmp/sokmo.gpg | grep -q '^fpr:::::::::8597670E85292A56A2DAFC9F4B466E8DF9B596A7:' \
    || { echo 'Unexpected key'; exit 1; }
install -m 0644 /tmp/sokmo.gpg /usr/share/keyrings/sokmo-archive-keyring.gpg
echo 'deb [signed-by=/usr/share/keyrings/sokmo-archive-keyring.gpg] https://apt.sokmo.io stable main' \
    > /etc/apt/sources.list.d/sokmo.list
apt-get update && apt-get install sokmo-agent
```

`signed-by` limits this key to this repository, so it can never vouch for packages from Ubuntu or anywhere else.

## Publishing

The **Publish** workflow runs only by hand (Actions → Publish → Run workflow) and only from an `agent-vX.Y.Z` tag of `sokmo-io/sokmo` whose `crates/sokmo-agent` version matches. It builds `sokmo-agent`, packs it for both architectures, adds it to `pool/`, and re-signs the indexes in `dists/stable/`. Its actions are pinned to commits.

Every published version also gets a release on [sokmo-io/sokmo](https://github.com/sokmo-io/sokmo/releases) from the same tag, right after this workflow, with the notes of that version from `CHANGELOG.md`. Until the panel has a release, create it with `--latest`, so the newest version there is the newest version here; after that with `--latest=false`. `scripts/check-agent-release.sh` in `sokmo-io/sokmo` compares the two every day.

The indexes carry `Valid-Until` (60 days), so apt refuses an old index that someone keeps serving. The **Resign** workflow signs fresh ones every Monday, and `sokmo-io/sokmo`'s CI fails when fewer than 14 days are left, so a stopped schedule (GitHub pauses them in quiet repositories) cannot let the index expire unnoticed.

Each package carries its `postinst` from the same `sokmo-io/sokmo` commit (`crates/sokmo-agent/debian/`). It runs `sokmo-agent configure`, which writes the sshd rule, sudoers and key directories that agent version needs, so an upgrade brings its settings with it on every server.

A published file never changes. Publishing a version that already exists with other contents fails: raise the version in `crates/sokmo-agent/Cargo.toml` first.

Behind the domain is a Cloudflare R2 bucket. Packages are cached at the edge for 30 days and the indexes for 5 minutes.
