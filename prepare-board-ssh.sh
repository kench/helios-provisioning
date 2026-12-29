#!/bin/bash
# Provisions a Debian board that's already running (Raspberry Pi OS or Armbian, Trixie, arm64)
# over SSH, for a board nobody can reach in person: what prepare-board.sh does for a fresh SD
# card, sent over SSH to the running board instead.
#
#   1. over SSH (no sudo), checks the board: its OS, that Helios isn't on it yet, that you logged
#      in with a key, and reads its built-in MAC addresses (--mac replaces them);
#   2. provisions the device on this computer (provision-device.sh --target board), as
#      prepare-board.sh does: the SoftHSM2 token with the device key and certificate, helios.toml
#      with [modules.web] and a new console password's hash (kept in the record), and the
#      registration with the bootstrap service. The token is staged in tmpfs here;
#   3. sends the stage (the token, config, the APT suites' keys, settings.env and authorized_keys)
#      and the board/ scripts over SSH's stdin to a tmpfs folder of yours on the board, with
#      their SHA-256 sums;
#   4. runs board/install-board.sh there with sudo (it asks for your password on the board): it
#      checks the sums, installs the files where prepare-board.sh would put them on the card,
#      shreds the copy, and runs helios-firstboot.service, showing its log, until it's done.
#      That's the SD card's first boot: storage safety, the APT repository, Helios, the token and
#      config, key-only SSH with no root login, the console (hostname helios-NAME), Helios started.
#
# The SSH user becomes the board's operator (HELIOS_USER). helios-firstboot turns SSH to key-only:
# so you aren't locked out, the board's authorized_keys stays as it is, plus your key if it's
# missing, and the script stops unless you're logged in with a key. Your password on the board
# stays as it was (it isn't in the record); the time zone and the network are left alone.
#
# Needs what provision-device.sh needs (an x86-64 helios built with --features module-web, the
# AWS CLI with AWS_PROFILE=helios-provisioning, ...), gpg, and SSH to the board as a user who can
# sudo. --check stops after step 1: nothing is created.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)

usage() {
    cat <<USAGE
Usage: $0 --host USER@BOARD --console-name NAME [--mac MAC ...] [options]

  --host USER@BOARD   the board, for ssh: its operator, who can sudo (logged in with a key)
  --console-name NAME the board's short name (1 to 56 lower-case letters, digits and -): its
                      hostname becomes helios-NAME and its console http://helios-NAME.local:8080/
  --mac MAC           a built-in MAC address of the board (repeat for each adapter; default: read
                      from the board's built-in Ethernet and Wi-Fi)
  --ssh-key FILE      a public SSH key to add to the operator's authorized_keys (default: the
                      first ED25519 key in ssh-agent, if any)
  --ssh-option OPTION an ssh -o option, such as HostKeyAlias=... (repeat as needed)
  --check             only check the board; create nothing
  --apt-url URL       the Helios APT repository (default: the HeliosCloud stack's AptRepositoryUrl)

Provisioning options passed to provision-device.sh: --out, --thing-name, --policy, --region,
--role-alias, --helios (built with --features module-web), --module, --pkcs11-provider,
--bootstrap-url, --gps-device, --no-register.
USAGE
}

die() {
    echo "prepare-board-ssh: $*" >&2
    exit 1
}

BOARD=
CONSOLE_NAME=
MACS=()
SSH_KEY=
SSH_OPTIONS=()
CHECK=false
# As in prepare-board.sh: the HeliosCloud stack's AptRepositoryUrl and the suites' keys.
APT_URL=https://d3uw6813xlr5jy.cloudfront.net
APT_KEYS=(
    "$HERE/keys/helios-archive-keyring.asc 3C198366ACA31653AA13DE3F92830B57A7159C14 helios-archive-keyring.gpg"
    "$HERE/keys/helios-packages-archive-keyring.asc 328F19E1F0AAA7B143E1017F7135FAE9F8FE4181 helios-packages-archive-keyring.gpg"
    "$HERE/keys/helios-console-archive-keyring.asc FCA901E105CA7CD0C1E7296BCF9ADD45AB532326 helios-console-archive-keyring.gpg"
)
PASS=()
OUT=
THING=

while [ $# -gt 0 ]; do
    case $1 in
        --host) BOARD=${2:?}; shift 2 ;;
        --console-name) CONSOLE_NAME=${2:?}; shift 2 ;;
        --mac) MACS+=("$(echo "${2:?}" | tr 'A-F-' 'a-f:')"); shift 2 ;;
        --ssh-key) SSH_KEY=${2:?}; shift 2 ;;
        --ssh-option) SSH_OPTIONS+=(-o "${2:?}"); shift 2 ;;
        --check) CHECK=true; shift ;;
        --apt-url) APT_URL=${2:?}; shift 2 ;;
        --out) OUT=${2:?}; shift 2 ;;
        --thing-name) THING=${2:?}; shift 2 ;;
        --policy | --region | --role-alias | --helios | --module | --pkcs11-provider \
            | --bootstrap-url | --gps-device)
            PASS+=("$1" "${2:?}"); shift 2 ;;
        --no-register) PASS+=("$1"); shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; die "unknown option: $1" ;;
    esac
