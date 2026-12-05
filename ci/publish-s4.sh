#!/usr/bin/env bash
#
# publish-s4.sh
#
# Uploads the final Windows ISO to MEGA S4 object storage as a private object,
# alongside a small metadata.json describing the build.
#
# MEGA S4 is S3-compatible: requests go to the regional endpoint with AWS
# SigV4 credentials, path-style addressing, and any region string. Objects
# are private by default - nobody (not even bucket visitors) can read them
# unless a presigned URL is generated explicitly.
#
# Known endpoint families (the s4.mega.io names are AWS-style aliases for the
# same locations; the megas4.com city names are the full set):
#   https://s3.eu-amsterdam-1.megas4.com    = https://s3.eu-central-1.s4.mega.io
#   https://s3.eu-luxembourg-1.megas4.com   = https://s3.eu-central-2.s4.mega.io (Bettembourg)
#   https://s3.ca-montreal-1.megas4.com     = https://s3.ca-central-1.s4.mega.io
#   https://s3.ca-vancouver-1.megas4.com    = https://s3.ca-west-1.s4.mega.io
#   Also megas4.com-only: eu-amsterdam-2, eu-paris-1/-2, eu-barcelona-1/-2,
#   eu-luxembourg-2, ca-montreal-2, ca-vancouver-2, ap-tokyo-1/-2
#
# Required environment:
#   S4_ACCESS_KEY   S4 access key id (GitHub secret)
#   S4_SECRET_KEY   S4 secret access key (GitHub secret)
#   S4_BUCKET       destination bucket (input or secret)
#   S4_ENDPOINT     regional endpoint URL (with or without the https:// prefix)
#   ISO_FILE        local path to the ISO to upload
#   S4_KEY          object key (path inside the bucket) for the ISO
# Optional:
#   METADATA_JSON   path to a metadata.json to upload next to the ISO
#                   (key derived as <S4_KEY basename dir>/metadata.json)
#   AWS_ACCESS_KEY_ID-style env is NOT used; keys are exported here only.

set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

[ -n "${S4_ACCESS_KEY:-}" ] || die "S4_ACCESS_KEY is not set - is the secret attached to the repo?"
[ -n "${S4_SECRET_KEY:-}" ] || die "S4_SECRET_KEY is not set - is the secret attached to the repo?"
[ -n "${S4_BUCKET:-}" ]     || die "S4_BUCKET is not set - pass the s4_bucket input or attach the S4_BUCKET secret"
[ -n "${S4_ENDPOINT:-}" ]   || die "S4_ENDPOINT is not set (expected https://s3.<region>.megas4.com)"
[ -n "${ISO_FILE:-}" ]      || die "ISO_FILE is not set"
[ -n "${S4_KEY:-}" ]        || die "S4_KEY is not set"
[ -f "$ISO_FILE" ]          || die "ISO file not found: $ISO_FILE"

# ---- aws cli ---------------------------------------------------------------
# Preinstalled on GitHub-hosted Ubuntu runners; install it on images that lack
# it (the standalone installer needs no root).
if ! command -v aws >/dev/null 2>&1; then
  echo "aws CLI not found; installing v2 from the official zip"
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-$(uname -m).zip" -o /tmp/awscliv2.zip
  (cd /tmp && unzip -q awscliv2.zip && ./aws/install --bin-dir /tmp/aws-install -i /tmp/aws-install 2>/dev/null \
    || ./aws/install)
  export PATH="/usr/local/bin:$PATH"
fi
command -v aws >/dev/null 2>&1 || die "aws CLI unavailable"

# Credentials only via environment for this process tree; nothing is written to
# ~/.aws and nothing is echoed.
export AWS_ACCESS_KEY_ID="$S4_ACCESS_KEY"
export AWS_SECRET_ACCESS_KEY="$S4_SECRET_KEY"
unset AWS_SESSION_TOKEN                      # long-term keys; an empty token can break signing
export AWS_REGION="${S4_REGION:-us-east-1}"  # signature scope only; S4 ignores the value
export AWS_S3_ADDRESSING_STYLE=path          # S4 URLs are https://<endpoint>/<bucket>/<key>

# AWS CLI v2 attaches CRC32 flexible checksums (aws-chunked bodies and
# x-amz-sdk-checksum-* headers) to requests by default. Many S3-compatible
# providers, MEGA S4 included, do not understand these and desync multipart
# uploads - which surfaces as "NoSuchUpload ... UploadPart" right after the
# upload is created. Only calculate/validate checksums when the API demands
# it, so parts go up as plain signed PUTs.
export AWS_REQUEST_CHECKSUM_CALCULATION=when_required
export AWS_RESPONSE_CHECKSUM_VALIDATION=when_required

ENDPOINT="$S4_ENDPOINT"
case "$ENDPOINT" in
  http://*|https://*) ;;
  *) ENDPOINT="https://$ENDPOINT" ;;
esac
URI="s3://$S4_BUCKET/$S4_KEY"

# ---- upload ----------------------------------------------------------------
SIZE_BYTES=$(stat -c %s "$ISO_FILE" 2>/dev/null || stat -f %z "$ISO_FILE")
echo "Uploading $ISO_FILE ($SIZE_BYTES bytes) -> $URI"
aws s3 cp "$ISO_FILE" "$URI" --endpoint-url "$ENDPOINT" --no-progress

# head-object fails if the object is absent; size mismatch fails the step.
REMOTE_SIZE=$(aws s3api head-object --bucket "$S4_BUCKET" --key "$S4_KEY" \
  --endpoint-url "$ENDPOINT" --query ContentLength --output text)
if [ "$REMOTE_SIZE" != "$SIZE_BYTES" ]; then
  die "size mismatch after upload: local=$SIZE_BYTES remote=$REMOTE_SIZE"
fi
echo "Verified remote object size matches ($REMOTE_SIZE bytes)."

# ---- metadata sidecar (optional) -------------------------------------------
if [ -n "${METADATA_JSON:-}" ] && [ -f "$METADATA_JSON" ]; then
  KEY_DIR="$(dirname "$S4_KEY")"
  if [ "$KEY_DIR" = "." ]; then META_KEY="metadata.json"; else META_KEY="$KEY_DIR/metadata.json"; fi
  aws s3 cp "$METADATA_JSON" "s3://$S4_BUCKET/$META_KEY" --endpoint-url "$ENDPOINT" --no-progress
  aws s3api head-object --bucket "$S4_BUCKET" --key "$META_KEY" --endpoint-url "$ENDPOINT" >/dev/null
  echo "Uploaded metadata sidecar -> s3://$S4_BUCKET/$META_KEY"
fi

echo "Published final ISO as a private object: $URI"
echo "Use 'aws s3 presign $URI --endpoint-url $ENDPOINT --expires-in 86400' (with the same credentials) to grant temporary download access."
