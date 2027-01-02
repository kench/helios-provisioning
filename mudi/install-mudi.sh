#!/bin/sh
# The router's half of prepare-mudi.sh: runs as root on a GL.iNet Mudi 7 with the Helios package
# (helios's dist/openwrt), in OpenWrt's BusyBox shell. prepare-mudi.sh copies this and its inputs
# over SSH into DIR, a folder in /tmp (RAM) that only root can read, and runs:
#
#   sh install-mudi.sh keygen DIR THING
#       DIR holds pin and so-pin. Creates the token "helios" in DIR/tokens with the package's
#       Helios and SoftHSM, generates the device key there with a certification request for
#       CN=THING, and creates the PIN-less challenge key. Writes csr.pem and
#       challenge-key.pub.pem to DIR/out. Changes nothing outside DIR, so an identity the router
#       already has keeps running.
#
#   sh install-mudi.sh install DIR THING [--replace]
#       DIR/in holds certificate.pem (from AWS IoT), helios.toml and amazon-root-cas.pem. Stores
#       the certificate on the token and checks the identity (helios provision verify), then
#       copies the token, config and root CAs to /etc/helios (flash), and starts the service. If
#       a step fails, the router goes back to what it had. Removes DIR.
#
# The device key goes from RAM to /etc/helios/token, and never leaves the router. The PINs are
# only ever in files in DIR.
set -eu
umask 077

fail() {
    echo "install-mudi: $*" >&2
    exit 1
}

step=${1:-}
dir=${2:-}
thing=${3:-}
replace=${4:-}
case $step in keygen | install) ;; *) fail "usage: install-mudi.sh keygen|install DIR THING [--replace]" ;; esac
case $dir in /tmp/helios-mudi.??????) ;; *) fail "not a prepare-mudi.sh folder: $dir" ;; esac
[ -d "$dir" ] || fail "no folder $dir"
case $thing in t-*) ;; *) fail "not a thing name: $thing" ;; esac
[ "$(id -u)" = 0 ] || fail "run as root"
# tar, as root, gave the files the sending computer's user ID, and Helios only reads a PIN file
# that root or its own user owns.
chown -R root:root "$dir"

helios=/usr/lib/helios/helios
module=/usr/lib/helios/libsofthsm2.so
etc=/etc/helios
service=/etc/init.d/helios
# helios-supervise keeps the running Helios's process ID here.
child=/run/helios/supervise/helios.child
for file in "$helios" "$module" "$service"; do
    [ -x "$file" ] || [ -r "$file" ] || fail "$file is missing: install the Helios package"
done

# Helios with the token in DIR rather than the service's.
provision() {
    SOFTHSM2_CONF=$dir/softhsm2.conf "$helios" provision --module "$module" \
        --token-label helios --pin-file "$dir/pin" "$@"
}

if [ "$step" = keygen ]; then
    for file in pin so-pin; do
        [ -f "$dir/$file" ] || fail "$dir has no $file"
    done
    mkdir "$dir/tokens" "$dir/out"
    printf 'directories.tokendir = %s\nobjectstore.backend = file\nlog.level = INFO\n' \
        "$dir/tokens" >"$dir/softhsm2.conf"
    provision init-token --so-pin-file "$dir/so-pin"
    rm -f "$dir/so-pin"
    provision device-key --thing-name "$thing" --csr-out "$dir/out/csr.pem"
    provision challenge-key --out "$dir/out/challenge-key.pub.pem"
    echo "keygen done"
    exit 0
fi

# --- install -----------------------------------------------------------------------------------

running() {
    pgrep -f "$helios --config" >/dev/null
}

# Stops the service and waits for Helios to go: procd gives it up to 20 seconds.
stop_service() {
    "$service" stop >/dev/null 2>&1 || true
    tries=25
    while running && [ "$tries" -gt 0 ]; do
        sleep 1
        tries=$((tries - 1))
    done
}

