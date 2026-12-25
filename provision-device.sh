#!/bin/bash
# Provisions a Helios device on this computer (LLD 1, section 4.9: provisioning on a separate
# computer, decided 2026-11-20) and writes the result where the device picks it up:
#
#   --target scanner  the PROXmobil3's USB drive (provision-scanner.sh runs this)
#   --target board    a staging directory for a Debian board (role transcoder), which
#                     prepare-board.sh copies onto the board's SD card for its first boot
#   --target nas      a staging directory for a Synology NAS running the Helios package (role
#                     transcoder), which prepare-nas.sh installs on the NAS over SSH
#
# Follows Device Certificate Provisioning, Option A, with the token built in a tmpfs working
# directory here, never directly on the drive or card:
#
#   1. creates the SoftHSM2 token "helios" with a random user PIN and SO PIN;
#   2. generates the device key (P-256, CKA_ID 01, "device-key") inside the token;
#   3. signs a CSR with it and gets the certificate from AWS IoT (create-thing,
#      create-certificate-from-csr, attach-thing-principal, attach-policy), then stores the
#      certificate in the token. A scanner's certificate also gets helios-scanner-policy, and
#      its role alias is helios-scanner-role-alias: its credentials can do the SOBA ticket
#      check-in and nothing else (Helios LLD 14; helios-cloud's ScannerAccess stack);
#   4. creates the PIN-less challenge key (CKA_ID 02) with `helios provision challenge-key`;
#   5. checks everything with `helios provision verify`;
#   6. scanner: writes the token to the drive's helios/softhsm/tokens (tokens.new, synced,
#      checked, then swapped in, as save-token.sh does), and helios.toml and the Amazon root
#      CAs to helios/etc/. Board and NAS: write tokens/, helios.toml and amazon-root-cas.pem to
#      the staging directory (which should be in tmpfs: it holds the device key);
#   7. keeps a provisioning record outside the drive (--out): the thing name, certificate,
#      challenge public key, the RegisterDevice body for the bootstrap service, and the PIN
#      and SO PIN (mode 0600) until the device is registered. A board or NAS also gets its own
#      console password (LLD 13): random, kept only in the record (console-password, 0600),
#      with only its Argon2id hash in helios.toml's [modules.web];
#   8. registers the device with the bootstrap service's admin API (register-device.sh), which
#      then holds the PIN, and deletes the record's pin file;
#   9. deletes the working copy of the token, which holds the device key.
#
# Needs: softhsm2 (2.6.1, the scanner's version), opensc (pkcs11-tool), openssl 3 with
# pkcs11-provider, python3, curl 7.75 or later (--aws-sigv4), the AWS CLI with
# iot:CreateThing, iot:CreateCertificateFromCsr, iot:AttachThingPrincipal, iot:AttachPolicy,
# iot:DescribeEndpoint and execute-api:Invoke on RegisterDevice (the helios-provisioning role:
# AWS_PROFILE=helios-provisioning), and an x86-64 build of helios (cargo build --release in
# the helios repo; for a board or NAS, with --features module-web, which hashes the console
# password).
#
# PINs are passed to softhsm2-util and pkcs11-tool as arguments, as the provisioning doc
# does, so they are briefly visible in the process list. Run this on a single-user computer.
set -euo pipefail

