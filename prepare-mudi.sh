#!/usr/bin/env bash
# Provisions a GL.iNet Mudi 7 that runs the Helios package (helios's dist/openwrt, LLD 19), from
# macOS or Linux. The router makes its own key, as a NAS does (prepare-nas.sh): only the
# certification request leaves it. This computer does the AWS and bootstrap service steps:
#
#   1. over SSH, checks the package is installed and the router isn't provisioned yet (or
#      --replace), and reads the MAC address the firmware gave eth0 (--mac replaces it);
#   2. makes the token's user PIN and SO PIN here, kept in the provisioning record
#      (./provisioned/<thing>, 0700), and sends them over SSH's stdin to a folder in the
#      router's RAM;
#   3. runs mudi/install-mudi.sh keygen there: the token, the device key and its request for
#      CN=<thing>, and the challenge key, all still in RAM;
#   4. gets the request from AWS IoT signed (create-thing, create-certificate-from-csr,
#      attach-thing-principal, attach-policy), and makes helios.toml from the package's template;
#   5. runs mudi/install-mudi.sh install: the certificate onto the token, helios provision
#      verify, the token and config onto flash, and the service started. An identity the router
#      had runs until then, and comes back if this fails;
#   6. registers the device with the bootstrap service as a router (register-device.sh), which
#      then holds the PIN; the record's pin file is deleted.
#
# Needs bash, python3, openssl, curl 7.75 or later (--aws-sigv4), the AWS CLI with the
# helios-provisioning role (AWS_PROFILE=helios-provisioning), and SSH to the router as root.
# macOS's own bash 3.2, openssl (LibreSSL) and tar are enough. mudi/README.md is the runbook.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)

usage() {
    cat <<USAGE
Usage: $0 --host root@ROUTER [options]

  --host root@ROUTER  the router, for ssh (root@192.168.8.1 unless its LAN address was changed)
  --mac MAC           the MAC address to register (default: read from the router's eth0)
  --replace           replace an identity the router already has
  --ssh-option OPTION an ssh -o option, such as HostKeyAlias=... (repeat as needed)
  --out DIR           where to keep the provisioning record (default: ./provisioned/<thing>)
  --thing-name NAME   AWS IoT thing name (default: t- followed by a new ULID)
  --policy NAME       AWS IoT policy for the certificate (default: helios-device-policy)
  --region REGION     AWS region (default: the AWS CLI's configured region)
  --role-alias NAME   AWS IoT role alias (default: helios-device-role-alias)
  --bootstrap-url URL the bootstrap service's base URL, an execute-api address ending in /v1
                      (default: the HeliosCloud stack's BootstrapUrl)
  --no-register       don't register with the bootstrap service at the end (register later with
                      register-device.sh)
USAGE
}

die() {
    echo "prepare-mudi: $*" >&2
    exit 1
}

ROUTER=
MAC=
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
        --host) ROUTER=${2:?}; shift 2 ;;
        --mac) MAC=$(echo "${2:?}" | tr 'A-F-' 'a-f:'); shift 2 ;;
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

