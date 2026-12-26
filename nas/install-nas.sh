#!/bin/sh
# The NAS's half of prepare-nas.sh: runs on a Synology NAS with the Helios package, as root
# (sudo), in two steps. prepare-nas.sh copies this and its inputs over SSH into DIR, a folder of
# the SSH user's in tmpfs, and runs:
#
#   sh install-nas.sh keygen DIR THING [--replace]
#       DIR holds pin, so-pin and console-password. Stops the package, and as the package user
#       (helios), with the package's Helios and SoftHSM: creates the token "helios" in
#       /var/packages/helios/var/tokens, generates the device key there with a certification
#       request for CN=THING, creates the PIN-less challenge key, and hashes the console
#       password. Writes csr.pem, challenge-key.pub.pem and console-hash to DIR/out, for the SSH
#       user. The device key never leaves the NAS. --replace replaces an identity the NAS
#       already has (kept aside until the install step finishes).
#
#   sh install-nas.sh install DIR THING
#       DIR/in holds certificate.pem (from AWS IoT), helios.toml and amazon-root-cas.pem.
#       Stores the certificate on the token, installs the config and root CAs in
#       /var/packages/helios/etc, checks the identity (helios provision verify), starts the
#       package, and removes its folders.
#
# PINs only ever sit in files in tmpfs folders that are the SSH user's or the package user's
# alone, and are removed at the end of each step (the user PIN after the install step).
set -eu

fail() {
    echo "install-nas: $*" >&2
    exit 1
}

step=${1:-}
dir=${2:-}
thing=${3:-}
replace=${4:-}
case $step in keygen | install) ;; *) fail "usage: install-nas.sh keygen|install DIR THING [--replace]" ;; esac
[ -d "$dir" ] || fail "no folder $dir"
case $thing in t-*) ;; *) fail "not a thing name: $thing" ;; esac
[ "$(id -u)" = 0 ] || fail "run as root (sudo)"
user=${SUDO_USER:-}
[ -n "$user" ] || fail "run with sudo, so the outputs go to your user"

pkg=/var/packages/helios
target=$(readlink -f "$pkg/target")
etc=$(readlink -f "$pkg/etc")
var=$(readlink -f "$pkg/var")
[ -x "$target/bin/helios" ] || fail "the Helios package isn't installed (Package Center > Manual Install)"
if [ ! -d "$etc" ] || [ ! -d "$var" ]; then
    fail "the package's etc and var folders are missing: reinstall it"
fi
[ -f "$etc/softhsm2.conf" ] || fail "$etc/softhsm2.conf is missing: reinstall the package"
id helios >/dev/null 2>&1 || fail "the package user helios doesn't exist"
synopkg=$(command -v synopkg || echo /usr/syno/bin/synopkg)
[ -x "$synopkg" ] || fail "synopkg not found"
"$target/bin/helios" provision device-key --help >/dev/null 2>&1 \
    || fail "the package's Helios has no 'provision device-key': install a newer package"

module=$target/softhsm2/lib/libsofthsm2.so
# The package user's helios, with the package's SoftHSM config.
as_helios() {
    sudo -u helios env SOFTHSM2_CONF="$etc/softhsm2.conf" "$target/bin/helios" "$@"
}
provision() {
    as_helios provision --module "$module" --token-label helios --pin-file "$work/pin" "$@"
}

# The package user's working folder, in the same tmpfs as DIR. Its path is kept in DIR/work,
# a root-owned file, and checked before each use.
work_of() {
    work=$(cat "$dir/work" 2>/dev/null || true)
    case $work in
        /dev/shm/helios-nas-work.???????? | /tmp/helios-nas-work.????????) ;;
        *) fail "no working folder from the keygen step: run prepare-nas.sh again" ;;
    esac
    if [ ! -d "$work" ] || [ "$(stat -c %U "$work")" != helios ]; then
        fail "bad working folder $work"
    fi
}

restore_old_identity() {
    if [ -d "$var/tokens.old" ]; then
        rm -rf "$var/tokens"
        mv "$var/tokens.old" "$var/tokens"
        if [ -f "$etc/helios.toml.old" ]; then
            mv "$etc/helios.toml.old" "$etc/helios.toml"
        fi
        echo "install-nas: put the NAS's earlier identity back" >&2
    fi
}

