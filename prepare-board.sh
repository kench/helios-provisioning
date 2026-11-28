#!/bin/bash
# Prepares a freshly flashed SD card for a Helios Debian board (role transcoder), so it sets
# itself up on its first boot with no one logged in. Two kinds of card:
#
#   - Armbian (the Orange Pi 5 Plus): one ext4 partition, --rootfs;
#   - Raspberry Pi OS (the Raspberry Pi 5): its root filesystem, --rootfs, and its FAT boot
#     partition, --bootfs.
#
#   1. provisions the device on this computer (provision-device.sh --target board): SoftHSM2
#      token with the device key and certificate, helios.toml (with [modules.web] and the hash
#      of a new console password, kept in the record), registration with the bootstrap
#      service. The token is staged in tmpfs, never on this computer's disk;
#   2. writes the OS's first-boot setup for the operator's user, with a random password (kept
#      only in the provisioning record, for sudo) and US Pacific time:
#      - Armbian: its presets (/root/.not_logged_in_yet, docs.armbian.com/user-guide/autoconfig),
#        with a random root password nobody keeps and en_US.UTF-8;
#      - Raspberry Pi OS: a cloud-init NoCloud seed in the boot partition (user-data with the
#        user, the password's SHA-512 hash only and the SSH key; meta-data; network-config with
#        DHCP on eth0), and an empty ssh file there, which Raspberry Pi OS needs to start SSH;
#   3. stages the token, config, the operator's SSH key and the APT suites' signing keys in
#      /root/helios-provision (0700), and installs helios-firstboot, helios-console-setup,
#      helios-storage-setup, helios-apt-lists-check (board/) and the first boot's service.
#      Armbian starts it from /root/provisioning.sh after its own setup; on Raspberry Pi OS the
#      service is enabled on the card and runs after cloud-init;
#   4. at first boot, helios-firstboot makes the storage safer for power cuts (ordered mode,
#      no long commit interval, the APT lists check), adds the Helios APT repository, installs
#      helios and unattended-upgrades, installs the token and config, turns SSH to key-only with
#      no root login, sets up the on-device console (helios-console, Avahi, the hostname helios-NAME),
#      starts Helios, and shreds the staged files.
#
# Run it with the card's partitions mounted. Files on the card are written with sudo; everything
# else runs as you, with your AWS profile for the provisioning (AWS_PROFILE=helios-provisioning).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)

usage() {
    cat <<USAGE
Usage: $0 --rootfs DIR [--bootfs DIR] --role ROLE --mac MAC [--mac MAC ...] --user NAME
       --console-name NAME [options]

  --rootfs DIR        the card's root filesystem, mounted on this computer
  --bootfs DIR        Raspberry Pi OS: the card's boot partition (bootfs), mounted
  --role ROLE         transcoder (the only board role)
  --mac MAC           a built-in MAC address of the board (repeat for each adapter)
  --user NAME         the operator's login on the board (sudo, SSH key only)
  --ssh-key FILE      the operator's public SSH key (default: the first ED25519 key in ssh-agent)
  --console-name NAME the board's short name (1 to 56 lower-case letters, digits and -): its
                      hostname is helios-NAME and its console http://helios-NAME.local:8080/
  --apt-url URL       the Helios APT repository (default: the HeliosCloud stack's AptRepositoryUrl)
  --apt-key FILE      its stable suite's public key (default: keys/helios-archive-keyring.asc)
  --apt-fingerprint FPR
                      the key's expected fingerprint (default: the Helios APT archive key)
  --apt-packages-key FILE
                      the trixie suite's public key, for helios-packages (default:
                      keys/helios-packages-archive-keyring.asc)
  --apt-packages-fingerprint FPR
                      its expected fingerprint (default: the Helios packages archive key)
  --apt-console-key FILE
                      the console suite's public key, for helios-console (default:
                      keys/helios-console-archive-keyring.asc)
  --apt-console-fingerprint FPR
                      its expected fingerprint (default: the Helios console archive key)
  --replace           replace a staging directory already on the card
  --no-sudo           testing only: write the card's files without sudo (a fake rootfs you own)

Provisioning options passed to provision-device.sh: --out, --thing-name, --policy, --region,
--role-alias, --helios (built with --features module-web), --module, --pkcs11-provider,
--bootstrap-url, --gps-device, --no-register, --test-certificate.
USAGE
}

die() {
    echo "prepare-board: $*" >&2
    exit 1
}

