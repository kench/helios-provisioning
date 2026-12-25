#!/bin/sh
# Installs a provisioned identity in the Synology package of Helios. prepare-nas.sh copies this
# with the stage (tokens/, helios.toml, amazon-root-cas.pem) into a tmpfs folder on the NAS and
# runs it there as root (sudo):
#
#   sh install-nas.sh DIR [--replace]
#
# It stops the package, puts the token in /var/packages/helios/var/tokens (the package user's,
# 0700) and the config and root CAs in /var/packages/helios/etc, starts the package again, and
# removes DIR, which holds the device key, whatever happens. A NAS that already has an identity
# (helios.toml, or a token) is refused unless --replace is given.
set -eu

dir=${1:?usage: install-nas.sh DIR [--replace]}
replace=${2:-}
trap 'rm -rf "$dir"' EXIT

fail() {
    echo "install-nas: $*" >&2
    exit 1
}

[ "$(id -u)" = 0 ] || fail "run as root (sudo)"
pkg=/var/packages/helios
[ -d "$pkg/target" ] || fail "the Helios package isn't installed (Package Center > Manual Install)"
id helios >/dev/null 2>&1 || fail "the package user helios doesn't exist"
for file in tokens helios.toml amazon-root-cas.pem; do
    [ -e "$dir/stage/$file" ] || fail "the stage has no $file"
done
synopkg=$(command -v synopkg || echo /usr/syno/bin/synopkg)
[ -x "$synopkg" ] || fail "synopkg not found"

# The package's own folders, through DSM's links (etc and var are on the volume).
etc=$(readlink -f "$pkg/etc")
var=$(readlink -f "$pkg/var")
if [ ! -d "$etc" ] || [ ! -d "$var" ]; then
    fail "the package's etc and var folders are missing: reinstall it"
fi

if [ -e "$etc/helios.toml" ] || [ -n "$(ls -A "$var/tokens" 2>/dev/null)" ]; then
    [ "$replace" = --replace ] \
        || fail "this NAS already has an identity ($etc/helios.toml or $var/tokens); --replace replaces it"
fi

echo "== Stopping the package"
"$synopkg" stop helios >/dev/null 2>&1 || true

echo "== Installing the token in $var/tokens"
rm -rf "$var/tokens.new" "$var/tokens.old"
mkdir -m 0700 "$var/tokens.new"
cp -R "$dir/stage/tokens/." "$var/tokens.new/"
chown -R helios:helios "$var/tokens.new"
find "$var/tokens.new" -type d -exec chmod 0700 {} \;
find "$var/tokens.new" -type f -exec chmod 0600 {} \;
# DSM may have no diff; the copy is checked where it does.
if command -v diff >/dev/null; then
    diff -r "$dir/stage/tokens" "$var/tokens.new" >/dev/null || fail "the token copy differs"
fi
sync
if [ -d "$var/tokens" ]; then
    mv "$var/tokens" "$var/tokens.old"
fi
mv "$var/tokens.new" "$var/tokens"
sync
rm -rf "$var/tokens.old"

echo "== Installing helios.toml and the root CAs in $etc"
for file in helios.toml amazon-root-cas.pem; do
    cp "$dir/stage/$file" "$etc/$file.new"
    chown helios:helios "$etc/$file.new"
done
# The config has the console password's hash: the package user's only.
chmod 0600 "$etc/helios.toml.new"
chmod 0644 "$etc/amazon-root-cas.pem.new"
mv "$etc/amazon-root-cas.pem.new" "$etc/amazon-root-cas.pem"
mv "$etc/helios.toml.new" "$etc/helios.toml"
sync

echo "== Starting the package"
if ! "$synopkg" start helios; then
    tail -n 20 "$var/log/helios.log" 2>/dev/null || true
    fail "the package didn't start; see /var/log/packages/helios.log and $var/log/helios.log"
fi
sleep 5
tail -n 20 "$var/log/helios.log" 2>/dev/null || true
echo "installed; the package is running"
