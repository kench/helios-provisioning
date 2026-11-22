#!/bin/sh
# Saves the running SoftHSM2 token (/run/helios/softhsm/tokens, tmpfs) back to the drive as
# the master copy that autorun.sh restores at boot (LLD 1, section 4.9). Run as root on the
# scanner after provisioning changes the token, with helios.service stopped:
#
#   systemctl stop helios.service
#   sh /init/efad/mp_sd/helios/save-token.sh
#
# FAT has no journal, so the copy goes to tokens.new, is synced and checked, and only then
# replaces tokens (the old copy is kept as tokens.old until the swap is done). If this is
# interrupted, autorun.sh uses tokens, then tokens.new, then tokens.old.
set -eu

STATE=$(cd "$(dirname "$0")" && pwd)
MASTER=$STATE/softhsm/tokens
TOKENS=/run/helios/softhsm/tokens

if [ "$(id -u)" != 0 ]; then
    echo "save-token.sh: run as root" >&2
    exit 1
fi
if systemctl -q is-active helios.service; then
    echo "save-token.sh: stop helios.service first (SoftHSM2 writes the token while in use)" >&2
    exit 1
fi
if [ ! -d "$TOKENS" ] || [ -z "$(ls -A "$TOKENS")" ]; then
    echo "save-token.sh: no token in $TOKENS" >&2
    exit 1
fi

mkdir -p "$STATE/softhsm"
rm -rf "$MASTER.new"
cp -r "$TOKENS" "$MASTER.new"
sync
if ! diff -r "$TOKENS" "$MASTER.new"; then
    echo "save-token.sh: the copy on the drive differs; tokens left unchanged" >&2
    rm -rf "$MASTER.new"
    exit 1
fi
if [ -d "$MASTER" ]; then
    rm -rf "$MASTER.old"
    mv "$MASTER" "$MASTER.old"
fi
mv "$MASTER.new" "$MASTER"
sync
rm -rf "$MASTER.old"
sync
echo "saved $TOKENS to $MASTER"
