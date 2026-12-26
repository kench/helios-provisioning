#!/usr/bin/env bash
# Provisions a Synology NAS that runs the Helios package (helios's dist/synology), from macOS or
# Linux. The NAS makes its own key (owner's decision, 2026-12-25): its token and device key are
# created on the NAS by the package's Helios and SoftHSM, and only the certification request
# comes back. This computer does the AWS and bootstrap service steps:
#
#   1. over SSH, checks the package is installed and the NAS isn't provisioned yet (or
#      --replace), and reads its Ethernet ports and the MAC addresses DSM gave them (--mac
#      replaces the addresses registered);
#   2. makes the token's user PIN and SO PIN and a console password here, kept in the
#      provisioning record (./provisioned/<thing>, 0700), and sends them over SSH's stdin to a
#      tmpfs folder on the NAS;
#   3. runs nas/install-nas.sh keygen there with sudo (it asks for your DSM password): the token,
#      the device key and its request for CN=<thing>, the challenge key, the password's hash;
#   4. gets the request from AWS IoT signed (create-thing, create-certificate-from-csr,
#      attach-thing-principal, attach-policy) and writes helios.toml (the package's paths; ptz and
#      web on, streaming set up but off) and the Amazon root CAs;
#   5. runs nas/install-nas.sh install with sudo: the certificate onto the token, the config,
#      helios provision verify, and the package started;
#   6. registers the device with the bootstrap service (register-device.sh), which then holds
#      the PIN; the record's pin file is deleted.
#
# Needs bash, python3, openssl, curl 7.75 or later (--aws-sigv4), the AWS CLI with the
# helios-provisioning role (AWS_PROFILE=helios-provisioning), and SSH to the NAS as a DSM
# administrator (Control Panel > Terminal & SNMP > Enable SSH service). macOS's own bash 3.2 is
# enough. The NAS's package must have a Helios with `provision device-key` (0.25.0 or later).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)

usage() {
    cat <<USAGE
Usage: $0 --host USER@NAS --console-name NAME [--mac MAC ...] [options]

  --host USER@NAS     the NAS, for ssh (a DSM administrator, who can sudo)
  --console-name NAME the NAS's short name for the console (1 to 56 lower-case letters, digits
                      and -)
  --mac MAC           a built-in MAC address of the NAS (repeat for each port; default: read
                      from the NAS's eth* interfaces)
  --replace           replace an identity the NAS already has
  --ssh-option OPTION an ssh -o option, such as HostKeyAlias=... (repeat as needed)
  --out DIR           where to keep the provisioning record (default: ./provisioned/<thing>)
  --thing-name NAME   AWS IoT thing name (default: t- followed by a new ULID)
  --policy NAME       AWS IoT policy for the certificate (default: helios-device-policy)
  --region REGION     AWS region (default: the AWS CLI's configured region)
  --role-alias NAME   AWS IoT role alias (default: helios-device-role-alias)
  --bootstrap-url URL the bootstrap service's base URL, ending in /v1 (default: the HeliosCloud
                      stack's BootstrapUrl)
  --no-register       don't register with the bootstrap service at the end (register later with
                      register-device.sh)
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
SSH_OPTIONS=()
OUT=
THING=
POLICY=helios-device-policy
REGION=
ROLE_ALIAS=helios-device-role-alias
# The HeliosCloud stack's BootstrapUrl output (as in provision-device.sh).
BOOTSTRAP_URL=https://p3u8fqa24c.execute-api.us-west-2.amazonaws.com/dev/v1
REGISTER=true

while [ $# -gt 0 ]; do
    case $1 in
        --host) NAS=${2:?}; shift 2 ;;
        --console-name) CONSOLE_NAME=${2:?}; shift 2 ;;
        --mac) MACS+=("$(echo "${2:?}" | tr 'A-F-' 'a-f:')"); shift 2 ;;
        --replace) REPLACE=true; shift ;;
        --ssh-option) SSH_OPTIONS+=(-o "${2:?}"); shift 2 ;;
        --out) OUT=${2:?}; shift 2 ;;
        --thing-name) THING=${2:?}; shift 2 ;;
        --policy) POLICY=${2:?}; shift 2 ;;
        --region) REGION=${2:?}; shift 2 ;;
        --role-alias) ROLE_ALIAS=${2:?}; shift 2 ;;
        --bootstrap-url) BOOTSTRAP_URL=${2:?}; shift 2 ;;
        --no-register) REGISTER=false; shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; die "unknown option: $1" ;;
    esac