# The init script makes /run if the router has none, and the helios user has to get into it, so not
# with this script's umask. An earlier version of this script left one that only root could enter.
start_service() {
    if [ -d /run ] && [ ! -L /run ]; then
        chmod 0755 /run
    fi
    (umask 022 && "$service" start)
}

# What the swap replaces is kept as *.replaced until the new identity runs. (Not tokens.old and
# tokens.new: Helios itself falls back to those.)
swapping=false
# shellcheck disable=SC2329 # run by the EXIT trap below
cleanup() {
    status=$?
    trap - EXIT
    set +e
    if $swapping; then
        stop_service
        for path in token/tokens helios.toml amazon-root-cas.pem; do
            # Still *.incoming: this one wasn't swapped.
            [ -e "$etc/$path.incoming" ] || rm -rf "${etc:?}/$path"
            [ ! -e "$etc/$path.replaced" ] || mv "$etc/$path.replaced" "$etc/$path"
        done
        if [ -e "$etc/helios.toml" ]; then
            start_service
            echo "install-mudi: put the router's earlier identity back" >&2
        else
            echo "install-mudi: took the new identity off again" >&2
        fi
        sync
    fi
    rm -rf "$etc/token/tokens.incoming" "$etc/helios.toml.incoming" "$etc/amazon-root-cas.pem.incoming" "$dir"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM PIPE

[ -d "$dir/tokens" ] || fail "no token from the keygen step"
for file in certificate.pem helios.toml amazon-root-cas.pem; do
    [ -f "$dir/in/$file" ] || fail "$dir/in has no $file"
done
# An earlier run that lost power part way: its *.replaced files are the working identity.
for path in token/tokens helios.toml amazon-root-cas.pem; do
    [ ! -e "$etc/$path.replaced" ] \
        || fail "$etc/$path.replaced is left from an interrupted run: see mudi/README.md"
done
if [ -e "$etc/helios.toml" ] || [ -n "$(ls -A "$etc/token/tokens" 2>/dev/null)" ]; then
    [ "$replace" = --replace ] \
        || fail "this router already has an identity in $etc; --replace replaces it"
fi

echo "== Certificate"
provision import-certificate --certificate "$dir/in/certificate.pem"
echo "== Verify"
provision verify --thing-name "$thing"
rm -f "$dir/pin"

echo "== Token, helios.toml and root CAs in $etc"
mkdir -p "$etc/token"
rm -rf "$etc/token/tokens.incoming"
# The service's init script gives the token folder to the helios user.
cp -R "$dir/tokens" "$etc/token/tokens.incoming"
for file in helios.toml amazon-root-cas.pem; do
    cp "$dir/in/$file" "$etc/$file.incoming"
    chmod 0644 "$etc/$file.incoming"
done
sync

stop_service
swapping=true
for path in token/tokens helios.toml amazon-root-cas.pem; do
    [ ! -e "$etc/$path" ] || mv "$etc/$path" "$etc/$path.replaced"
    mv "$etc/$path.incoming" "$etc/$path"
done
sync

echo "== Starting the service"
"$service" enable
start_service
# A config error stops Helios within a second or two, and a crash gives it a new process. Not
# being registered yet does neither.
sleep 5
pid=$(cat "$child" 2>/dev/null || true)
sleep 10
if [ -z "$pid" ] || [ "$(cat "$child" 2>/dev/null)" != "$pid" ] || ! kill -0 "$pid"; then
    if [ -s /var/log/helios/helios.log ]; then
        tail -n 20 /var/log/helios/helios.log >&2
    else
        echo "Helios wrote no log; the system log says:" >&2
        logread 2>/dev/null | grep -i helios | tail -n 20 >&2 || true
    fi
    fail "Helios didn't stay running; the end of the log is above"
fi
swapping=false
rm -rf "$etc/token/tokens.replaced" "$etc/helios.toml.replaced" "$etc/amazon-root-cas.pem.replaced"
sync
echo "installed; the service is running"