ROOTFS=
BOOTFS=
ROLE=
MACS=()
OPERATOR=
SSH_KEY=
CONSOLE_NAME=
# The HeliosCloud stack's AptRepositoryUrl output, and the key the release workflow signs with.
APT_URL=https://d3uw6813xlr5jy.cloudfront.net
APT_KEY=$HERE/keys/helios-archive-keyring.asc
APT_FINGERPRINT=3C198366ACA31653AA13DE3F92830B57A7159C14
APT_PACKAGES_KEY=$HERE/keys/helios-packages-archive-keyring.asc
APT_PACKAGES_FINGERPRINT=328F19E1F0AAA7B143E1017F7135FAE9F8FE4181
APT_CONSOLE_KEY=$HERE/keys/helios-console-archive-keyring.asc
APT_CONSOLE_FINGERPRINT=FCA901E105CA7CD0C1E7296BCF9ADD45AB532326
REPLACE=false
SUDO=sudo
PASS=()
OUT=
THING=

while [ $# -gt 0 ]; do
    case $1 in
        --rootfs) ROOTFS=${2:?}; shift 2 ;;
        --bootfs) BOOTFS=${2:?}; shift 2 ;;
        --role) ROLE=${2:?}; shift 2 ;;
        --mac) MACS+=("${2:?}"); shift 2 ;;
        --user) OPERATOR=${2:?}; shift 2 ;;
        --ssh-key) SSH_KEY=${2:?}; shift 2 ;;
        --console-name) CONSOLE_NAME=${2:?}; shift 2 ;;
        --apt-url) APT_URL=${2:?}; shift 2 ;;
        --apt-key) APT_KEY=${2:?}; shift 2 ;;
        --apt-fingerprint) APT_FINGERPRINT=${2:?}; shift 2 ;;
        --apt-packages-key) APT_PACKAGES_KEY=${2:?}; shift 2 ;;
        --apt-packages-fingerprint) APT_PACKAGES_FINGERPRINT=${2:?}; shift 2 ;;
        --apt-console-key) APT_CONSOLE_KEY=${2:?}; shift 2 ;;
        --apt-console-fingerprint) APT_CONSOLE_FINGERPRINT=${2:?}; shift 2 ;;
        --replace) REPLACE=true; shift ;;
        --no-sudo) SUDO=; shift ;;
        --out) OUT=${2:?}; shift 2 ;;
        --thing-name) THING=${2:?}; shift 2 ;;
        --policy | --region | --role-alias | --helios | --module | --pkcs11-provider \
            | --bootstrap-url | --gps-device)
            PASS+=("$1" "${2:?}"); shift 2 ;;
        --no-register | --test-certificate) PASS+=("$1"); shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; die "unknown option: $1" ;;
    esac
done

# --- Checks, before anything is created -------------------------------------------------------

[ -n "$ROOTFS" ] || { usage >&2; die "--rootfs is required"; }
[ -n "$OPERATOR" ] || { usage >&2; die "--user is required"; }
[[ $OPERATOR =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || die "not a valid user name: $OPERATOR"
[ -n "$CONSOLE_NAME" ] || { usage >&2; die "--console-name is required"; }
# Helios's rule for [modules.web] name; the hostname helios-NAME stays within 63 characters.
[[ $CONSOLE_NAME =~ ^[a-z0-9]([a-z0-9-]{0,54}[a-z0-9])?$ ]] \
    || die "--console-name must be 1 to 56 lower-case letters, digits and -, not starting or ending with -"
HOST=helios-$CONSOLE_NAME
case $ROLE in
    transcoder) ;;
    *) usage >&2; die "--role must be transcoder" ;;
esac
if [ -f "$ROOTFS/etc/armbian-release" ]; then
    OS=armbian
    [ -z "$BOOTFS" ] || die "--bootfs is for Raspberry Pi OS; an Armbian card has one partition"
    # /root is 0700 on a real card, so this check needs sudo too.
    $SUDO test -e "$ROOTFS/root/.not_logged_in_yet" \
        || die "$ROOTFS has already been booted (no /root/.not_logged_in_yet); flash it again"
elif [ -f "$ROOTFS/etc/rpi-issue" ]; then
    OS=raspios
    [ -n "$BOOTFS" ] || die "a Raspberry Pi OS card needs --bootfs (its boot partition) too"
    if [ ! -f "$BOOTFS/config.txt" ] || [ ! -f "$BOOTFS/cmdline.txt" ]; then
        die "$BOOTFS isn't a Raspberry Pi boot partition (no config.txt or cmdline.txt)"
    fi
    [ -e "$ROOTFS/usr/bin/cloud-init" ] \
        || die "$ROOTFS has no cloud-init (Raspberry Pi OS before Trixie?)"
    # cloud-init keeps its state here once it has run.
    ! $SUDO test -e "$ROOTFS/var/lib/cloud/instance" \
        || die "$ROOTFS has already been booted (cloud-init has run); flash it again"
