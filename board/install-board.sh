#!/bin/sh
# The board's half of prepare-board-ssh.sh: runs on a Debian board that's already up (Raspberry
# Pi OS or Armbian), as root (sudo). prepare-board-ssh.sh copies this, the board/ scripts and the
# staged files over SSH into DIR, a folder of the SSH user's in tmpfs, and runs:
#
#   sudo sh install-board.sh DIR
#
# DIR holds stage/ (what prepare-board.sh would put in the card's /root/helios-provision:
# settings.env, the APT suites' keys, authorized_keys, tokens/, helios.toml, amazon-root-cas.pem),
# scripts/ (helios-firstboot, helios-console-setup, helios-storage-setup, helios-apt-lists-check,
# helios-firstboot.service) and SHA256SUMS for both. It checks them, installs them where
# prepare-board.sh would, removes DIR, and runs helios-firstboot.service, showing its log, until
# it finishes. The service retries on failure (every minute) until it's done.
set -eu

fail() {
    echo "install-board: $*" >&2
    exit 1
}

dir=${1:-}
if [ -z "$dir" ] || [ ! -d "$dir" ]; then
    fail "usage: install-board.sh DIR"
fi
[ "$(id -u)" = 0 ] || fail "run as root (sudo)"
case $dir in
    /dev/shm/helios-board.???????? | /run/user/*/helios-board.????????) ;;
    *) fail "unexpected folder $dir" ;;
esac
[ "$(stat -c %U "$dir")" = "${SUDO_USER:-}" ] || fail "$dir isn't the SSH user's"

stage=/root/helios-provision
# shellcheck disable=SC2329 # run by the EXIT trap below
cleanup() {
    status=$?
    # The stage holds the device key: never leave a copy in DIR.
    if [ -d "$dir" ]; then
        find "$dir" -type f -exec shred -u {} + 2>/dev/null || true
        rm -rf "$dir"
    fi
    exit "$status"
}
trap cleanup EXIT

if [ -e /etc/helios/helios.toml ] || [ -e "$stage" ]; then
    fail "this board already has Helios's identity (/etc/helios/helios.toml or $stage); re-provision it instead (README: Re-provisioning a board remotely)"
fi

echo "== Checking the copied files"
(cd "$dir" && sha256sum --quiet -c SHA256SUMS) || fail "the copied files don't match what was sent"
for file in settings.env authorized_keys helios.toml amazon-root-cas.pem \
    helios-archive-keyring.gpg helios-packages-archive-keyring.gpg helios-console-archive-keyring.gpg; do
    [ -s "$dir/stage/$file" ] || fail "the stage has no $file"
done
[ -d "$dir/stage/tokens" ] || fail "the stage has no tokens/"

echo "== Installing the first boot's setup"
install -d -m 0700 -o root -g root "$stage"
cp -r "$dir/stage/." "$stage/"
chown -R root:root "$stage"
chmod -R u=rwX,go= "$stage"
for script in helios-firstboot helios-console-setup helios-storage-setup helios-apt-lists-check; do
    install -D -m 0755 -o root -g root "$dir/scripts/$script" "/usr/local/sbin/$script"
done
install -D -m 0644 -o root -g root "$dir/scripts/helios-firstboot.service" \
    /etc/systemd/system/helios-firstboot.service
sync
find "$dir" -type f -exec shred -u {} +
rm -rf "$dir"

systemctl daemon-reload
systemctl enable helios-firstboot.service
echo "== Running helios-firstboot (it installs Helios from the APT repository: a few minutes)"
journalctl -fu helios-firstboot.service -n 0 -o cat &
follow=$!
status=0
systemctl start helios-firstboot.service || status=$?
sleep 2
kill "$follow" 2>/dev/null || true
if [ "$status" != 0 ]; then
    fail "helios-firstboot failed (its log is above); it tries again every minute: journalctl -fu helios-firstboot"
fi
[ ! -e "$stage" ] || fail "helios-firstboot finished but $stage is still there"
echo "installed; Helios is running"
