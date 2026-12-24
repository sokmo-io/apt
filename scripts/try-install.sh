#!/usr/bin/env bash
# Installs a built package on this machine, the way it reaches a server. Every server installs a new
# agent by itself within a day, so the finished package is started here first.
#
# Usage: try-install.sh <new|update> <sokmo-checkout> <deb>
#   new     a server that Sokmo sets up with this version
#   update  a server that has the published version and then gets this one
# Changes accounts, sudo and SSH settings of this machine: only for a machine that is thrown away.
set -Eeuo pipefail

how=$1 sokmo=$(cd "$2" && pwd) deb=$(realpath "$3")
fail() { echo "::error::$*" >&2; exit 1; }
[[ $EUID -eq 0 && ${CI:-} == true ]] || { echo "Run as root on a CI machine." >&2; exit 2; }
[[ $how == new || $how == update ]] || { echo "Choose new or update." >&2; exit 2; }
logs() {
    tail -n 40 /var/log/apt/term.log || true
    journalctl --no-pager -n 40 -u ssh -u caddy -u "sokmo-*" || true
}
trap '[[ $? -eq 0 ]] || logs' EXIT

here=$(cd "$(dirname "$0")/.." && pwd)
version=$(dpkg-deb -f "$deb" Version)
work=$(mktemp -d)
ssh-keygen -q -t ed25519 -N '' -C sokmo@example.com -f "$work/key"
SOKMO_AGENT_KEY=$(cat "$work/key.pub")
SOKMO_APT_KEY=$(cat "$here/sokmo-archive-keyring.asc")
export SOKMO_AGENT_KEY SOKMO_APT_KEY SOKMO_SERVER_ROLE=app

# A machine of GitHub can have files that sudo complains about by itself. Only what is new counts.
sudo_says() { visudo -c 2>&1 | grep -vxF '/etc/sudoers.d/sokmo: parsed OK' || true; }
sudo_before=$(sudo_says)

# Some machines of GitHub have a proxy of their own on port 443. Caddy serves nothing in this trial, so
# the step may go on beside it.
ss() { /usr/bin/ss "$@" | grep -v '"outbound-proxy"' || true; }
export -f ss

# The steps before it that the agent builds on: the login, and the web server with its folders.
bash "$sokmo/ops/provision/03-sokmo-user.sh"
bash "$sokmo/ops/provision/07-caddy.sh"
if [[ $how == new ]]; then
    # Step 8 gets the package from apt. This folder offers it in the place of apt.sokmo.io.
    offer=/srv/sokmo-trial
    install -d "$offer"
    install -m 0644 "$deb" "$offer/"
    (cd "$offer" && dpkg-scanpackages . >Packages)
    echo "deb [trusted=yes] file:$offer ./" >/etc/apt/sources.list.d/sokmo-trial.list
    printf 'Package: sokmo-agent\nPin: version %s\nPin-Priority: 1000\n' "$version" >/etc/apt/preferences.d/0-sokmo-trial
    apt-get update -q
    bash "$sokmo/ops/provision/08-agent.sh"
else
    # The steps before it make this folder, and the published version may still need that.
    install -d -m 755 /run/sshd
    bash "$sokmo/ops/provision/08-agent.sh"
    before=$(dpkg-query -W -f='${Version}' sokmo-agent)
    echo "The published version is $before."
    dpkg --compare-versions "$before" le "$version" || fail "$version is older than the published $before."
    [[ $before != "$version" ]] || echo "::warning::$version is published already, so this is no update."
    # A server that was started and that nobody has connected to yet does not have it.
    if ! systemctl is-active -q ssh.service; then
        rm -rf /run/sshd
        echo "Nobody has connected to this machine yet."
    fi
    dpkg --install "$deb"
fi

[[ $(dpkg-query -W -f='${Status} ${Version}' sokmo-agent) == "install ok installed $version" ]] ||
    fail "The package is not fully installed: $(dpkg-query -W -f='${Status} ${Version}' sokmo-agent)"
answer=$(/usr/sbin/sokmo-agent version </dev/null)
echo "$answer"
[[ $(tail -n 1 <<<"$answer") == "sokmo-agent $version protocol "*" configured" ]] ||
    fail "The agent does not say that it is $version and configured."
grep -qx 'tuning_errors=0' <<<"$answer" || fail "The agent reports tuning errors: $(cat /var/lib/sokmo/tuning.json 2>/dev/null)"
visudo -cqOPf /etc/sudoers.d/sokmo || fail "sudo refuses the file of the package."
if ! diff <(echo "$sudo_before") <(sudo_says); then fail "sudo says something else than before the install."; fi
echo "sudo before and after: $sudo_before"
/usr/sbin/sshd -t || fail "SSH refuses its settings."

# The way the panel reaches it: this key, this account, and the one program it may start.
systemctl start ssh
login=(ssh -n -i "$work/key" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$work/known" sokmo@127.0.0.1)
answer=$("${login[@]}" sudo -n /usr/sbin/sokmo-agent version) || fail "The panel's account cannot start the agent."
[[ $(tail -n 1 <<<"$answer") == "sokmo-agent $version "* ]] || fail "The panel's account gets another answer: $answer"
failed=$(systemctl list-units --failed --plain --no-legend 'sokmo-*')
[[ -z $failed ]] || fail "A unit of the agent failed: $failed"
# shellcheck source=/dev/null
echo "sokmo-agent $version works on $(. /etc/os-release && echo "$PRETTY_NAME"), $(dpkg --print-architecture), as a $how install."