[ -n "$ROUTER" ] || { usage >&2; die "--host is required"; }
[[ $ROUTER =~ ^root@[A-Za-z0-9.:_-]+$ ]] || die "--host must be root@ADDRESS: $ROUTER"
# Helios reads the AWS region for its public address check from an execute-api address.
[[ $BOOTSTRAP_URL =~ ^https://[a-z0-9]+\.execute-api\.[a-z0-9-]+\.amazonaws\.com/([A-Za-z0-9_-]+/)?v1$ ]] \
    || die "--bootstrap-url must be https://<id>.execute-api.<region>.amazonaws.com/<stage>/v1"
for tool in aws python3 openssl curl ssh tar; do
    command -v "$tool" >/dev/null || die "$tool not found"
done
[ -n "$REGION" ] || REGION=$(aws configure get region || true)
[ -n "$REGION" ] || die "no AWS region (--region REGION)"
aws sts get-caller-identity --query Arn --output text >/dev/null \
    || die "the AWS CLI has no working credentials (aws login; AWS_PROFILE=helios-provisioning)"

umask 077
WORK=$(mktemp -d "${TMPDIR:-/tmp}/helios-mudi.XXXXXXXX")
# One SSH connection for every step, so the router's password is asked once. In /tmp because a
# socket's path has to be short, and macOS's TMPDIR is long.
SSH_DIR=$(mktemp -d /tmp/helios-ssh.XXXXXXXX)
REMOTE=
CREATED=false
CERT_ARN=
INSTALLED=false
cleanup() {
    if [ -n "$REMOTE" ]; then
        router_ssh "rm -rf $REMOTE" 2>/dev/null || true
    fi
    ssh -o ControlPath="$SSH_DIR/s" -O exit "$ROUTER" 2>/dev/null || true
    rm -rf "$WORK" "$SSH_DIR"
    if $CREATED && ! $INSTALLED; then
        echo "prepare-mudi: nothing uses these now, so delete them: in AWS IoT, the thing $THING and
its certificate (${CERT_ARN:-if one was made}); here, the record $OUT" >&2
    fi
}
trap cleanup EXIT

# Runs a command on the router. The options given come first, so they win over these;
# macOS's bash 3.2 can't expand an empty array under set -u.
router_ssh() {
    # shellcheck disable=SC2029 # the callers pass the router's commands
    ssh ${SSH_OPTIONS[@]+"${SSH_OPTIONS[@]}"} -o ControlMaster=auto -o ControlPath="$SSH_DIR/s" \
        -o ControlPersist=600 "$ROUTER" "$@"
}

echo "== Checking $ROUTER"
# shellcheck disable=SC2016 # runs on the router
facts=$(router_ssh 'test -x /usr/lib/helios/helios || { echo no-package; exit 0; }
/usr/lib/helios/helios provision device-key --help >/dev/null 2>&1 || echo old-helios
test "$(id -u)" = 0 || echo not-root
grep -q " /tmp tmpfs " /proc/mounts || echo no-tmpfs
test -e /etc/helios/helios.toml && echo provisioned
test -n "$(ls -A /etc/helios/token/tokens 2>/dev/null)" && echo provisioned
ls -d /etc/helios/*.replaced >/dev/null 2>&1 && echo interrupted
ls -d /etc/helios/token/*.replaced >/dev/null 2>&1 && echo interrupted
echo "mac $(cat /sys/class/net/eth0/address 2>/dev/null)"') || die "can't reach $ROUTER over ssh"
if [[ $facts == *no-package* ]]; then
    die "the Helios package isn't installed on $ROUTER (opkg install; see mudi/README.md)"
elif [[ $facts == *old-helios* ]]; then
    die "the package on $ROUTER has no working 'helios provision device-key': install a newer one"
elif [[ $facts == *not-root* ]]; then
    die "$ROUTER isn't root"
elif [[ $facts == *no-tmpfs* ]]; then
    die "/tmp on $ROUTER isn't in RAM: the key would be written to its flash twice"
elif [[ $facts == *interrupted* ]]; then
    die "an earlier run on $ROUTER was interrupted (*.replaced in /etc/helios): see mudi/README.md"
elif [[ $facts == *provisioned* ]] && ! $REPLACE; then
    die "$ROUTER is already provisioned (/etc/helios); --replace replaces its identity"
fi
# Helios looks itself up by the address eth0 has now (bootstrap.mac_addresses = "assigned"): the
# chip's own is a placeholder.
if [ -z "$MAC" ]; then
    MAC=$(sed -n 's/^mac //p' <<<"$facts")
    [ -n "$MAC" ] || die "$ROUTER has no eth0"
    [[ $MAC =~ ^.[048c]: ]] \
        || die "eth0's address ($MAC) is a made-up one that can change; --mac registers it anyway"
fi
[[ $MAC =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ && $MAC != 00:00:00:00:00:00 ]] || die "not a MAC address: $MAC"
echo "eth0's MAC address: $MAC"
router_ssh 'cat /etc/helios/helios.toml.template' >"$WORK/template.toml" \
    || die "can't read the package's helios.toml.template on $ROUTER"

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

for n in 1 3; do
    root_ca "$n" >"$WORK/amazon-root-ca-$n.pem"
done
i=0
for n in 1 3; do
    fingerprint=$(openssl x509 -in "$WORK/amazon-root-ca-$n.pem" -noout -fingerprint -sha256 2>/dev/null \
        | sed 's/^.*=//') || true
    [ "$fingerprint" = "${ROOT_FINGERPRINTS[$i]}" ] \
        || die "no Amazon Root CA $n with the expected fingerprint on this computer"
    i=$((i + 1))
done
cat "$WORK/amazon-root-ca-1.pem" "$WORK/amazon-root-ca-3.pem" >"$WORK/amazon-root-cas.pem"

# The package's template with this device's values. Checked before anything is created.
mkdir "$WORK/in"
cp "$WORK/amazon-root-cas.pem" "$WORK/in/amazon-root-cas.pem"
python3 -I - "$WORK/template.toml" "$WORK/in/helios.toml" "$THING" "$BOOTSTRAP_URL" <<'PY' \
    || die "can't make helios.toml from the package's template"
import re, sys, time
template, out, thing, url = sys.argv[1:]
text = open(template, encoding="utf-8").read()
# The template's header describes the template.
text = re.sub(r"\A(#.*\n)+", "", text)
text, urls = re.subn(r'^url(\s*)=.*$', lambda m: f'url{m[1]}= "{url}"', text, flags=re.M)
if urls != 1:
    sys.exit(f"the template has {urls} url settings, not 1")
if not re.search(r'^interfaces\s*=\s*\["eth0"\]$', text, flags=re.M):
    sys.exit('the template doesn\'t have interfaces = ["eth0"]')
if re.search(r"^\[device\]", text, flags=re.M):
    sys.exit("the template already has a [device] section")
now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
with open(out, "w", encoding="utf-8") as f:
    f.write(f"""# Written by prepare-mudi.sh on {now} for {thing} (router, GL.iNet Mudi 7), from the
# package's helios.toml.template. No secrets are in this file. The bootstrap service supplies the
# token's labels and the AWS IoT endpoints.
{text.rstrip()}

[device]
# Also supplied by the bootstrap service; set here to cross-check it.
thing_name = "{thing}"
""")
PY

# --- Secrets, kept in the record -----------------------------------------------------------------

mkdir -p "$OUT"
chmod 0700 "$OUT"
echo "$THING" >"$OUT/thing-name"
mkdir "$WORK/send"
# 96 random bits, as provision-device.sh makes them; the SO PIN 128.
openssl rand -hex 12 >"$WORK/send/pin"
openssl rand -hex 16 >"$WORK/send/so-pin"
cp "$WORK/send/pin" "$WORK/send/so-pin" "$OUT/"
cp "$HERE/mudi/install-mudi.sh" "$WORK/send/install-mudi.sh"

# --- The router: token, device key and request ---------------------------------------------------

echo "== On $ROUTER: the token, device key and request"
# shellcheck disable=SC2016 # runs on the router
REMOTE=$(COPYFILE_DISABLE=1 tar -C "$WORK/send" --format=ustar -cf - . | router_ssh 'umask 077
dir=$(mktemp -d /tmp/helios-mudi.XXXXXX) && tar -C "$dir" -xf - && echo "$dir"') \
    || die "copying to $ROUTER failed"
if [[ ! $REMOTE =~ ^/tmp/helios-mudi\.[A-Za-z0-9]{6}$ ]]; then
    bad=$REMOTE
    REMOTE=
    die "unexpected folder on the router: $bad"
fi
rm -rf "$WORK/send"
router_ssh "sh $REMOTE/install-mudi.sh keygen $REMOTE $THING" \
    || die "the keygen step on $ROUTER failed (its output is above); nothing was created in AWS or changed on the router. The record $OUT can be deleted"
router_ssh "tar -C $REMOTE/out -cf - ." | tar -C "$WORK" -xf - \
    || die "couldn't fetch the request from $ROUTER"
for file in csr.pem challenge-key.pub.pem; do
    [ -s "$WORK/$file" ] || die "$ROUTER sent no $file"
    cp "$WORK/$file" "$OUT/$file"
done
# LibreSSL and OpenSSL word these differently, and neither fails on a bad signature in every
# version, so the output is what counts.
request=$(openssl req -in "$WORK/csr.pem" -noout -subject -verify 2>&1) || true
[[ $request == *"verify OK"* ]] || die "the request from $ROUTER has a bad signature: $request"
subject=$(sed -n 's/^subject=//p' <<<"$request")
[[ $subject =~ CN[[:space:]]*=[[:space:]]*$THING$ ]] || die "the request from $ROUTER isn't for CN=$THING: $subject"

# --- AWS IoT ---------------------------------------------------------------------------------------

echo "== Certificate"
aws iot create-thing --region "$REGION" --thing-name "$THING" >/dev/null
CREATED=true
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

# The RegisterDevice body, as provision-device.sh writes it.
python3 -I - "$OUT" "$THING" "$REGION" "$IOT_ENDPOINT" "$CREDENTIALS_ENDPOINT" "$ROLE_ALIAS" \
    "$MAC" <<'PY'
import json, sys
out, thing, region, iot, creds, alias, mac = sys.argv[1:]
body = {
    "thingName": thing,
    "role": "router",
    "macs": [mac],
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

# --- The router: certificate, config, start --------------------------------------------------------

echo "== On $ROUTER: the certificate, config and start"
cp "$OUT/certificate.pem" "$WORK/in/certificate.pem"
COPYFILE_DISABLE=1 tar -C "$WORK" --format=ustar -cf - in | router_ssh "tar -C $REMOTE -xf -" \
    || die "copying to $ROUTER failed"
replace=
$REPLACE && replace=--replace
router_ssh "sh $REMOTE/install-mudi.sh install $REMOTE $THING $replace" \
    || die "the install step on $ROUTER failed (its output is above)"
INSTALLED=true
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

== Done: $THING on $ROUTER
Record:  $OUT
  so-pin                the token's SO PIN (0600)
  $( $REGISTERED && echo "registered-device.json the record as registered (no PIN)" || echo "pin                   the token's user PIN (0600) until the device is registered" )
  certificate.pem, certificate-arn, csr.pem, challenge-key.pub.pem, register-device.json
Helios on the router retries until the bootstrap service knows it; its log is
/var/log/helios/helios.log.
DONE