done

# --- Checks, before anything is created -------------------------------------------------------

[ -n "$BOARD" ] || { usage >&2; die "--host is required"; }
[[ $BOARD =~ ^([a-z][a-z0-9_-]{0,31})@[A-Za-z0-9.:_-]+$ ]] || die "--host must be USER@ADDRESS: $BOARD"
OPERATOR=${BASH_REMATCH[1]}
[ -n "$CONSOLE_NAME" ] || { usage >&2; die "--console-name is required"; }
[[ $CONSOLE_NAME =~ ^[a-z0-9]([a-z0-9-]{0,54}[a-z0-9])?$ ]] \
    || die "--console-name must be 1 to 56 lower-case letters, digits and -, not starting or ending with -"
[[ $APT_URL =~ ^https://[^[:space:]]+$ ]] || die "--apt-url must be https://"
for tool in ssh tar gpg sha256sum python3; do
    command -v "$tool" >/dev/null || die "$tool not found"
done
for entry in "${APT_KEYS[@]}"; do
    read -r file want _ <<<"$entry"
    [ -f "$file" ] || die "no APT signing key at $file"
    fpr=$(gpg --show-keys --with-colons "$file" 2>/dev/null | awk -F: '/^fpr/ { print $10; exit }')
    [ "$fpr" = "$want" ] || die "$file has fingerprint ${fpr:-none}, not $want"
done

key=
if [ -n "$SSH_KEY" ]; then
    [ -f "$SSH_KEY" ] || die "no SSH key at $SSH_KEY"
    key=$(head -1 "$SSH_KEY")
else
    key=$(ssh-add -L 2>/dev/null | awk '$1 == "ssh-ed25519" { print; exit }' || true)
fi
if [ -n "$key" ]; then
    [[ $key =~ ^(ssh-ed25519|ecdsa-sha2-nistp[0-9]+|ssh-rsa)\  ]] || die "not a public SSH key: $key"
fi

board_ssh() {
    # shellcheck disable=SC2029 # the callers pass the board's commands, quoted for it
    ssh ${SSH_OPTIONS[@]+"${SSH_OPTIONS[@]}"} "$@"
}

echo "== Checking $BOARD"
# BatchMode: no password prompt, so this only works when you log in with a key, which is all
# that's left once helios-firstboot turns SSH to key-only.
# shellcheck disable=SC2016 # runs on the board
facts=$(board_ssh -o BatchMode=yes "$BOARD" '. /etc/os-release
if [ -f /etc/rpi-issue ]; then echo "os raspios"; elif [ -f /etc/armbian-release ]; then echo "os armbian"; fi
echo "codename $VERSION_CODENAME"
echo "arch $(dpkg --print-architecture)"
[ -e /etc/helios/helios.toml ] && echo provisioned
dpkg-query -W -f "\${Status}\n" helios 2>/dev/null | grep -q "install ok installed" && echo helios-installed
command -v sudo >/dev/null && id -nG | tr " " "\n" | grep -qx sudo && echo sudoer
[ -d /run/systemd/system ] && echo systemd
[ -w /dev/shm ] && echo shm
for i in /sys/class/net/*; do
    n=${i##*/}
    # Built-in adapters only: a device on the board itself, not virtual or USB.
    [ -e "$i/device" ] || continue
    case $(readlink -f "$i/device") in */usb*) continue ;; esac
    echo "mac $n $(cat "$i/address")"
done
echo "keys-begin"
cat ~/.ssh/authorized_keys 2>/dev/null
echo "keys-end"
exit 0') || die "can't log in to $BOARD with an SSH key (ssh -o BatchMode=yes)"

fact() { awk -v k="$1" '$1 == k { print $2; exit }' <<<"$facts"; }
has() { grep -qx "$1" <<<"$facts"; }
OS=$(fact os)
case $OS in
    raspios | armbian) ;;
    *) die "$BOARD runs neither Raspberry Pi OS nor Armbian" ;;