usage() {
    cat <<USAGE
Usage: $0 --target scanner --drive DIR --mac MAC [--mac MAC ...] [options]
       $0 --target board --stage DIR --role ROLE --mac MAC [--mac MAC ...] [options]
       $0 --target nas --stage DIR --console-name NAME --mac MAC [--mac MAC ...] [options]

  --target TARGET     scanner (the USB drive), board (a staging directory for an SD card) or
                      nas (a staging directory for prepare-nas.sh)
  --drive DIR         scanner: its USB drive (label MP_SD), mounted on this computer
  --stage DIR         board, nas: an empty directory, preferably in tmpfs, for the token and config
  --role ROLE         board: transcoder (the scanner's role is scanner)
  --console-name NAME board, nas: its short name for the on-device console ([modules.web] name: 1
                      to 56 lower-case letters, digits and -); a board publishes helios-NAME.local
  --mac MAC           a built-in MAC address of the device (repeat for each adapter), for
                      the bootstrap service record
  --out DIR           where to keep the provisioning record (default: ./provisioned/<thing>)
  --thing-name NAME   AWS IoT thing name (default: t- followed by a new ULID)
  --policy NAME       AWS IoT policy for the certificate (default: helios-device-policy)
  --scanner-policy NAME
                      scanner: the second AWS IoT policy, for its role alias (default:
                      helios-scanner-policy; "" for none)
  --region REGION     AWS region (default: the AWS CLI's configured region)
  --role-alias NAME   AWS IoT role alias (default: helios-scanner-role-alias for a scanner,
                      helios-device-role-alias for a board or NAS)
  --helios PATH       x86-64 helios binary (default: helios on PATH)
  --module PATH       this computer's SoftHSM2 module (default: /usr/lib/softhsm/libsofthsm2.so)
  --pkcs11-provider PATH
                      OpenSSL's pkcs11-provider module (default: pkcs11.so in OpenSSL's
                      modules directory), for example from an unpacked
                      'apt download pkcs11-provider' when it can't be installed
  --gps-device PATH   board: the GPS receiver gpsd should open, for [modules.gps] device (a USB
                      serial bridge gpsd's hotplug rules don't know, such as the MCP2221's
                      /dev/serial/by-id/... path). Leave out for receivers gpsd finds itself
  --replace           scanner: replace a token that is already on the drive
  --bootstrap-url URL the bootstrap service's base URL, ending in /v1, for helios.toml and the
                      registration (default: the HeliosCloud stack's BootstrapUrl)
  --no-register       don't register the device with the bootstrap service at the end
                      (register later with register-device.sh)
  --test-certificate  testing only: sign the certificate with a throwaway local CA instead of
                      AWS IoT. Nothing is created in AWS, and the device can't connect
USAGE
}

die() {
    echo "provision-device: $*" >&2
    exit 1
}

TARGET=
DRIVE=
STAGE=
ROLE=
CONSOLE_NAME=
MACS=()
OUT=
THING=
POLICY=helios-device-policy
# A scanner's own access (helios-cloud's ScannerAccess stack): the check-in's DynamoDB tables.
SCANNER_POLICY=helios-scanner-policy
REGION=
ROLE_ALIAS=
HELIOS=helios
MODULE=/usr/lib/softhsm/libsofthsm2.so
PROVIDER=
REPLACE=false
GPS_DEVICE=
TEST_CERT=false
# The HeliosCloud stack's BootstrapUrl output: the default execute-api domain, for now
# (Bootstrap API, section 7).
BOOTSTRAP_URL=https://p3u8fqa24c.execute-api.us-west-2.amazonaws.com/dev/v1
REGISTER=true

while [ $# -gt 0 ]; do
    case $1 in
        --target) TARGET=${2:?}; shift 2 ;;
        --drive) DRIVE=${2:?}; shift 2 ;;
        --stage) STAGE=${2:?}; shift 2 ;;
        --role) ROLE=${2:?}; shift 2 ;;
        --console-name) CONSOLE_NAME=${2:?}; shift 2 ;;
        --mac) MACS+=("$(echo "${2:?}" | tr 'A-F-' 'a-f:')"); shift 2 ;;
        --out) OUT=${2:?}; shift 2 ;;
        --thing-name) THING=${2:?}; shift 2 ;;
        --policy) POLICY=${2:?}; shift 2 ;;
        --scanner-policy) SCANNER_POLICY=${2?}; shift 2 ;;
        --region) REGION=${2:?}; shift 2 ;;
        --role-alias) ROLE_ALIAS=${2:?}; shift 2 ;;
        --helios) HELIOS=${2:?}; shift 2 ;;
        --module) MODULE=${2:?}; shift 2 ;;
        --pkcs11-provider) PROVIDER=${2:?}; shift 2 ;;
        --replace) REPLACE=true; shift ;;
        --gps-device) GPS_DEVICE=${2:?}; shift 2 ;;
        --test-certificate) TEST_CERT=true; shift ;;
        --bootstrap-url) BOOTSTRAP_URL=${2:?}; shift 2 ;;
        --no-register) REGISTER=false; shift ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; die "unknown option: $1" ;;
    esac
