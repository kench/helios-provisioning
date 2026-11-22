#!/bin/bash
# Points an existing bootstrap-service record at a re-provisioned token: SetDevicePin, then
# PutChallengeKey, on the admin API, from a record provision-device.sh made with --no-register
# for the same thing name. The device keeps its device ID. See "Re-provisioning a board
# remotely" in README.md.
#
# The request is signed with SigV4 as the AWS CLI's current credentials (the provisioning role
# may call both):
#
#   AWS_PROFILE=helios-provisioning ./update-device-token.sh provisioned/<thing>-<date> d-<ulid>
#
# Run it before the device sees the new token: the device fetches its PIN at bootstrap, and
# trying the new token with the old PIN spends a PIN try and stops Helios. The PIN is never put on
# a command line: the bodies and the curl config (with the temporary credentials) are written to
# a tmpfs directory that is removed on exit. Afterwards the record's pin file is deleted, since
# the service holds the PIN (keep it with --keep-pin). The so-pin file stays.
set -euo pipefail

usage() {
    cat <<USAGE
Usage: $0 RECORD_DIR DEVICE_ID [--bootstrap-url URL] [--keep-pin]

  RECORD_DIR          the new provisioning record (pin, challenge-key.pub.pem, thing-name)
  DEVICE_ID           the existing record's device ID (d-...)
  --bootstrap-url URL the bootstrap service's base URL, ending in /v1
                      (default: $DEFAULT_BOOTSTRAP_URL)
  --keep-pin          don't delete RECORD_DIR/pin afterwards
USAGE
}

die() {
    echo "update-device-token: $*" >&2
    exit 1
}

# The HeliosCloud stack's BootstrapUrl output: the default execute-api domain, for now
# (Bootstrap API, section 7).
DEFAULT_BOOTSTRAP_URL=https://p3u8fqa24c.execute-api.us-west-2.amazonaws.com/dev/v1

RECORD=
DEVICE=
URL=$DEFAULT_BOOTSTRAP_URL
KEEP_PIN=false
while [ $# -gt 0 ]; do
    case $1 in
        --bootstrap-url) URL=${2:?}; shift 2 ;;
        --keep-pin) KEEP_PIN=true; shift ;;
        -h | --help) usage; exit 0 ;;
        -*) usage >&2; die "unknown option: $1" ;;
        *)
            if [ -z "$RECORD" ]; then
                RECORD=$1
            elif [ -z "$DEVICE" ]; then
                DEVICE=$1
            else
                die "unexpected argument: $1"
            fi
            shift
            ;;
    esac
done
if [ -z "$RECORD" ] || [ -z "$DEVICE" ]; then
    usage >&2
    die "RECORD_DIR and DEVICE_ID are required"
fi
[[ $DEVICE =~ ^d-[0-9A-HJKMNP-TV-Z]{26}$ ]] || die "not a device ID: $DEVICE"
[ -f "$RECORD/pin" ] || die "$RECORD/pin not found (already used?)"
[ -f "$RECORD/challenge-key.pub.pem" ] || die "$RECORD/challenge-key.pub.pem not found"
[[ $URL =~ ^https://([a-z0-9]+)\.execute-api\.([a-z0-9-]+)\.amazonaws\.com/ ]] \
    || die "not an execute-api URL: $URL"
REGION=${BASH_REMATCH[2]}
for tool in aws curl python3; do
    command -v "$tool" >/dev/null || die "$tool not found"
done

WORK=$(mktemp -d /dev/shm/helios-update-token.XXXXXXXX)
trap 'rm -rf "$WORK"' EXIT
chmod 0700 "$WORK"
umask 077

python3 - "$RECORD/pin" "$RECORD/challenge-key.pub.pem" "$WORK" <<'PY'
import json, sys
pin, pem, work = sys.argv[1:]
with open(f"{work}/pin.json", "w") as f:
    json.dump({"pin": open(pin).read().strip()}, f)
with open(f"{work}/challenge.json", "w") as f:
    json.dump({"publicKeyPem": open(pem).read()}, f)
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

# put OPERATION PATH BODY EXPECTED: one signed PUT; prints the response's error on failure.
put() {
    local status type
    status=$(curl -sS -K "$WORK/curl.cfg" --aws-sigv4 "aws:amz:$REGION:execute-api" -X PUT \
        -H 'Content-Type: application/json' --data-binary "@$WORK/$3" \
        -D "$WORK/headers" -o "$WORK/response.json" -w '%{http_code}' "$URL/admin/devices/$DEVICE/$2") \
        || die "the $1 request failed"
    if [ "$status" != "$4" ]; then
        type=$(sed -n 's/^[Xx]-[Aa]mzn-[Ee]rrortype: *\([A-Za-z]*\).*/\1/p' "$WORK/headers")
        echo "update-device-token: $1 returned $status ${type:-}" >&2
        cat "$WORK/response.json" >&2
        echo >&2
        exit 1
    fi
    echo "$1: done"
}

put SetDevicePin pin pin.json 204
put PutChallengeKey challenge-key challenge.json 200
python3 -c 'import json, sys
c = json.load(open(sys.argv[1]))["challenge"]
print(f"challenge key {c.get(\"keyFingerprint\", \"?\")[:16]}..., required: {c.get(\"required\")}")' \
    "$WORK/response.json"
if ! $KEEP_PIN; then
    rm -f "$RECORD/pin"
    echo "deleted $RECORD/pin: the bootstrap service holds the PIN now"
fi
echo "Next: install the new token on the device (README: Re-provisioning a board remotely)."