esac
[ "$(fact codename)" = trixie ] || die "$BOARD runs Debian $(fact codename), not trixie"
[ "$(fact arch)" = arm64 ] || die "$BOARD is $(fact arch), not arm64"
! has provisioned || die "$BOARD already has /etc/helios/helios.toml; re-provision it instead (README: Re-provisioning a board remotely)"
! has helios-installed || die "$BOARD already has the helios package; this script is for a board without Helios"
has sudoer || die "$OPERATOR can't sudo on $BOARD (not in the sudo group)"
has systemd || die "$BOARD isn't running systemd"
has shm || die "$BOARD has no /dev/shm to stage the token in"

FOUND_MACS=()
PORTS=()
while read -r word port mac; do
    if [ "$word" = mac ] && [[ $mac =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] && [ "$mac" != 00:00:00:00:00:00 ]; then
        PORTS+=("$port")
        FOUND_MACS+=("$mac")
    fi
done <<<"$facts"
[ ${#MACS[@]} -gt 0 ] || MACS=(${FOUND_MACS[@]+"${FOUND_MACS[@]}"})
[ ${#MACS[@]} -gt 0 ] || die "found no built-in network adapters on $BOARD; give --mac"
for mac in "${MACS[@]}"; do
    [[ $mac =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] || die "not a MAC address: $mac"
done
[ ${#MACS[@]} -le 8 ] || die "at most 8 MAC addresses (give the board's with --mac)"

# The operator's authorized_keys after helios-firstboot: what's there now, plus your key.
current_keys=$(sed -n '/^keys-begin$/,/^keys-end$/p' <<<"$facts" | sed '1d;$d')
grep -qE '^[^#[:space:]]' <<<"$current_keys" \
    || [ -n "$key" ] || die "$OPERATOR has no authorized_keys on $BOARD and no key to add (--ssh-key)"
authorized_keys=$current_keys
if [ -n "$key" ]; then
    key_body=$(awk '{ print $2 }' <<<"$key")
    if ! grep -qF -- "$key_body" <<<"$current_keys"; then
        authorized_keys=$(printf '%s\n%s' "$current_keys" "$key" | sed '/^$/d')
        echo "adding your key to $OPERATOR's authorized_keys"
    fi
fi

cat <<FACTS
Board:   $OS (trixie, arm64), operator $OPERATOR (sudo), no Helios yet
Adapters: ${PORTS[*]:-none found}; MAC addresses to register: ${MACS[*]}
Keys:    $(grep -cE '^[^#[:space:]]' <<<"$authorized_keys") in $OPERATOR's authorized_keys afterwards (SSH becomes key-only)
FACTS
if $CHECK; then
    echo "--check: nothing created"
    exit 0
fi

# --- Provisioning, into tmpfs ------------------------------------------------------------------

WORK=$(mktemp -d /dev/shm/helios-board.XXXXXXXX)
REMOTE=
# shellcheck disable=SC2329 # run by the EXIT trap below
cleanup() {
    find "$WORK" -type f -exec shred -u {} + 2>/dev/null || true
    rm -rf "$WORK"
    if [ -n "$REMOTE" ]; then
        board_ssh "$BOARD" "find $(printf '%q' "$REMOTE") -type f -exec shred -u {} + 2>/dev/null; rm -rf $(printf '%q' "$REMOTE")" \
            2>/dev/null || true
    fi
}
trap cleanup EXIT
chmod 0700 "$WORK"
umask 077
mkdir -p "$WORK/send/stage" "$WORK/send/scripts"
S=$WORK/send/stage

if [ -z "$THING" ]; then
    THING=$(python3 -I -c 'import os,time;n=(int(time.time()*1000)<<80)|int.from_bytes(os.urandom(10),"big");a="0123456789ABCDEFGHJKMNPQRSTVWXYZ";print("t-"+"".join(a[(n>>(5*i))&31] for i in range(25,-1,-1)))')
fi
[ -n "$OUT" ] || OUT=./provisioned/$THING

mac_args=()
for mac in "${MACS[@]}"; do mac_args+=(--mac "$mac"); done
"$HERE/provision-device.sh" --target board --stage "$S" --role transcoder \
    "${mac_args[@]}" --console-name "$CONSOLE_NAME" --thing-name "$THING" --out "$OUT" \
    ${PASS[@]+"${PASS[@]}"}

printf '%s\n' "$authorized_keys" >"$S/authorized_keys"
for entry in "${APT_KEYS[@]}"; do
    read -r file _ name <<<"$entry"
    gpg --dearmor <"$file" >"$S/$name"
done
cat >"$S/settings.env" <<ENV
HELIOS_USER=$OPERATOR
HELIOS_CONSOLE_NAME=$CONSOLE_NAME
APT_URL=$APT_URL
ENV
for script in helios-firstboot helios-console-setup helios-storage-setup helios-apt-lists-check \
    helios-firstboot.service install-board.sh; do
    cp "$HERE/board/$script" "$WORK/send/scripts/$script"
done
(cd "$WORK/send" && find stage scripts -type f -print0 | sort -z | xargs -0 sha256sum >SHA256SUMS)

# --- The board ---------------------------------------------------------------------------------

echo "== Copying the stage to $BOARD (tmpfs)"
# shellcheck disable=SC2016 # runs on the board
REMOTE=$(tar -C "$WORK/send" -cf - . | board_ssh "$BOARD" 'umask 077
dir=$(mktemp -d /dev/shm/helios-board.XXXXXXXX) && tar -C "$dir" -xf - && echo "$dir"') \
    || die "copying to $BOARD failed. AWS IoT and the bootstrap service have $THING (record: $OUT)"
[[ $REMOTE =~ ^/dev/shm/helios-board\.[A-Za-z0-9]{8}$ ]] || die "unexpected folder on the board: $REMOTE"

echo "== On $BOARD: installing and running the first boot's setup (sudo asks for your password)"
command=$(printf '%q ' sudo sh "$REMOTE/scripts/install-board.sh" "$REMOTE")
if ! board_ssh -t "$BOARD" "$command"; then
    die "the setup on $BOARD didn't finish (its output is above). If helios-firstboot started, it
retries every minute: ssh $BOARD journalctl -fu helios-firstboot. Record: $OUT"
fi
# install-board.sh removed the folder.
REMOTE=

cat <<DONE

== Done: $THING (transcoder) on $BOARD
Board:   $OS: operator $OPERATOR (SSH key only), hostname helios-$CONSOLE_NAME
Console: http://helios-$CONSOLE_NAME.local:8080/ on the board's network (private addresses only)
Record:  $OUT (console-password: the console's, 0600)
DONE