done

# --- Checks, before anything is created -------------------------------------------------------

[ ${#MACS[@]} -gt 0 ] || { usage >&2; die "at least one --mac is required"; }
if [ -n "$GPS_DEVICE" ]; then
    [ "$TARGET" = board ] || die "--gps-device is for --target board"
    [[ $GPS_DEVICE =~ ^/[A-Za-z0-9._:/+@-]+$ ]] || die "not a device path: $GPS_DEVICE"
fi
case $TARGET in
    scanner)
        ROLE=scanner
        [ -n "$DRIVE" ] || { usage >&2; die "--drive is required for --target scanner"; }
        if [ ! -f "$DRIVE/autorun.sh" ] || [ ! -d "$DRIVE/helios" ]; then
            die "$DRIVE doesn't look like the scanner's drive (no autorun.sh and helios/)"
        fi
        if [ ! -f "$DRIVE/helios/bin/helios" ] \
            || [ ! -f "$DRIVE/helios/lib/softhsm/libsofthsm2.so" ]; then
            die "$DRIVE has no Helios binaries (helios/bin/helios, helios/lib/softhsm/libsofthsm2.so)"
        fi
        MASTER=$DRIVE/helios/softhsm/tokens
        if [ -d "$MASTER" ] || [ -d "$MASTER.new" ] || [ -d "$MASTER.old" ]; then
            $REPLACE || die "the drive already has a token ($MASTER); use --replace to replace it"
        fi
        ;;
    board)
        [ -n "$STAGE" ] || { usage >&2; die "--stage is required for --target board"; }
        case $ROLE in
            transcoder) ;;
            *) usage >&2; die "--role must be transcoder for --target board" ;;
        esac
        [ -d "$STAGE" ] || die "$STAGE isn't a directory"
        [ -z "$(ls -A "$STAGE")" ] || die "$STAGE isn't empty"
        [ -n "$CONSOLE_NAME" ] || { usage >&2; die "--console-name is required for --target board"; }
        # Helios's rule for [modules.web] name; the hostname helios-NAME stays within 63.
        [[ $CONSOLE_NAME =~ ^[a-z0-9]([a-z0-9-]{0,54}[a-z0-9])?$ ]] \
            || die "--console-name must be 1 to 56 lower-case letters, digits and -, not starting or ending with -"
        ;;
    nas)
        [ -n "$STAGE" ] || { usage >&2; die "--stage is required for --target nas"; }
        # The bootstrap service knows two roles; a NAS streams and relays like a board.
        case ${ROLE:-transcoder} in
            transcoder) ROLE=transcoder ;;
            *) usage >&2; die "--role must be transcoder for --target nas" ;;
        esac
        [ -d "$STAGE" ] || die "$STAGE isn't a directory"
        [ -z "$(ls -A "$STAGE")" ] || die "$STAGE isn't empty"
        [ -n "$CONSOLE_NAME" ] || { usage >&2; die "--console-name is required for --target nas"; }
        [[ $CONSOLE_NAME =~ ^[a-z0-9]([a-z0-9-]{0,54}[a-z0-9])?$ ]] \
            || die "--console-name must be 1 to 56 lower-case letters, digits and -, not starting or ending with -"
        ;;
    *) usage >&2; die "--target must be scanner, board or nas" ;;
esac
if [ -z "$ROLE_ALIAS" ]; then
    if [ "$TARGET" = scanner ] && [ -n "$SCANNER_POLICY" ]; then
        ROLE_ALIAS=helios-scanner-role-alias
    else
        ROLE_ALIAS=helios-device-role-alias
    fi
