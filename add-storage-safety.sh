#!/bin/bash
# Makes the storage of a Debian board that's already running safer when its power is cut, over
# SSH: what helios-firstboot does for a new card (helios-storage-setup). Run it once per board,
# with the owner's OK for each.
#
#   1. copies helios-storage-setup and helios-apt-lists-check (board/) to a temporary folder on
#      the board;
#   2. runs helios-storage-setup there with sudo (the password from --sudo-password-file on
#      stdin, never an argument): ordered mode for an ext4 root from the next boot, no commit=
#      on / in /etc/fstab (and commit=5 now), and the APT lists check before each of apt-daily's
#      updates, which it also runs once. The scripts go to /usr/local/sbin, and the temporary
#      folder is removed.
#
# Ordered mode takes effect when the board next boots; nothing restarts now.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)

usage() {
    cat <<USAGE
Usage: $0 --host USER@ADDRESS --record DIR [options]

  --host USER@ADDRESS the running board, for ssh and scp
  --record DIR        the board's provisioning record (provisioned/<thing>)
  --sudo-password-file FILE
                      the operator's sudo password on the board, sent to sudo -S on stdin
                      (default: the record's user-password)
  --ssh-option OPTION an ssh and scp -o option, such as HostKeyAlias=... (repeat as needed)
USAGE
}

die() {
    echo "add-storage-safety: $*" >&2
    exit 1
}

BOARD=
RECORD=
SUDO_PASSWORD=
SSH_OPTIONS=()

while [ $# -gt 0 ]; do
    case $1 in
        --host) BOARD=${2:?}; shift 2 ;;
        --record) RECORD=${2:?}; shift 2 ;;
        --sudo-password-file) SUDO_PASSWORD=${2:?}; shift 2 ;;
        --ssh-option) SSH_OPTIONS+=(-o "${2:?}"); shift 2 ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; die "unknown option: $1" ;;
    esac
done

[ -n "$BOARD" ] || { usage >&2; die "--host is required"; }
[ -n "$RECORD" ] || { usage >&2; die "--record is required"; }
[[ $BOARD =~ ^[a-z_][a-z0-9_-]*@[A-Za-z0-9.:-]+$ ]] || die "--host must be USER@ADDRESS"
[ -f "$RECORD/thing-name" ] || die "$RECORD isn't a provisioning record (no thing-name)"
THING=$(cat "$RECORD/thing-name")
[ -n "$SUDO_PASSWORD" ] || SUDO_PASSWORD=$RECORD/user-password
[ -f "$SUDO_PASSWORD" ] || die "no sudo password at $SUDO_PASSWORD (--sudo-password-file FILE)"

echo "== Copying the scripts to $BOARD"
remote=$(ssh "${SSH_OPTIONS[@]}" "$BOARD" 'mktemp -d /tmp/helios-storage.XXXXXXXX')
[[ $remote =~ ^/tmp/helios-storage\.[A-Za-z0-9]{8}$ ]] || die "unexpected folder on the board: $remote"
scp -q "${SSH_OPTIONS[@]}" "$HERE/board/helios-storage-setup" "$HERE/board/helios-apt-lists-check" \
    "$BOARD:$remote/"

echo "== Setting up the storage on $BOARD (sudo)"
# Runs as root on the board: installs both scripts, runs the setup, removes the folder.
# shellcheck disable=SC2016 # $1 is the remote sh -c script's own argument.
script='dir=$1
install -D -m 0755 "$dir/helios-apt-lists-check" /usr/local/sbin/helios-apt-lists-check \
    && install -D -m 0755 "$dir/helios-storage-setup" /usr/local/sbin/helios-storage-setup \
    && /usr/local/sbin/helios-storage-setup
status=$?; rm -rf "$dir"; exit $status'
command=$(printf '%q ' sudo -S -p '' -k sh -c "$script" sh "$remote")
# shellcheck disable=SC2029 # $command is built here on purpose, already quoted for the board.
if ! ssh "${SSH_OPTIONS[@]}" "$BOARD" "$command" <"$SUDO_PASSWORD"; then
    # shellcheck disable=SC2029
    ssh "${SSH_OPTIONS[@]}" "$BOARD" "rm -rf $(printf '%q' "$remote")" || true
    die "the setup on $BOARD failed; its output is above, and it can run again"
fi

cat <<DONE

== Done: $THING
If the setup removed journal_data_writeback, ordered mode applies from the board's next boot;
until then the root filesystem stays in writeback mode, though it now commits every 5 seconds.
The APT lists check runs before each of apt-daily's updates.
DONE
