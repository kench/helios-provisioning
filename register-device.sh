#!/bin/bash
# Registers a provisioned device with the bootstrap service (Bootstrap API, section 8, step 3):
# RegisterDevice on the admin API, from the record provision-scanner.sh keeps
# (register-device.json and pin). provision-scanner.sh runs it at the end; run it by hand to
# retry a registration that failed.
#
# The request is signed with SigV4 as the AWS CLI's current credentials. Use the provisioning
# role, which may call RegisterDevice and GetDevice only:
#
#   AWS_PROFILE=helios-provisioning ./register-device.sh provisioned/<thing>
#
# The PIN is never put on a command line: the body and the curl config (with the temporary
# credentials) are written to a tmpfs directory that is removed on exit. After a successful
# registration the record's pin file is deleted, since the service now holds the PIN (keep it
# with --keep-pin). The so-pin file stays.
set -euo pipefail

usage() {
    cat <<USAGE
Usage: $0 RECORD_DIR [--bootstrap-url URL] [--keep-pin]

  RECORD_DIR          the provisioning record (register-device.json, pin)
  --bootstrap-url URL the bootstrap service's base URL, ending in /v1
                      (default: $DEFAULT_BOOTSTRAP_URL)
  --keep-pin          don't delete RECORD_DIR/pin after registering
USAGE
}

die() {
    echo "register-device: $*" >&2
    exit 1
}

# The HeliosCloud stack's BootstrapUrl output: the default execute-api domain, for now
# (Bootstrap API, section 7).
DEFAULT_BOOTSTRAP_URL=https://p3u8fqa24c.execute-api.us-west-2.amazonaws.com/dev/v1

RECORD=
URL=$DEFAULT_BOOTSTRAP_URL
KEEP_PIN=false
while [ $# -gt 0 ]; do
    case $1 in
        --bootstrap-url) URL=${2:?}; shift 2 ;;
        --keep-pin) KEEP_PIN=true; shift ;;
        -h | --help) usage; exit 0 ;;
        -*) usage >&2; die "unknown option: $1" ;;
        *) [ -z "$RECORD" ] || die "only one RECORD_DIR"; RECORD=$1; shift ;;
    esac
done
[ -n "$RECORD" ] || { usage >&2; die "RECORD_DIR is required"; }
[ -f "$RECORD/register-device.json" ] || die "$RECORD/register-device.json not found"
[ -f "$RECORD/pin" ] || die "$RECORD/pin not found (already registered?)"
[[ $URL =~ ^https://([a-z0-9]+)\.execute-api\.([a-z0-9-]+)\.amazonaws\.com/ ]] \
    || die "not an execute-api URL: $URL"
REGION=${BASH_REMATCH[2]}
for tool in aws curl python3; do
    command -v "$tool" >/dev/null || die "$tool not found"
done

# tmpfs where there is one (Linux); macOS has none, and gets a private temporary folder.
if [ -d /dev/shm ]; then
    WORK=$(mktemp -d /dev/shm/helios-register.XXXXXXXX)
else
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/helios-register.XXXXXXXX")
fi
trap 'rm -rf "$WORK"' EXIT
chmod 0700 "$WORK"
umask 077

# The RegisterDevice body: the record's, plus the PIN.
python3 - "$RECORD/register-device.json" "$RECORD/pin" "$WORK/body.json" <<'PY'
import json, sys
body_path, pin_path, out = sys.argv[1:]
body = json.load(open(body_path))
body["pin"] = open(pin_path).read().strip()
json.dump(body, open(out, "w"))
PY

# Temporary credentials for curl's SigV4 signing, in a config file rather than arguments.
aws configure export-credentials --format process >"$WORK/credentials.json" \
    || die "the AWS CLI has no working credentials (AWS_PROFILE=helios-provisioning?)"
python3 - "$WORK/credentials.json" "$WORK/curl.cfg" <<'PY'
import json, sys
creds = json.load(open(sys.argv[1]))
with open(sys.argv[2], "w") as f:
    f.write(f'user = "{creds["AccessKeyId"]}:{creds["SecretAccessKey"]}"\n')
    if creds.get("SessionToken"):
        f.write(f'header = "x-amz-security-token: {creds["SessionToken"]}"\n')
PY
rm -f "$WORK/credentials.json"

status=$(curl -sS -K "$WORK/curl.cfg" --aws-sigv4 "aws:amz:$REGION:execute-api" \
    -H 'Content-Type: application/json' --data-binary "@$WORK/body.json" \
    -D "$WORK/headers" -o "$WORK/response.json" -w '%{http_code}' "$URL/admin/devices") \
    || die "the request to $URL/admin/devices failed"

if [ "$status" != 201 ]; then
    type=$(sed -n 's/^[Xx]-[Aa]mzn-[Ee]rrortype: *\([A-Za-z]*\).*/\1/p' "$WORK/headers")
    echo "register-device: RegisterDevice returned $status ${type:-}" >&2
    cat "$WORK/response.json" >&2
    echo >&2
    exit 1
fi

# The response is the DeviceDescription, which never includes the PIN.
cp "$WORK/response.json" "$RECORD/registered-device.json"
device_id=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["device"]["deviceId"])' \
    "$RECORD/registered-device.json")
echo "registered as $device_id (record: $RECORD/registered-device.json)"
if ! $KEEP_PIN; then
    rm -f "$RECORD/pin"
    echo "deleted $RECORD/pin: the bootstrap service holds the PIN now"
fi