fi
[ "$TARGET" = scanner ] || SCANNER_POLICY=
[ "$TARGET" != scanner ] || [ -z "$CONSOLE_NAME" ] || die "--console-name is for --target board or nas"
for mac in "${MACS[@]}"; do
    [[ $mac =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] || die "not a MAC address: $mac"
done
if [ ${#MACS[@]} -gt 8 ]; then
    die "at most 8 MAC addresses"
fi

for tool in softhsm2-util pkcs11-tool openssl python3 sha256sum; do
    command -v "$tool" >/dev/null || die "$tool not found"
done
command -v "$HELIOS" >/dev/null || die "helios not found (--helios PATH)"
if [ "$TARGET" != scanner ]; then
    "$HELIOS" web hash-password --help >/dev/null 2>&1 \
        || die "$HELIOS has no web module, for the console password (cargo build --release --features module-web)"
fi
[ -f "$MODULE" ] || die "no SoftHSM2 module at $MODULE (--module PATH)"
version=$(softhsm2-util --version)
[ "$version" = 2.6.1 ] || echo "warning: SoftHSM2 $version here; the scanner has 2.6.1" >&2
if [ -z "$PROVIDER" ]; then
    PROVIDER=$(openssl version -m | sed -n 's/^MODULESDIR: "\(.*\)"$/\1/p')/pkcs11.so
fi
[ -f "$PROVIDER" ] \
    || die "no pkcs11-provider at $PROVIDER (Debian package pkcs11-provider, or --pkcs11-provider PATH)"
# OpenSSL's config needs an absolute module path.
PROVIDER=$(realpath "$PROVIDER")
ROOT_CAS=(/etc/ssl/certs/Amazon_Root_CA_1.pem /etc/ssl/certs/Amazon_Root_CA_3.pem)
for ca in "${ROOT_CAS[@]}"; do
    [ -f "$ca" ] || die "$ca not found (Debian package ca-certificates)"
done
if ! $TEST_CERT; then
    command -v aws >/dev/null || die "the AWS CLI isn't installed"
    [ -n "$REGION" ] || REGION=$(aws configure get region || true)
    [ -n "$REGION" ] || die "no AWS region (--region REGION)"
    aws sts get-caller-identity --query Arn --output text >/dev/null \
        || die "the AWS CLI has no working credentials"
fi
[ -n "$REGION" ] || REGION=us-west-2

if [ -z "$THING" ]; then
    # t- and a ULID: milliseconds and 80 random bits, Crockford Base32 (provisioning doc).
    THING=$(python3 -c 'import os,time;n=(int(time.time()*1000)<<80)|int.from_bytes(os.urandom(10),"big");a="0123456789ABCDEFGHJKMNPQRSTVWXYZ";print("t-"+"".join(a[(n>>(5*i))&31] for i in range(25,-1,-1)))')
fi
[[ $THING =~ ^[a-zA-Z0-9:_-]{1,128}$ ]] || die "not a valid thing name: $THING"
[ -n "$OUT" ] || OUT=./provisioned/$THING
[ -e "$OUT" ] && die "$OUT already exists"

# --- Working directory in tmpfs; removed on exit, since it holds the device key ---------------

WORK=$(mktemp -d /dev/shm/helios-provision.XXXXXXXX)
trap 'rm -rf "$WORK"' EXIT
chmod 0700 "$WORK"
umask 077
mkdir -p "$OUT"
chmod 0700 "$OUT"
echo "$THING" >"$OUT/thing-name"

export SOFTHSM2_CONF=$WORK/softhsm2.conf
mkdir "$WORK/tokens"
cat >"$SOFTHSM2_CONF" <<CONF
directories.tokendir = $WORK/tokens
objectstore.backend = file
log.level = ERROR
slots.removable = false
CONF

TOKEN=helios
KEY=device-key
CHALLENGE=challenge-key
# 96 random bits. pkcs11-provider 1.0 misreads longer PINs from a pin-source file (a 32-character
# PIN fails C_Login, 24 works), which the CSR step below uses.
PIN=$(openssl rand -hex 12)
SO_PIN=$(openssl rand -hex 16)
printf '%s' "$PIN" >"$WORK/pin"
printf '%s\n' "$PIN" >"$OUT/pin"
printf '%s\n' "$SO_PIN" >"$OUT/so-pin"

echo "== Token \"$TOKEN\" for $THING"
softhsm2-util --init-token --free --label "$TOKEN" --pin "$PIN" --so-pin "$SO_PIN" >/dev/null
pkcs11-tool --module "$MODULE" --token-label "$TOKEN" --login --pin "$PIN" \
    --keypairgen --key-type EC:prime256v1 --id 01 --label "$KEY" >/dev/null
echo "device key generated in the token"

# OpenSSL reaches the key through pkcs11-provider. SoftHSM2 uses OpenSSL itself, and tearing
# it down inside the openssl process crashes at exit, so the provider is configured with
# pkcs11-provider's SoftHSM quirks (no-deinit).
cat >"$WORK/openssl.cnf" <<CNF
openssl_conf = openssl_init
[openssl_init]
providers = provider_sect
[provider_sect]
default = default_sect
pkcs11 = pkcs11_sect
[default_sect]
activate = 1
[pkcs11_sect]
module = $PROVIDER
pkcs11-module-path = $MODULE
pkcs11-module-quirks = no-deinit no-operation-state
activate = 1
CNF
OPENSSL_CONF=$WORK/openssl.cnf openssl req -new \
    -key "pkcs11:token=$TOKEN;object=$KEY;type=private?pin-source=file:$WORK/pin" \
    -subj "/CN=$THING" -out "$OUT/csr.pem"

echo "== Certificate"
if $TEST_CERT; then
    echo "TEST CERTIFICATE: signed by a throwaway local CA, not AWS IoT" | tee "$OUT/TEST-CERTIFICATE"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$WORK/test-ca.key" -out "$WORK/test-ca.pem" -subj "/CN=Helios test CA" \
        -days 30 2>/dev/null
    openssl x509 -req -in "$OUT/csr.pem" -CA "$WORK/test-ca.pem" -CAkey "$WORK/test-ca.key" \
        -days 30 -out "$OUT/certificate.pem" 2>/dev/null
    IOT_ENDPOINT="test-ats.iot.$REGION.amazonaws.com"
    CREDENTIALS_ENDPOINT="test.credentials.iot.$REGION.amazonaws.com"
else
    aws iot create-thing --region "$REGION" --thing-name "$THING" >/dev/null
    echo "created thing $THING"
    CERT_ARN=$(aws iot create-certificate-from-csr --region "$REGION" \
        --certificate-signing-request "file://$OUT/csr.pem" --set-as-active \
        --certificate-pem-outfile "$OUT/certificate.pem" \
        --query certificateArn --output text)
    echo "$CERT_ARN" >"$OUT/certificate-arn"
    echo "created certificate $CERT_ARN"
    aws iot attach-thing-principal --region "$REGION" --thing-name "$THING" \
        --principal "$CERT_ARN"
    aws iot attach-policy --region "$REGION" --policy-name "$POLICY" --target "$CERT_ARN"
    echo "attached it to $THING and policy $POLICY"
    if [ -n "$SCANNER_POLICY" ]; then
        aws iot attach-policy --region "$REGION" --policy-name "$SCANNER_POLICY" \
            --target "$CERT_ARN"
        echo "attached policy $SCANNER_POLICY (role alias $ROLE_ALIAS)"
    fi
    IOT_ENDPOINT=$(aws iot describe-endpoint --region "$REGION" \
        --endpoint-type iot:Data-ATS --query endpointAddress --output text)
    CREDENTIALS_ENDPOINT=$(aws iot describe-endpoint --region "$REGION" \
        --endpoint-type iot:CredentialProvider --query endpointAddress --output text)
fi
openssl x509 -in "$OUT/certificate.pem" -outform DER -out "$WORK/certificate.der"
pkcs11-tool --module "$MODULE" --token-label "$TOKEN" --login --pin "$PIN" \
    --write-object "$WORK/certificate.der" --type cert --id 01 --label "$KEY" >/dev/null
echo "certificate stored in the token"

echo "== Challenge key"
"$HELIOS" provision challenge-key --module "$MODULE" --token-label "$TOKEN" \
    --label "$CHALLENGE" --id 02 --pin-file "$WORK/pin" --out "$OUT/challenge-key.pub.pem"

echo "== Verify"
"$HELIOS" provision verify --module "$MODULE" --token-label "$TOKEN" --key-label "$KEY" \
    --challenge-label "$CHALLENGE" --thing-name "$THING" --pin-file "$WORK/pin"

# --- Output -----------------------------------------------------------------------------------

if [ "$TARGET" = scanner ]; then
    echo "== Writing to $DRIVE"
    mkdir -p "$DRIVE/helios/etc" "$DRIVE/helios/softhsm"
    cat "${ROOT_CAS[@]}" >"$DRIVE/helios/etc/amazon-root-cas.pem.new"
    cat >"$DRIVE/helios/etc/helios.toml.new" <<TOML
# Written by provision-scanner.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ) for $THING.
# LLD 1, section 3. autorun.sh copies this to /etc/helios/helios.toml at boot.

[bootstrap]
url        = "$BOOTSTRAP_URL"
ca         = "/etc/helios/amazon-root-cas.pem"
interfaces = "auto"
challenge_key_label = "$CHALLENGE"

[device]
# Also supplied by the bootstrap service; set here to cross-check it.
thing_name = "$THING"

[identity]
# The scanner's root filesystem is read-only: autorun.sh puts SoftHSM2 in tmpfs.
pkcs11_module = "/run/helios/lib/softhsm/libsofthsm2.so"
token_label   = "$TOKEN"
key_label     = "$KEY"
certificate   = "token"
pin           = "bootstrap"

[aws]
region               = "$REGION"
iot_endpoint         = "$IOT_ENDPOINT"
credentials_endpoint = "$CREDENTIALS_ENDPOINT"
role_alias           = "$ROLE_ALIAS"
root_ca              = "/etc/helios/amazon-root-cas.pem"

[modules.display]
# The scanner screen (LLD 9); needs a Helios built with --features module-display. autorun.sh
# detaches the kernel console, adds helios to the video group, and copies the drive's
# helios/fonts/ (the licensed Roobert TW Bold) to /run/helios/fonts. Without that font file,
# Helios uses its built-in Noto Sans Bold.
enabled = true
time_zone = "America/Los_Angeles"
bold_font = "/run/helios/fonts/RoobertTW-Bold.otf"

[modules.usb]
# USB devices (LLD 5); needs a Helios built with --features module-usb. Here it reports the
# hub, the barcode engine's FTDI and the PROXdongl3 drive (MP_SD, mounted at mp_sd_mount).
enabled = true
mp_sd_mount = "/init/efad/mp_sd"
TOML
    mv "$DRIVE/helios/etc/amazon-root-cas.pem.new" "$DRIVE/helios/etc/amazon-root-cas.pem"
    mv "$DRIVE/helios/etc/helios.toml.new" "$DRIVE/helios/etc/helios.toml"

    # The token: as save-token.sh does on the scanner. FAT has no journal, so tokens.new is
    # synced and checked before it replaces tokens; autorun.sh uses tokens, tokens.new, then
    # tokens.old.
    rm -rf "$MASTER.new"
    cp -r "$WORK/tokens" "$MASTER.new"
    sync
    diff -r "$WORK/tokens" "$MASTER.new" >/dev/null || die "the token copy on the drive differs"
    if [ -d "$MASTER" ]; then
        rm -rf "$MASTER.old"
        mv "$MASTER" "$MASTER.old"
    fi
    mv "$MASTER.new" "$MASTER"
    sync
    rm -rf "$MASTER.old"
    sync
    echo "token written to $MASTER"
else
    echo "== Writing to $STAGE"
    # The console password: 8 random lower-case letters and digits (owner, 2026-11-28: short
    # enough to type on a phone; Helios slows wrong guesses), kept only in the record.
    # helios.toml gets its Argon2id hash, made by helios itself from stdin.
    python3 -c 'import secrets,string;print("".join(secrets.choice(string.ascii_lowercase+string.digits) for _ in range(8)))' \
        >"$OUT/console-password"
    CONSOLE_HASH=$("$HELIOS" web hash-password --password-file - <"$OUT/console-password")
    [[ $CONSOLE_HASH == "\$argon2id\$"* ]] || die "helios web hash-password didn't print a hash"
    cat "${ROOT_CAS[@]}" >"$STAGE/amazon-root-cas.pem"
fi
if [ "$TARGET" = nas ]; then
    # The Synology package's config (helios's dist/synology/helios.toml, with this device's
    # values). prepare-nas.sh installs it as /var/packages/helios/etc/helios.toml.
    cat >"$STAGE/helios.toml" <<TOML
# Written by provision-device.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ) for $THING ($ROLE, Synology NAS).
# LLD 1, section 3. The package's folders:
#
#   /var/packages/helios/target   the package's files (replaced on upgrade)
#   /var/packages/helios/etc      this config, the SoftHSM config, the root CAs (kept)
#   /var/packages/helios/var      the token, cameras, stream state, logs (kept)

[bootstrap]
url        = "$BOOTSTRAP_URL"
ca         = "/var/packages/helios/etc/amazon-root-cas.pem"
interfaces = "auto"
challenge_key_label = "$CHALLENGE"

[device]
# Also supplied by the bootstrap service; set here to cross-check it.
thing_name = "$THING"

[identity]
pkcs11_module = "/var/packages/helios/target/softhsm2/lib/libsofthsm2.so"
token_label   = "$TOKEN"
key_label     = "$KEY"
certificate   = "token"
pin           = "bootstrap"
# token_copy stays "direct": the NAS's disks don't lose power with the token half written, and
# SoftHSM uses the token in /var/packages/helios/var/tokens.

[aws]
region               = "$REGION"
iot_endpoint         = "$IOT_ENDPOINT"
credentials_endpoint = "$CREDENTIALS_ENDPOINT"
role_alias           = "$ROLE_ALIAS"
root_ca              = "/var/packages/helios/etc/amazon-root-cas.pem"

[modules.ptz]
# PTZ cameras on the LAN over VISCA over IP: presets and home, added through the Control API.
enabled = true
store = "/var/packages/helios/var/ptz/cameras.json"

[modules.web]
# The Helios console on the local network (LLD 13): http://<the NAS's address>:8080/. Plain HTTP,
# private and link-local addresses only; DSM's firewall ("Helios console") decides the rest.
# The device password is in the provisioning record (console-password); this is its hash.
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
    cp -r "$WORK/tokens" "$STAGE/tokens"
    diff -r "$WORK/tokens" "$STAGE/tokens" >/dev/null || die "the token copy in $STAGE differs"
    echo "token, helios.toml and amazon-root-cas.pem written to $STAGE"
elif [ "$TARGET" = board ]; then
    cat >"$STAGE/helios.toml" <<TOML
# Written by provision-device.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ) for $THING ($ROLE).
# LLD 1, section 3. The board's first boot installs this as /etc/helios/helios.toml.

[bootstrap]
url        = "$BOOTSTRAP_URL"
ca         = "/etc/helios/amazon-root-cas.pem"
interfaces = "auto"
challenge_key_label = "$CHALLENGE"

[device]
# Also supplied by the bootstrap service; set here to cross-check it.
thing_name = "$THING"

[identity]
pkcs11_module = "/usr/lib/softhsm/libsofthsm2.so"
token_label   = "$TOKEN"
key_label     = "$KEY"
certificate   = "token"
pin           = "bootstrap"
# SoftHSM works on a tmpfs copy of the token; the master on disk is written only when Helios
# changes the token, so a power cut can't destroy it (LLD 1, section 4.12; Helios 0.7.0 and later;
# power-cut tested on the Orange Pi 2026-11-22).
token_copy    = "tmpfs"

[aws]
region               = "$REGION"
iot_endpoint         = "$IOT_ENDPOINT"
credentials_endpoint = "$CREDENTIALS_ENDPOINT"
role_alias           = "$ROLE_ALIAS"
root_ca              = "/etc/helios/amazon-root-cas.pem"

[modules.usb]
# USB devices (LLD 5): USB Ethernet and cellular uplinks, cameras, audio and the GPS. The
# boards' package is built with --features module-usb.
enabled = true

[modules.net]
# Network interfaces, addresses, default routes and Wi-Fi (LLD 3).
enabled = true

[modules.gps]
# The position, from gpsd (LLD 10; Helios 0.8.0 and later). Without a receiver the gps shadow
# says so; gpsd is installed at first boot.
enabled = true
$( [ -n "$GPS_DEVICE" ] && echo "device = \"$GPS_DEVICE\"" || echo '# device = "/dev/serial/by-id/..."   # a receiver gpsd doesn'"'"'t find by itself' )

[modules.web]
# The Helios console on the local network, with no internet (LLD 13): http://helios-$CONSOLE_NAME.local:8080/
# (the board's hostname is helios-$CONSOLE_NAME). Plain HTTP, private and link-local addresses only.
# The device password is in the provisioning record (console-password); this is its hash.
enabled = true
name = "$CONSOLE_NAME"
listen = "0.0.0.0:8080"
password_hash = "$CONSOLE_HASH"
TOML
    cp -r "$WORK/tokens" "$STAGE/tokens"
    diff -r "$WORK/tokens" "$STAGE/tokens" >/dev/null || die "the token copy in $STAGE differs"
    echo "token, helios.toml and amazon-root-cas.pem written to $STAGE"
fi

# --- The record --------------------------------------------------------------------------------

python3 - "$OUT" "$THING" "$ROLE" "$TOKEN" "$KEY" "$CHALLENGE" "$REGION" "$IOT_ENDPOINT" \
    "$CREDENTIALS_ENDPOINT" "$ROLE_ALIAS" "${MACS[@]}" <<'PY'
import json, sys
out, thing, role, token, key, challenge, region, iot, creds, alias, *macs = sys.argv[1:]
body = {
    "thingName": thing,
    "role": role,
    "macs": sorted(set(macs)),
    "token": {"tokenLabel": token, "keyLabel": key, "challengeKeyLabel": challenge},
    "challenge": {"required": False,
                  "publicKeyPem": open(f"{out}/challenge-key.pub.pem").read()},
    "aws": {"region": region, "iotEndpoint": iot, "credentialsEndpoint": creds,
            "roleAlias": alias},
}
with open(f"{out}/register-device.json", "w") as f:
    json.dump(body, f, indent=2)
    f.write("\n")
PY

# --- Registration with the bootstrap service (Bootstrap API, section 8, step 3) ----------------

REGISTERED=false
if $TEST_CERT; then
    echo "not registering: --test-certificate (the certificate isn't from AWS IoT)"
elif ! $REGISTER; then
    echo "not registering: --no-register"
else
    echo "== Registering with $BOOTSTRAP_URL"
    if "$(dirname "$0")/register-device.sh" "$OUT" --bootstrap-url "$BOOTSTRAP_URL"; then
        REGISTERED=true
    else
        echo "registration failed; retry with: $(dirname "$0")/register-device.sh $OUT" >&2
    fi
fi

cat <<DONE

== Done: $THING ($ROLE)
$( [ "$TARGET" = scanner ] && echo "Drive:   $MASTER, $DRIVE/helios/etc/helios.toml, amazon-root-cas.pem" || echo "Stage:   $STAGE (tokens/, helios.toml, amazon-root-cas.pem): holds the device key" )
Record:  $OUT
  register-device.json  RegisterDevice body for the bootstrap admin API (without the PIN)
  $( $REGISTERED && echo "registered-device.json the record as registered (deviceId, no PIN)" || echo "pin                   the token's user PIN (0600) until the device is registered" )
  so-pin                the token's SO PIN (0600)
$( [ "$TARGET" = board ] && echo "  console-password      the on-device console's password (0600): http://helios-$CONSOLE_NAME.local:8080/" )
$( [ "$TARGET" = nas ] && echo "  console-password      the console's password (0600): http://<the NAS's address>:8080/" )
  certificate.pem, challenge-key.pub.pem, csr.pem, thing-name$( $TEST_CERT || echo ", certificate-arn")

Next: $( $REGISTERED || echo "register the device (register-device.sh), then " )$( [ "$TARGET" = scanner ] && echo "put the drive back in
the scanner and boot it; check with helios provision verify --bootstrap there." )$( [ "$TARGET" = board ] && echo "copy the stage to the
board's card (prepare-board.sh does) and delete it." )$( [ "$TARGET" = nas ] && echo "install the stage on the
NAS (prepare-nas.sh does) and delete it." )
The working copy of the token on this computer is deleted on exit.
DONE