if [ "$step" = keygen ]; then
    for file in pin so-pin console-password; do
        [ -f "$dir/$file" ] || fail "$dir has no $file"
    done
    if [ -e "$etc/helios.toml" ] || [ -n "$(ls -A "$var/tokens" 2>/dev/null)" ]; then
        [ "$replace" = --replace ] \
            || fail "this NAS already has an identity ($etc/helios.toml or $var/tokens); --replace replaces it"
    fi

    echo "== Stopping the package"
    "$synopkg" stop helios >/dev/null 2>&1 || true

    tmpfs=$(dirname "$dir")
    work=$(mktemp -d "$tmpfs/helios-nas-work.XXXXXXXX")
    chown helios:helios "$work"
    chmod 0700 "$work"
    printf '%s\n' "$work" >"$dir/work"
    # shellcheck disable=SC2329 # run by the EXIT trap below
    cleanup() {
        status=$?
        if [ "$status" != 0 ]; then
            rm -rf "$work" "$dir/work"
            restore_old_identity
        fi
        rm -f "$dir/pin" "$dir/so-pin" "$dir/console-password"
        exit "$status"
    }
    trap cleanup EXIT
    for file in pin so-pin console-password; do
        cp "$dir/$file" "$work/$file"
        chown helios:helios "$work/$file"
        chmod 0600 "$work/$file"
    done

    if [ -n "$(ls -A "$var/tokens" 2>/dev/null)" ]; then
        rm -rf "$var/tokens.old" "$etc/helios.toml.old"
        mv "$var/tokens" "$var/tokens.old"
        if [ -f "$etc/helios.toml" ]; then
            mv "$etc/helios.toml" "$etc/helios.toml.old"
        fi
        echo "kept the earlier identity aside until the install finishes"
    fi
    mkdir -p "$var/tokens"
    chown helios:helios "$var/tokens"
    chmod 0700 "$var/tokens"

    echo "== Token, device key and request for $thing"
    provision init-token --so-pin-file "$work/so-pin"
    rm -f "$work/so-pin"
    provision device-key --thing-name "$thing" --csr-out "$work/csr.pem"
    provision challenge-key --out "$work/challenge-key.pub.pem"
    as_helios web hash-password --password-file - <"$work/console-password" >"$work/console-hash"
    rm -f "$work/console-password"

    mkdir -p "$dir/out"
    for file in csr.pem challenge-key.pub.pem console-hash; do
        cp "$work/$file" "$dir/out/$file"
    done
    chown -R "$user" "$dir/out"
    echo "keygen done"
    exit 0
fi

# --- install -----------------------------------------------------------------------------------

work_of
# shellcheck disable=SC2329 # run by the EXIT trap below
cleanup() {
    status=$?
    if [ "$status" != 0 ]; then
        restore_old_identity
    fi
    rm -rf "$work" "$dir"
    exit "$status"
}
trap cleanup EXIT
for file in certificate.pem helios.toml amazon-root-cas.pem; do
    [ -f "$dir/in/$file" ] || fail "$dir/in has no $file"
    cp "$dir/in/$file" "$work/$file"
    chown helios:helios "$work/$file"
done

echo "== Certificate"
provision import-certificate --certificate "$work/certificate.pem"

echo "== helios.toml and the root CAs in $etc"
for file in helios.toml amazon-root-cas.pem; do
    cp "$work/$file" "$etc/$file.new"
    chown helios:helios "$etc/$file.new"
done
# The config has the console password's hash: the package user's only.
chmod 0600 "$etc/helios.toml.new"
chmod 0644 "$etc/amazon-root-cas.pem.new"
mv "$etc/amazon-root-cas.pem.new" "$etc/amazon-root-cas.pem"
mv "$etc/helios.toml.new" "$etc/helios.toml"

echo "== Verify"
provision verify --thing-name "$thing"
sync
rm -rf "$var/tokens.old" "$etc/helios.toml.old"

echo "== Starting the package"
"$synopkg" start helios || fail "the package didn't start; see /var/log/packages/helios.log and $var/log/helios.log"
echo "installed; the package is running"