else
    die "$ROOTFS doesn't look like an Armbian or Raspberry Pi OS root filesystem"
fi
if $SUDO test -e "$ROOTFS/root/helios-provision"; then
    $REPLACE || die "$ROOTFS already has /root/helios-provision; use --replace"
fi

if [ -z "$SSH_KEY" ]; then
    key=$(ssh-add -L 2>/dev/null | awk '$1 == "ssh-ed25519" { print; exit }')
    [ -n "$key" ] || die "no --ssh-key and no ED25519 key in ssh-agent"
else
    [ -f "$SSH_KEY" ] || die "no SSH key at $SSH_KEY"
    key=$(head -1 "$SSH_KEY")
fi
[[ $key =~ ^(ssh-ed25519|ecdsa-sha2-nistp[0-9]+|ssh-rsa)\  ]] || die "not a public SSH key: $key"

# The three suites' keys: stable (Helios), trixie (helios-packages) and console (helios-console).
check_key() {
    [ -f "$1" ] || die "no APT signing key at $1"
    fpr=$(gpg --show-keys --with-colons "$1" 2>/dev/null | awk -F: '/^fpr/ { print $10; exit }')
    [ "$fpr" = "$2" ] || die "$1 has fingerprint ${fpr:-none}, not $2"
}
check_key "$APT_KEY" "$APT_FINGERPRINT"
check_key "$APT_PACKAGES_KEY" "$APT_PACKAGES_FINGERPRINT"
check_key "$APT_CONSOLE_KEY" "$APT_CONSOLE_FINGERPRINT"
[[ $APT_URL =~ ^https:// ]] || die "--apt-url must be https://"

# --- Provisioning, into tmpfs ------------------------------------------------------------------

WORK=$(mktemp -d /dev/shm/helios-board.XXXXXXXX)
trap 'rm -rf "$WORK"' EXIT
chmod 0700 "$WORK"
umask 077
mkdir "$WORK/stage"

if [ -z "$THING" ]; then
    THING=$(python3 -c 'import os,time;n=(int(time.time()*1000)<<80)|int.from_bytes(os.urandom(10),"big");a="0123456789ABCDEFGHJKMNPQRSTVWXYZ";print("t-"+"".join(a[(n>>(5*i))&31] for i in range(25,-1,-1)))')
fi
[ -n "$OUT" ] || OUT=./provisioned/$THING

mac_args=()
for mac in "${MACS[@]}"; do mac_args+=(--mac "$mac"); done
"$HERE/provision-device.sh" --target board --stage "$WORK/stage" --role "$ROLE" \
    "${mac_args[@]}" --console-name "$CONSOLE_NAME" --thing-name "$THING" --out "$OUT" "${PASS[@]}"

# --- What the board needs at first boot --------------------------------------------------------

S=$WORK/stage
printf '%s\n' "$key" >"$S/authorized_keys"
gpg --dearmor <"$APT_KEY" >"$S/helios-archive-keyring.gpg"
gpg --dearmor <"$APT_PACKAGES_KEY" >"$S/helios-packages-archive-keyring.gpg"
gpg --dearmor <"$APT_CONSOLE_KEY" >"$S/helios-console-archive-keyring.gpg"
cat >"$S/settings.env" <<ENV
HELIOS_USER=$OPERATOR
HELIOS_CONSOLE_NAME=$CONSOLE_NAME
APT_URL=$APT_URL
ENV

# The operator's sudo password: random hex, kept in the record (SSH is key-only).
USER_PASSWORD=$(openssl rand -hex 16)
printf '%s\n' "$USER_PASSWORD" >"$OUT/user-password"

if [ "$OS" = armbian ]; then
    # Armbian's presets. Root's password isn't kept: helios-firstboot locks root.
    cat >"$WORK/not_logged_in_yet" <<PRESET
# Written by prepare-board.sh for $THING. Armbian's first-boot presets
# (docs.armbian.com/user-guide/autoconfig); provisioning.sh removes this file.
PRESET_NET_CHANGE_DEFAULTS="0"
PRESET_CONNECT_WIRELESS="n"
SET_LANG_BASED_ON_LOCATION="n"
PRESET_LOCALE="en_US.UTF-8"
PRESET_TIMEZONE="America/Los_Angeles"
PRESET_ROOT_PASSWORD="$(openssl rand -hex 16)"
PRESET_USER_NAME="$OPERATOR"
PRESET_USER_PASSWORD="$USER_PASSWORD"
PRESET_DEFAULT_REALNAME="$OPERATOR"
PRESET_USER_SHELL="bash"
PRESET
else
    # cloud-init's NoCloud seed, read from the boot partition (Raspberry Pi OS's
    # 99_raspberry-pi.cfg). Only the password's hash goes on the card.
    hash=$(openssl passwd -6 -stdin <"$OUT/user-password")
    mkdir "$WORK/seed"
    cat >"$WORK/seed/user-data" <<SEED
#cloud-config
# Written by prepare-board.sh for $THING: the operator's login. helios-firstboot does the rest.
hostname: $HOST
manage_etc_hosts: true
timezone: America/Los_Angeles
disable_root: true
ssh_pwauth: false
users:
  - name: $OPERATOR
    shell: /bin/bash
    groups: [adm, sudo, video, audio, plugdev, netdev, dialout]
    lock_passwd: false
    hashed_passwd: "$hash"
    ssh_authorized_keys:
      - $key
SEED
    printf 'instance-id: %s\nlocal-hostname: %s\n' "$THING" "$HOST" >"$WORK/seed/meta-data"
    cat >"$WORK/seed/network-config" <<SEED
network:
  version: 2
  ethernets:
    eth0:
      dhcp4: true
      dhcp6: true
      optional: true
SEED
fi

# --- The card ----------------------------------------------------------------------------------

echo "== Writing to $ROOTFS"
owner=()
[ -n "$SUDO" ] && owner=(-o root -g root)
$SUDO rm -rf "$ROOTFS/root/helios-provision"
$SUDO install -d -m 0700 "${owner[@]}" "$ROOTFS/root/helios-provision"
$SUDO cp -r "$S/." "$ROOTFS/root/helios-provision/"
[ -n "$SUDO" ] && $SUDO chown -R root:root "$ROOTFS/root/helios-provision"
$SUDO chmod -R u=rwX,go= "$ROOTFS/root/helios-provision"
for script in helios-firstboot helios-console-setup helios-storage-setup helios-apt-lists-check; do
    $SUDO install -D -m 0755 "${owner[@]}" "$HERE/board/$script" "$ROOTFS/usr/local/sbin/$script"
done
$SUDO install -D -m 0644 "${owner[@]}" "$HERE/board/helios-firstboot.service" \
    "$ROOTFS/etc/systemd/system/helios-firstboot.service"
if [ "$OS" = armbian ]; then
    $SUDO install -m 0600 "${owner[@]}" "$WORK/not_logged_in_yet" "$ROOTFS/root/.not_logged_in_yet"
    $SUDO install -m 0700 "${owner[@]}" "$HERE/board/provisioning.sh" "$ROOTFS/root/provisioning.sh"
else
    # Enabled on the card, as systemctl enable would: it starts at first boot, after cloud-init.
    $SUDO install -d -m 0755 "${owner[@]}" "$ROOTFS/etc/systemd/system/multi-user.target.wants"
    $SUDO ln -sfn /etc/systemd/system/helios-firstboot.service \
        "$ROOTFS/etc/systemd/system/multi-user.target.wants/helios-firstboot.service"
    echo "== Writing the cloud-init seed to $BOOTFS"
    for f in user-data meta-data network-config; do
        $SUDO cp "$WORK/seed/$f" "$BOOTFS/$f"
    done
    $SUDO touch "$BOOTFS/ssh"
fi
sync
$SUDO diff -r "$S" "$ROOTFS/root/helios-provision" >/dev/null || die "the staged copy on the card differs"

cat <<DONE

== Done: $THING ($ROLE) on $ROOTFS
Board:   $OS: user $OPERATOR (SSH key only), hostname $HOST, US Pacific time
Console: http://$HOST.local:8080/ on the board's network (private addresses only)
Record:  $OUT (user-password: $OPERATOR's sudo password; console-password: the console's; 0600)
Next:    unmount the card, boot the board on Ethernet, and follow its first boot with
         ssh $OPERATOR@<board> journalctl -fu helios-firstboot
The board installs Helios and helios-console from $APT_URL, so releases of both (Helios with
the web module) must be published first.
DONE
