#!/bin/bash
# Provisions a Synology NAS running the Helios package (helios's dist/synology) and installs
# its identity over SSH:
#
#   1. reads the NAS's Ethernet MAC addresses over SSH (unless --mac is given), and checks that
#      the package is installed and the NAS isn't provisioned yet (or --replace);
#   2. provisions it on this computer (provision-device.sh --target nas, role transcoder):
#      SoftHSM2 token with the device key and certificate, helios.toml (the package's paths,
#      the ptz and web modules on, streaming off) with the hash of a new console password kept
#      in the record, and the registration with the bootstrap service. The token is staged in
#      tmpfs, never on this computer's disk;
#   3. copies the stage and nas/install-nas.sh over SSH's stdin (DSM may have no SFTP, so no
#      scp) into a tmpfs folder on the NAS, and runs install-nas.sh there with sudo, which asks
#      for your DSM password: it stops the package, installs the token, config and root CAs as
#      the package user's, starts the package, and removes the folder.
#
# If the install fails, the stage is kept (it holds the device key: tmpfs only) and the retry is
# `prepare-nas.sh --host USER@NAS --from-stage DIR`.
#
# Needs what provision-device.sh needs, and SSH to the NAS as a DSM administrator (Control
# Panel > Terminal & SNMP > Enable SSH service).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)

usage() {
    cat <<USAGE
Usage: $0 --host USER@NAS --console-name NAME [--mac MAC ...] [options]
       $0 --host USER@NAS --from-stage DIR [--replace]

  --host USER@NAS     the NAS, for ssh (a DSM administrator, who can sudo)
  --console-name NAME the NAS's short name for the console (1 to 56 lower-case letters, digits
                      and -)
  --mac MAC           a built-in MAC address of the NAS (repeat for each port; default: read
                      from the NAS's eth* interfaces)
  --replace           replace an identity the NAS already has
  --from-stage DIR    only install a stage kept by an earlier run whose install failed
  --ssh-option OPTION an ssh -o option, such as HostKeyAlias=... (repeat as needed)

Provisioning options passed to provision-device.sh: --out, --thing-name, --policy, --region,
--role-alias, --helios, --module, --pkcs11-provider, --bootstrap-url, --no-register,
--test-certificate.
USAGE
}

die() {
    echo "prepare-nas: $*" >&2
    exit 1
}

NAS=
CONSOLE_NAME=
MACS=()
REPLACE=false
FROM_STAGE=
SSH_OPTIONS=()
PASS=()

while [ $# -gt 0 ]; do
    case $1 in
        --host) NAS=${2:?}; shift 2 ;;
        --console-name) CONSOLE_NAME=${2:?}; shift 2 ;;
        --mac) MACS+=("${2:?}"); shift 2 ;;
        --replace) REPLACE=true; shift ;;
        --from-stage) FROM_STAGE=${2:?}; shift 2 ;;
        --ssh-option) SSH_OPTIONS+=(-o "${2:?}"); shift 2 ;;
        --out | --thing-name | --policy | --region | --role-alias | --helios | --module \
            | --pkcs11-provider | --bootstrap-url)
            PASS+=("$1" "${2:?}"); shift 2 ;;
        --no-register | --test-certificate) PASS+=("$1"); shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; die "unknown option: $1" ;;
    esac
done

[ -n "$NAS" ] || { usage >&2; die "--host is required"; }
[[ $NAS =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.:_-]+$ ]] || die "--host must be USER@ADDRESS: $NAS"
nas_ssh() {
    # shellcheck disable=SC2029 # the callers pass the NAS's commands, quoted for it
    ssh "${SSH_OPTIONS[@]}" "$NAS" "$@"
}

# --- The NAS -------------------------------------------------------------------------------------

echo "== Checking $NAS"
# shellcheck disable=SC2016 # runs on the NAS
facts=$(nas_ssh 'test -d /var/packages/helios/target || { echo no-package; exit 0; }
test -e /var/packages/helios/etc/helios.toml && echo provisioned
for f in /sys/class/net/eth*/address; do [ -r "$f" ] && echo "mac $(cat "$f")"; done') \
    || die "can't reach $NAS over ssh"
case $facts in
    *no-package*) die "the Helios package isn't installed on $NAS (Package Center > Manual Install)" ;;
