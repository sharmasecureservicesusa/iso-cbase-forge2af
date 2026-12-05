#!/usr/bin/env bash
#
# publish-s4.sh
#
# Uploads the final Windows ISO to MEGA S4 object storage as a private object,
# alongside a small metadata.json describing the build.
#
# MEGA S4 is S3-compatible, but its multipart handling is NOT compatible with
# the AWS CLI v2 client: `aws s3 cp` creates a multipart upload and then every
# UploadPart fails with "NoSuchUpload". rclone ships a dedicated "Mega" S3
# provider and is the supported client, so the upload goes through rclone.
# Objects are private by default - nothing becomes readable without an explicit
# presigned link.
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
#   S4_REGION       SigV4 signature region (default us-east-1; S4 ignores it)
#   S4_RCLONE_PROVIDER  rclone S3 provider name (default Mega, falls back to Other)

set -euo pipefail

die() { echo "ERROR: $*" >&2; exit 1; }

[ -n "${S4_ACCESS_KEY:-}" ] || die "S4_ACCESS_KEY is not set - is the secret attached to the repo?"
[ -n "${S4_SECRET_KEY:-}" ] || die "S4_SECRET_KEY is not set - is the secret attached to the repo?"
[ -n "${S4_BUCKET:-}" ]     || die "S4_BUCKET is not set - pass the s4_bucket input or attach the S4_BUCKET secret"
[ -n "${S4_ENDPOINT:-}" ]   || die "S4_ENDPOINT is not set (expected https://s3.<region>.megas4.com)"
[ -n "${ISO_FILE:-}" ]      || die "ISO_FILE is not set"
[ -n "${S4_KEY:-}" ]        || die "S4_KEY is not set"
[ -f "$ISO_FILE" ]          || die "ISO file not found: $ISO_FILE"

# ---- rclone ----------------------------------------------------------------
# Preinstalled on some images; otherwise install the official build (needs root,
# which GitHub-hosted Ubuntu runners provide).
if ! command -v rclone >/dev/null 2>&1; then
  echo "rclone not found; installing from https://rclone.org/install.sh"
  curl -fsSL https://rclone.org/install.sh | bash >/dev/null 2>&1 \
    || curl -fsSL https://rclone.org/install.sh | sudo bash >/dev/null 2>&1 \
    || die "failed to install rclone"
fi
command -v rclone >/dev/null 2>&1 || die "rclone unavailable"

# Endpoint must carry a scheme for rclone.
ENDPOINT="$S4_ENDPOINT"
case "$ENDPOINT" in
  http://*|https://*) ;;
  *) ENDPOINT="https://$ENDPOINT" ;;
esac

# Configure the remote purely through the environment: no config file is
# written and no credential lands on disk or in process arguments.
export RCLONE_CONFIG_S4_TYPE=s3
export RCLONE_CONFIG_S4_ACCESS_KEY_ID="$S4_ACCESS_KEY"
export RCLONE_CONFIG_S4_SECRET_ACCESS_KEY="$S4_SECRET_KEY"
export RCLONE_CONFIG_S4_ENDPOINT="$ENDPOINT"
export RCLONE_CONFIG_S4_REGION="${S4_REGION:-us-east-1}"   # signature scope only
export RCLONE_CONFIG_S4_FORCE_PATH_STYLE=true              # S4 URLs are https://<endpoint>/<bucket>/<key>
export RCLONE_CONFIG_S4_NO_CHECK_BUCKET=true               # the bucket must already exist

SIZE_BYTES=$(stat -c %s "$ISO_FILE" 2>/dev/null || stat -f %z "$ISO_FILE")

# upload_with_provider <name>: configure the provider, verify the remote is
# reachable/auth works (idempotent bucket ensure), then copy the ISO.
upload_with_provider() {
  local provider="$1"
  export RCLONE_CONFIG_S4_PROVIDER="$provider"
  # Cheap preflight: an existing bucket makes this a no-op, while a bad
  # provider name / credentials fail here before moving any bytes.
  rclone mkdir "S4:$S4_BUCKET" >/dev/null 2>&1 || return 1
  rclone copyto "$ISO_FILE" "S4:$S4_BUCKET/$S4_KEY" \
    --s3-chunk-size 64M --s3-upload-concurrency 4 \
    --transfers 1 --checkers 1 --retries 3 \
    --stats-one-line --stats 30s
}

PROVIDER="${S4_RCLONE_PROVIDER:-Mega}"
echo "Uploading $ISO_FILE ($SIZE_BYTES bytes) -> s3://$S4_BUCKET/$S4_KEY (rclone provider=$PROVIDER)"
if ! upload_with_provider "$PROVIDER"; then
  if [ "$PROVIDER" != "Other" ]; then
    echo "rclone provider=$PROVIDER failed; retrying with provider=Other"
    upload_with_provider Other || die "rclone upload failed with both $PROVIDER and Other providers"
  else
    die "rclone upload failed (provider=Other)"
  fi
fi

# Verify the object landed with the expected size.
REMOTE_SIZE=$(rclone size "S4:$S4_BUCKET/$S4_KEY" --json | jq -r '.bytes')
if [ "$REMOTE_SIZE" != "$SIZE_BYTES" ]; then
  die "size mismatch after upload: local=$SIZE_BYTES remote=$REMOTE_SIZE"
fi
echo "Verified remote object size matches ($REMOTE_SIZE bytes)."

# ---- metadata sidecar (optional) -------------------------------------------
if [ -n "${METADATA_JSON:-}" ] && [ -f "$METADATA_JSON" ]; then
  KEY_DIR="$(dirname "$S4_KEY")"
  if [ "$KEY_DIR" = "." ]; then META_KEY="metadata.json"; else META_KEY="$KEY_DIR/metadata.json"; fi
  rclone copyto "$METADATA_JSON" "S4:$S4_BUCKET/$META_KEY" \
    --s3-chunk-size 64M --transfers 1 --checkers 1
  echo "Uploaded metadata sidecar -> s3://$S4_BUCKET/$META_KEY"
fi

echo "Published final ISO as a private object: s3://$S4_BUCKET/$S4_KEY"
echo "Grant temporary access with: rclone link S4:$S4_BUCKET/$S4_KEY --expire 24h"