done

# --- Checks, before anything is created -------------------------------------------------------

[ -n "$NAS" ] || { usage >&2; die "--host is required"; }
[[ $NAS =~ ^[A-Za-z0-9._-]+@[A-Za-z0-9.:_-]+$ ]] || die "--host must be USER@ADDRESS: $NAS"
[ -n "$CONSOLE_NAME" ] || { usage >&2; die "--console-name is required"; }
[[ $CONSOLE_NAME =~ ^[a-z0-9]([a-z0-9-]{0,54}[a-z0-9])?$ ]] \
    || die "--console-name must be 1 to 56 lower-case letters, digits and -, not starting or ending with -"
[[ $BOOTSTRAP_URL =~ ^https://[^\"]+/v1$ ]] || die "--bootstrap-url must be https://.../v1"
for tool in aws python3 openssl curl ssh tar; do
    command -v "$tool" >/dev/null || die "$tool not found"
done
[ -n "$REGION" ] || REGION=$(aws configure get region || true)
[ -n "$REGION" ] || die "no AWS region (--region REGION)"
aws sts get-caller-identity --query Arn --output text >/dev/null \
    || die "the AWS CLI has no working credentials (aws login; AWS_PROFILE=helios-provisioning)"

# ssh with the options; macOS's bash 3.2 can't expand an empty array under set -u.
nas_ssh() {
    # shellcheck disable=SC2029 # the callers pass the NAS's commands, quoted for it
    ssh ${SSH_OPTIONS[@]+"${SSH_OPTIONS[@]}"} "$@"
}

echo "== Checking $NAS"
# shellcheck disable=SC2016 # runs on the NAS
facts=$(nas_ssh "$NAS" 'test -x /var/packages/helios/target/bin/helios || { echo no-package; exit 0; }
/var/packages/helios/target/bin/helios provision device-key --help >/dev/null 2>&1 || echo old-helios
test -e /var/packages/helios/etc/helios.toml && echo provisioned
for f in /sys/class/net/eth*/address; do
    [ -r "$f" ] && echo "mac $(basename "$(dirname "$f")") $(cat "$f")"
done
exit 0') || die "can't reach $NAS over ssh"
case $facts in
    *no-package*) die "the Helios package isn't installed on $NAS (Package Center > Manual Install)" ;;
    *old-helios*) die "the package on $NAS is too old (no 'helios provision device-key'): install a newer .spk" ;;
esac
if [[ $facts == *provisioned* ]] && ! $REPLACE; then
    die "$NAS is already provisioned (/var/packages/helios/etc/helios.toml); --replace replaces its identity"
fi
# The NAS's Ethernet ports and the addresses DSM gave them. Helios uses these addresses
# (bootstrap.mac_addresses = "assigned"): the ports' Realtek chips report a placeholder as
# permanent.
PORTS=()
FOUND_MACS=()
while read -r word port mac; do
    if [ "$word" = mac ] && [ "$mac" != 00:00:00:00:00:00 ]; then
        [[ $port =~ ^eth[0-9]+$ ]] || die "unexpected interface name on $NAS: $port"
        PORTS+=("$port")
        FOUND_MACS+=("$mac")
    fi
done <<<"$facts"
[ ${#PORTS[@]} -gt 0 ] || die "found no Ethernet ports with an address on $NAS"
if [ ${#MACS[@]} -eq 0 ]; then
    MACS=("${FOUND_MACS[@]}")
fi
for mac in "${MACS[@]}"; do
    [[ $mac =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] || die "not a MAC address: $mac"
done
[ ${#MACS[@]} -le 8 ] || die "at most 8 MAC addresses"
echo "Ports: ${PORTS[*]}; MAC addresses: ${MACS[*]}"
PORT_LIST=$(printf '"%s", ' "${PORTS[@]}")
PORT_LIST="[${PORT_LIST%, }]"

# The Amazon root CAs for AWS IoT and the bootstrap service: Debian's ca-certificates on Linux,
# the system roots on macOS; checked against their SHA-256 fingerprints either way.
ROOT_FINGERPRINTS=(
    8E:CD:E6:88:4F:3D:87:B1:12:5B:A3:1A:C3:FC:B1:3D:70:16:DE:7F:57:CC:90:4F:E1:CB:97:C6:AE:98:19:6E
    18:CE:6C:FE:7B:F1:4E:60:B2:E3:47:B8:DF:E8:68:CB:31:D0:2E:BB:3A:DA:27:15:69:F5:03:43:B4:6D:B3:A4
)
root_ca() {
    if [ -f "/etc/ssl/certs/Amazon_Root_CA_$1.pem" ]; then
        cat "/etc/ssl/certs/Amazon_Root_CA_$1.pem"
    elif command -v security >/dev/null; then
        security find-certificate -c "Amazon Root CA $1" -p \
            /System/Library/Keychains/SystemRootCertificates.keychain
    fi
}

if [ -z "$THING" ]; then
    # t- and a ULID: milliseconds and 80 random bits, Crockford Base32 (provisioning doc).
    THING=$(python3 -I -c 'import os,time;n=(int(time.time()*1000)<<80)|int.from_bytes(os.urandom(10),"big");a="0123456789ABCDEFGHJKMNPQRSTVWXYZ";print("t-"+"".join(a[(n>>(5*i))&31] for i in range(25,-1,-1)))')
fi
[[ $THING =~ ^t-[a-zA-Z0-9:_-]{1,126}$ ]] || die "not a valid thing name: $THING"
[ -n "$OUT" ] || OUT=./provisioned/$THING
[ -e "$OUT" ] && die "$OUT already exists"

umask 077
WORK=$(mktemp -d "${TMPDIR:-/tmp}/helios-nas.XXXXXXXX")
REMOTE=
cleanup() {
    rm -rf "$WORK"
    if [ -n "$REMOTE" ]; then
        nas_ssh "$NAS" "rm -rf $(printf '%q' "$REMOTE")" 2>/dev/null || true
    fi
}
trap cleanup EXIT
for n in 1 3; do
    root_ca "$n" >"$WORK/amazon-root-ca-$n.pem"
done
i=0
for n in 1 3; do
    fingerprint=$(openssl x509 -in "$WORK/amazon-root-ca-$n.pem" -noout -fingerprint -sha256 2>/dev/null \
        | sed 's/^.*=//')
    [ "$fingerprint" = "${ROOT_FINGERPRINTS[$i]}" ] \
        || die "no Amazon Root CA $n with the expected fingerprint on this computer"
    i=$((i + 1))
done
cat "$WORK/amazon-root-ca-1.pem" "$WORK/amazon-root-ca-3.pem" >"$WORK/amazon-root-cas.pem"

# --- Secrets, kept in the record -----------------------------------------------------------------

mkdir -p "$OUT"
chmod 0700 "$OUT"
echo "$THING" >"$OUT/thing-name"
mkdir "$WORK/send"
# 96 random bits, as provision-device.sh makes them; the SO PIN 128.
openssl rand -hex 12 >"$WORK/send/pin"
openssl rand -hex 16 >"$WORK/send/so-pin"
# 8 lower-case letters and digits (owner, 2026-11-28), short enough to type on a phone.
python3 -I -c 'import secrets,string;print("".join(secrets.choice(string.ascii_lowercase+string.digits) for _ in range(8)))' \
    >"$WORK/send/console-password"
cp "$WORK/send/pin" "$OUT/pin"
cp "$WORK/send/so-pin" "$OUT/so-pin"
cp "$WORK/send/console-password" "$OUT/console-password"
cp "$HERE/nas/install-nas.sh" "$WORK/send/install-nas.sh"

# --- The NAS: token, device key and request ------------------------------------------------------

echo "== Copying the PINs to $NAS (tmpfs)"
# shellcheck disable=SC2016 # runs on the NAS
REMOTE=$(COPYFILE_DISABLE=1 tar -C "$WORK/send" --format=ustar -cf - . | nas_ssh "$NAS" 'umask 077
for d in /dev/shm /tmp; do
    if awk -v d="$d" '\''$2 == d && $3 == "tmpfs" {found = 1} END {exit !found}'\'' /proc/mounts; then
        dir=$(mktemp -d "$d/helios-nas.XXXXXXXX") && tar -C "$dir" -xf - && echo "$dir"
        exit
    fi
done
echo "no tmpfs on the NAS" >&2
exit 1') || die "copying to $NAS failed"
[[ $REMOTE =~ ^/(dev/shm|tmp)/helios-nas\.[A-Za-z0-9]{8}$ ]] || die "unexpected folder on the NAS: $REMOTE"
rm -f "$WORK/send/pin" "$WORK/send/so-pin" "$WORK/send/console-password"

remote_step() {
    local command
    command=$(printf '%q ' sudo sh "$REMOTE/install-nas.sh" "$@")
    nas_ssh -t "$NAS" "$command"
}

echo "== On $NAS: the token, device key and request (sudo asks for your DSM password)"
replace=()
$REPLACE && replace=(--replace)
remote_step keygen "$REMOTE" "$THING" ${replace[@]+"${replace[@]}"} \
    || die "the keygen step on $NAS failed (its output is above); nothing was created in AWS. The record $OUT can be deleted"
nas_ssh "$NAS" "tar -C $(printf '%q' "$REMOTE/out") -cf - ." | tar -C "$WORK" -xf - \
    || die "couldn't fetch the request from $NAS"
for file in csr.pem challenge-key.pub.pem console-hash; do
    [ -s "$WORK/$file" ] || die "$NAS sent no $file"
done
cp "$WORK/csr.pem" "$OUT/csr.pem"
cp "$WORK/challenge-key.pub.pem" "$OUT/challenge-key.pub.pem"
CONSOLE_HASH=$(tr -d '\n' <"$WORK/console-hash")
[[ $CONSOLE_HASH =~ ^\$argon2id\$[A-Za-z0-9\$=,+/.-]+$ ]] || die "the console hash from $NAS isn't an Argon2id hash"
subject=$(openssl req -in "$WORK/csr.pem" -noout -subject -verify 2>/dev/null | sed -n 's/^subject=//p')
[[ $subject =~ CN[[:space:]]*=[[:space:]]*$THING$ ]] || die "the request from $NAS isn't for CN=$THING: $subject"

# --- AWS IoT ---------------------------------------------------------------------------------------

echo "== Certificate"
aws iot create-thing --region "$REGION" --thing-name "$THING" >/dev/null
echo "created thing $THING"
CERT_ARN=$(aws iot create-certificate-from-csr --region "$REGION" \
    --certificate-signing-request "file://$WORK/csr.pem" --set-as-active \
    --certificate-pem-outfile "$OUT/certificate.pem" \
    --query certificateArn --output text)
echo "$CERT_ARN" >"$OUT/certificate-arn"
echo "created certificate $CERT_ARN"
aws iot attach-thing-principal --region "$REGION" --thing-name "$THING" --principal "$CERT_ARN"
aws iot attach-policy --region "$REGION" --policy-name "$POLICY" --target "$CERT_ARN"
echo "attached it to $THING and policy $POLICY"
IOT_ENDPOINT=$(aws iot describe-endpoint --region "$REGION" \
    --endpoint-type iot:Data-ATS --query endpointAddress --output text)
CREDENTIALS_ENDPOINT=$(aws iot describe-endpoint --region "$REGION" \
    --endpoint-type iot:CredentialProvider --query endpointAddress --output text)

# --- helios.toml -----------------------------------------------------------------------------------

mkdir "$WORK/in"
cp "$OUT/certificate.pem" "$WORK/in/certificate.pem"
cp "$WORK/amazon-root-cas.pem" "$WORK/in/amazon-root-cas.pem"
cat >"$WORK/in/helios.toml" <<TOML
# Written by prepare-nas.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ) for $THING (transcoder, Synology NAS).
# LLD 1, section 3; helios's dist/synology/helios.toml with this device's values. The package's
# folders:
#
#   /var/packages/helios/target   the package's files (replaced on upgrade)
#   /var/packages/helios/etc      this config, the SoftHSM config, the root CAs (kept)
#   /var/packages/helios/var      the token, cameras, stream state, logs (kept)

[bootstrap]
url        = "$BOOTSTRAP_URL"
ca         = "/var/packages/helios/etc/amazon-root-cas.pem"
# DSM sets each port's Synology address at boot; the Realtek chips report a placeholder as
# permanent. So the ports are named and their assigned addresses used (Helios 0.25.0 and later).
interfaces = $PORT_LIST
mac_addresses = "assigned"
challenge_key_label = "challenge-key"

[device]
# Also supplied by the bootstrap service; set here to cross-check it.
thing_name = "$THING"

[identity]
pkcs11_module = "/var/packages/helios/target/softhsm2/lib/libsofthsm2.so"
token_label   = "helios"
key_label     = "device-key"
certificate   = "token"
pin           = "bootstrap"
# token_copy stays "direct": SoftHSM uses the token in /var/packages/helios/var/tokens.

[aws]
region               = "$REGION"
iot_endpoint         = "$IOT_ENDPOINT"
credentials_endpoint = "$CREDENTIALS_ENDPOINT"
role_alias           = "$ROLE_ALIAS"
root_ca              = "/var/packages/helios/etc/amazon-root-cas.pem"

[modules.net]
# The NAS's network interfaces in the net shadow (Helios 0.26.0 and later; an older Helios
# ignores it). Read-only: DSM manages the network, so Wi-Fi commands are refused.
enabled = true
read_only = true
exclude = ["veth*", "docker*"]

[modules.ptz]
# PTZ cameras on the LAN over VISCA over IP: presets and home, added through the Control API.
enabled = true
store = "/var/packages/helios/var/ptz/cameras.json"

[modules.web]
# The Helios console on the local network (LLD 13): http://<the NAS's address>:8080/. Plain HTTP,
# private and link-local addresses only; DSM's firewall ("Helios console") decides the rest.
# The password is in the provisioning record (console-password); this is its hash.
enabled = true
name = "$CONSOLE_NAME"
listen = "0.0.0.0:8080"
password_hash = "$CONSOLE_HASH"
console_dir = "/var/packages/helios/target/console"
role = "relay"

[modules.stream]
# Streams through FFmpeg to SRT listeners; off until an operator turns it on. A NAS has no
# hardware encoder: stream a camera's own H.264 over RTMP with a profile of video = "copy".
enabled = false
ffmpeg = "/var/packages/helios/target/ffmpeg/bin/ffmpeg"
control_socket = "/var/packages/helios/var/stream/run/control.sock"
state_dir = "/var/packages/helios/var/stream/state"
runtime_dir = "/var/packages/helios/var/stream/run"
client_user = "helios"

[modules.stream.rtmp_ingest]
# nginx's RTMP server on port 1935, for cameras that push RTMP (DSM's firewall: "Helios RTMP
# ingest"); the hooks and statistics stay on loopback.
enabled = false
port = 1935
hook_port = 1936
stat_url = "http://127.0.0.1:1937/stat"
TOML

# The RegisterDevice body, as provision-device.sh writes it.
python3 -I - "$OUT" "$THING" "$REGION" "$IOT_ENDPOINT" "$CREDENTIALS_ENDPOINT" "$ROLE_ALIAS" \
    "${MACS[@]}" <<'PY'
import json, sys
out, thing, region, iot, creds, alias, *macs = sys.argv[1:]
body = {
    "thingName": thing,
    "role": "transcoder",
    "macs": sorted(set(macs)),
    "token": {"tokenLabel": "helios", "keyLabel": "device-key", "challengeKeyLabel": "challenge-key"},
    "challenge": {"required": False,
                  "publicKeyPem": open(f"{out}/challenge-key.pub.pem").read()},
    "aws": {"region": region, "iotEndpoint": iot, "credentialsEndpoint": creds,
            "roleAlias": alias},
}
with open(f"{out}/register-device.json", "w") as f:
    json.dump(body, f, indent=2)
    f.write("\n")
PY

# --- The NAS: certificate, config, start -----------------------------------------------------------

echo "== Copying the certificate and config to $NAS"
COPYFILE_DISABLE=1 tar -C "$WORK" --format=ustar -cf - in \
    | nas_ssh "$NAS" "tar -C $(printf '%q' "$REMOTE") -xf -" || die "copying to $NAS failed"
echo "== On $NAS: the certificate, config and start (sudo asks for your DSM password again)"
if ! remote_step install "$REMOTE" "$THING"; then
    die "the install step on $NAS failed (its output is above). AWS IoT has $THING and $CERT_ARN,
which can be deleted; run prepare-nas.sh again with --replace for a new identity"
fi
REMOTE=

# --- The bootstrap service ---------------------------------------------------------------------------

REGISTERED=false
if ! $REGISTER; then
    echo "not registering: --no-register"
else
    echo "== Registering with $BOOTSTRAP_URL"
    if "$HERE/register-device.sh" "$OUT" --bootstrap-url "$BOOTSTRAP_URL"; then
        REGISTERED=true
    else
        echo "registration failed; retry with: $HERE/register-device.sh $OUT" >&2
    fi
fi

cat <<DONE

== Done: $THING on $NAS
Record:  $OUT
  console-password      the console's password (0600): http://<the NAS's address>:8080/
  so-pin                the token's SO PIN (0600)
  $( $REGISTERED && echo "registered-device.json the record as registered (no PIN)" || echo "pin                   the token's user PIN (0600) until the device is registered" )
  certificate.pem, certificate-arn, csr.pem, challenge-key.pub.pem, register-device.json
Helios on the NAS retries until the bootstrap service knows it; its log is
/var/packages/helios/var/log/helios.log.
DONE
