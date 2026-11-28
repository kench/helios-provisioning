#!/bin/bash
# Adds the on-device console (LLD 13) to a Debian board that's already running, over SSH: what
# prepare-board.sh and helios-firstboot do for a new card. Run it once per board, with the
# owner's OK for each.
#
#   1. makes the board's console password (8 random lower-case letters and digits) in its
#      provisioning record (console-password, 0600), or uses the one already there, and its
#      Argon2id hash with helios web hash-password (from stdin). With --new-password it makes a
#      new one even so, and the board's [modules.web] password_hash is replaced;
#   2. copies helios-console-setup (board/), the console suite's public key and the
#      [modules.web] section (the hash, never the password) to a temporary folder on the board;
#   3. runs helios-console-setup there with sudo (the password from --sudo-password-file on
#      stdin, never an argument): the console's APT suite, avahi-daemon, libnss-mdns and
#      helios-console, the hostname helios-NAME, [modules.web] in /etc/helios/helios.toml, Avahi's
#      DNS-SD file, and a restart of Helios. It installs itself in /usr/local/sbin and removes
#      the temporary folder.
#
# The board's Helios must already have the web module (a release with it, from the stable
# suite); helios-console-setup checks. Changing the password restarts Helios, which signs
# everyone out of the console.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)

usage() {
    cat <<USAGE
Usage: $0 --host USER@ADDRESS --record DIR --console-name NAME [options]

  --host USER@ADDRESS the running board, for ssh and scp
  --record DIR        the board's provisioning record (provisioned/<thing>); its
                      console-password is made there, or used if it's there already
  --console-name NAME the board's short name (1 to 56 lower-case letters, digits and -): its
                      hostname becomes helios-NAME and its console http://helios-NAME.local:8080/
  --new-password      make a new console password even if the record has one, and replace the
                      board's hash; the record keeps it in console-password.new until the board
                      has it, then as console-password
  --sudo-password-file FILE
                      the operator's sudo password on the board, sent to sudo -S on stdin
                      (default: the record's user-password)
  --helios PATH       x86-64 helios built with --features module-web, for the hash (default:
                      helios on PATH)
  --ssh-option OPTION an ssh and scp -o option, such as HostKeyAlias=... (repeat as needed)
  --apt-url URL       the Helios APT repository (default: the HeliosCloud stack's AptRepositoryUrl)
  --apt-console-key FILE
                      the console suite's public key (default: keys/helios-console-archive-keyring.asc)
  --apt-console-fingerprint FPR
                      its expected fingerprint (default: the Helios console archive key)
USAGE
}

die() {
    echo "add-console: $*" >&2
    exit 1
}

BOARD=
RECORD=
CONSOLE_NAME=
SUDO_PASSWORD=
NEW_PASSWORD=false
HELIOS=helios
SSH_OPTIONS=()
APT_URL=https://d3uw6813xlr5jy.cloudfront.net
APT_CONSOLE_KEY=$HERE/keys/helios-console-archive-keyring.asc
APT_CONSOLE_FINGERPRINT=FCA901E105CA7CD0C1E7296BCF9ADD45AB532326

while [ $# -gt 0 ]; do
    case $1 in
        --host) BOARD=${2:?}; shift 2 ;;
        --record) RECORD=${2:?}; shift 2 ;;
        --console-name) CONSOLE_NAME=${2:?}; shift 2 ;;
        --sudo-password-file) SUDO_PASSWORD=${2:?}; shift 2 ;;
        --new-password) NEW_PASSWORD=true; shift ;;
        --helios) HELIOS=${2:?}; shift 2 ;;
        --ssh-option) SSH_OPTIONS+=(-o "${2:?}"); shift 2 ;;
        --apt-url) APT_URL=${2:?}; shift 2 ;;
        --apt-console-key) APT_CONSOLE_KEY=${2:?}; shift 2 ;;
        --apt-console-fingerprint) APT_CONSOLE_FINGERPRINT=${2:?}; shift 2 ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; die "unknown option: $1" ;;
    esac
done

# --- Checks, before anything is created -------------------------------------------------------

[ -n "$BOARD" ] || { usage >&2; die "--host is required"; }
[ -n "$RECORD" ] || { usage >&2; die "--record is required"; }
[ -n "$CONSOLE_NAME" ] || { usage >&2; die "--console-name is required"; }
[[ $BOARD =~ ^[a-z_][a-z0-9_-]*@[A-Za-z0-9.:-]+$ ]] || die "--host must be USER@ADDRESS"
# Helios's rule for [modules.web] name; the hostname helios-NAME stays within 63 characters.
[[ $CONSOLE_NAME =~ ^[a-z0-9]([a-z0-9-]{0,54}[a-z0-9])?$ ]] \
    || die "--console-name must be 1 to 56 lower-case letters, digits and -, not starting or ending with -"