esac
if [[ $facts == *provisioned* ]] && ! $REPLACE; then
    die "$NAS is already provisioned (/var/packages/helios/etc/helios.toml); --replace replaces its identity"
fi

if [ -n "$FROM_STAGE" ]; then
    if [ -n "$CONSOLE_NAME" ] || [ ${#PASS[@]} -gt 0 ] || [ ${#MACS[@]} -gt 0 ]; then
        die "--from-stage only installs: no provisioning options"
    fi
    WORK=$(cd "$FROM_STAGE/.." && pwd)
    [ "$(basename "$FROM_STAGE")" = stage ] || die "--from-stage is the stage folder an earlier run named"
else
    [ -n "$CONSOLE_NAME" ] || { usage >&2; die "--console-name is required"; }
    if [ ${#MACS[@]} -eq 0 ]; then
        while read -r word mac; do
            [ "$word" = mac ] && [ "$mac" != 00:00:00:00:00:00 ] && MACS+=("$mac")
        done <<<"$facts"
        [ ${#MACS[@]} -gt 0 ] || die "found no Ethernet MAC addresses on $NAS; give them with --mac"
        echo "MAC addresses: ${MACS[*]}"
    fi

    # --- Provisioning, into tmpfs ----------------------------------------------------------------

    WORK=$(mktemp -d /dev/shm/helios-nas.XXXXXXXX)
    chmod 0700 "$WORK"
    umask 077
    mkdir "$WORK/stage"
    mac_args=()
    for mac in "${MACS[@]}"; do mac_args+=(--mac "$mac"); done
    if ! "$HERE/provision-device.sh" --target nas --stage "$WORK/stage" \
        --console-name "$CONSOLE_NAME" "${mac_args[@]}" "${PASS[@]}"; then
        rm -rf "$WORK"
        die "provisioning failed; nothing was installed on $NAS"
    fi
fi
S=$WORK/stage
cp "$HERE/nas/install-nas.sh" "$WORK/install-nas.sh"

# --- Install -------------------------------------------------------------------------------------

echo "== Copying the stage to $NAS (tmpfs)"
# A tmpfs folder on the NAS, so the device key never reaches its disks outside the package.
# shellcheck disable=SC2016 # runs on the NAS
remote=$(tar -C "$WORK" -cf - stage install-nas.sh | nas_ssh 'umask 077
for d in /dev/shm /tmp; do
    if awk -v d="$d" '\''$2 == d && $3 == "tmpfs" {found = 1} END {exit !found}'\'' /proc/mounts; then
        dir=$(mktemp -d "$d/helios-nas.XXXXXXXX") && tar -C "$dir" -xf - && echo "$dir"
        exit
    fi
done
echo "no tmpfs on the NAS" >&2
exit 1') || die "copying to $NAS failed; the stage is kept in $S"
[[ $remote =~ ^/(dev/shm|tmp)/helios-nas\.[A-Za-z0-9]{8}$ ]] || die "unexpected folder on the NAS: $remote"

echo "== Installing on $NAS (sudo asks for your DSM password)"
replace=()
$REPLACE && replace=(--replace)
command=$(printf '%q ' sudo sh "$remote/install-nas.sh" "$remote" "${replace[@]}")
# shellcheck disable=SC2029 # $command is built here on purpose, already quoted for the NAS.
if ! ssh "${SSH_OPTIONS[@]}" -t "$NAS" "$command"; then
    # install-nas.sh removes its folder itself; this is for a sudo that never ran it.
    # shellcheck disable=SC2029
    nas_ssh "rm -rf $(printf '%q' "$remote")" || true
    echo "prepare-nas: the install on $NAS failed; the stage (with the device key) is kept in
$S. Retry with: $0 --host $NAS --from-stage $S$($REPLACE && echo ' --replace')
and delete $WORK when you're done." >&2
    exit 1
fi
rm -rf "$WORK"

cat <<DONE

== Done: $NAS is provisioned and the package is running
Console: http://<the NAS's address>:8080/ (the password is the record's console-password)
Logs:    /var/packages/helios/var/log/helios.log on the NAS
DONE