[ -f "$RECORD/thing-name" ] || die "$RECORD isn't a provisioning record (no thing-name)"
THING=$(cat "$RECORD/thing-name")
[ -n "$SUDO_PASSWORD" ] || SUDO_PASSWORD=$RECORD/user-password
[ -f "$SUDO_PASSWORD" ] || die "no sudo password at $SUDO_PASSWORD (--sudo-password-file FILE)"
[[ $APT_URL =~ ^https:// ]] || die "--apt-url must be https://"
command -v "$HELIOS" >/dev/null || die "helios not found (--helios PATH)"
"$HELIOS" web hash-password --help >/dev/null 2>&1 \
    || die "$HELIOS has no web module (cargo build --release --features module-web)"
[ -f "$APT_CONSOLE_KEY" ] || die "no APT signing key at $APT_CONSOLE_KEY"
fpr=$(gpg --show-keys --with-colons "$APT_CONSOLE_KEY" 2>/dev/null | awk -F: '/^fpr/ { print $10; exit }')
[ "$fpr" = "$APT_CONSOLE_FINGERPRINT" ] \
    || die "$APT_CONSOLE_KEY has fingerprint ${fpr:-none}, not $APT_CONSOLE_FINGERPRINT"

# --- The password and what goes to the board, in tmpfs -----------------------------------------

WORK=$(mktemp -d /dev/shm/helios-console.XXXXXXXX)
trap 'rm -rf "$WORK"' EXIT
chmod 0700 "$WORK"
umask 077

# The password: 8 random lower-case letters and digits (owner, 2026-11-28). A new one for a
# board that has one already waits in console-password.new until the board has its hash.
password=$RECORD/console-password
replace=()
if $NEW_PASSWORD; then
    password=$RECORD/console-password.new
    echo "== Making a new console password in $password (until the board has it)"
    python3 -c 'import secrets,string;print("".join(secrets.choice(string.ascii_lowercase+string.digits) for _ in range(8)))' >"$password"
    replace=(--replace-password-hash)
elif [ -f "$password" ]; then
    echo "== Using the console password already in $RECORD"
else
    echo "== Making the console password in $password"
    python3 -c 'import secrets,string;print("".join(secrets.choice(string.ascii_lowercase+string.digits) for _ in range(8)))' >"$password"
fi
hash=$("$HELIOS" web hash-password --password-file - <"$password")
[[ $hash == "\$argon2id\$"* ]] || die "helios web hash-password didn't print a hash"

cp "$HERE/board/helios-console-setup" "$WORK/helios-console-setup"
gpg --dearmor <"$APT_CONSOLE_KEY" >"$WORK/helios-console-archive-keyring.gpg"
cat >"$WORK/web.toml" <<TOML
[modules.web]
# The Helios console on the local network, with no internet (LLD 13): http://helios-$CONSOLE_NAME.local:8080/
# (the board's hostname is helios-$CONSOLE_NAME). Plain HTTP, private and link-local addresses only.
# The device password is in the provisioning record (console-password); this is its hash.
# Added by add-console.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ).
enabled = true
name = "$CONSOLE_NAME"
listen = "0.0.0.0:8080"
password_hash = "$hash"
TOML

# --- The board ---------------------------------------------------------------------------------

echo "== Copying the setup to $BOARD"
remote=$(ssh "${SSH_OPTIONS[@]}" "$BOARD" 'mktemp -d /tmp/helios-console.XXXXXXXX')
[[ $remote =~ ^/tmp/helios-console\.[A-Za-z0-9]{8}$ ]] || die "unexpected folder on the board: $remote"
scp -q "${SSH_OPTIONS[@]}" "$WORK/helios-console-setup" "$WORK/helios-console-archive-keyring.gpg" \
    "$WORK/web.toml" "$BOARD:$remote/"

echo "== Setting up the console on $BOARD (sudo)"
# Runs as root on the board: installs helios-console-setup, runs it, removes the folder.
# Every value is checked above, and quoted again with %q for the remote shell.
# shellcheck disable=SC2016 # $1..$3 and $@ are the remote sh -c script's own arguments.
script='dir=$1 name=$2 url=$3; shift 3
install -D -m 0755 "$dir/helios-console-setup" /usr/local/sbin/helios-console-setup \
    && /usr/local/sbin/helios-console-setup --name "$name" --apt-url "$url" \
        --keyring "$dir/helios-console-archive-keyring.gpg" --web-config "$dir/web.toml" "$@"
status=$?; rm -rf "$dir"; exit $status'
command=$(printf '%q ' sudo -S -p '' -k sh -c "$script" sh "$remote" "$CONSOLE_NAME" "$APT_URL" \
    "${replace[@]}")
# shellcheck disable=SC2029 # $command is built here on purpose, already quoted for the board.
if ! ssh "${SSH_OPTIONS[@]}" "$BOARD" "$command" <"$SUDO_PASSWORD"; then
    # shellcheck disable=SC2029
    ssh "${SSH_OPTIONS[@]}" "$BOARD" "rm -rf $(printf '%q' "$remote")" || true
    $NEW_PASSWORD && echo "add-console: the board may or may not have the new password's hash; \
$password is that password, and $RECORD/console-password the one before" >&2
    die "the setup on $BOARD failed; its output is above, and it can run again"
fi
if $NEW_PASSWORD; then
    mv "$password" "$RECORD/console-password"
fi

cat <<DONE

== Done: $THING
Console: http://helios-$CONSOLE_NAME.local:8080/ on the board's network (private addresses only)
Record:  $RECORD/console-password (0600): the console's password
SSH:     the board's hostname is now helios-$CONSOLE_NAME
DONE
