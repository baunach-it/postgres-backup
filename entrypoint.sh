#!/bin/bash
set -euo pipefail

trap 'echo "ERROR: command failed (line $LINENO): $BASH_COMMAND" >&2' ERR

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

POSTGRES_BACKUP_SOURCE_DB_HOST="${POSTGRES_BACKUP_SOURCE_DB_HOST:-}"
POSTGRES_BACKUP_SOURCE_DB_PORT="${POSTGRES_BACKUP_SOURCE_DB_PORT:-}"
POSTGRES_BACKUP_SOURCE_USER="${POSTGRES_BACKUP_SOURCE_USER:-}"
POSTGRES_BACKUP_SOURCE_PASSWORD="${POSTGRES_BACKUP_SOURCE_PASSWORD:-}"
POSTGRES_BACKUP_SOURCE_DB_NAME="${POSTGRES_BACKUP_SOURCE_DB_NAME:-}"
POSTGRES_BACKUP_AWS_S3_BUCKET="${POSTGRES_BACKUP_AWS_S3_BUCKET:-}"
POSTGRES_BACKUP_AWS_S3_PATH="${POSTGRES_BACKUP_AWS_S3_PATH:-}"
POSTGRES_BACKUP_S3_ENDPOINT="${POSTGRES_BACKUP_S3_ENDPOINT:-}"
POSTGRES_BACKUP_LIBSODIUM_KEY="${POSTGRES_BACKUP_LIBSODIUM_KEY:-}"

if [ -n "${POSTGRES_BACKUP_AWS_CLI_VERSION:-}" ]; then
  echo "WARNING: POSTGRES_BACKUP_AWS_CLI_VERSION is ignored, AWS CLI no longer used (uploads go through wal-g)" >&2
fi

# Exported only when set, so wal-g falls back to its own defaults instead of empty values
export_if_set() {
  if [ -n "$2" ]; then
    export "$1=$2"
  fi
}

export_if_set AWS_ACCESS_KEY_ID "${POSTGRES_BACKUP_AWS_ACCESS_KEY_ID:-}"
export_if_set AWS_SECRET_ACCESS_KEY "${POSTGRES_BACKUP_AWS_SECRET_ACCESS_KEY:-}"
export_if_set AWS_REGION "${POSTGRES_BACKUP_AWS_DEFAULT_REGION:-}"
export_if_set AWS_ENDPOINT "$POSTGRES_BACKUP_S3_ENDPOINT"
if [ -n "$POSTGRES_BACKUP_S3_ENDPOINT" ]; then
  export AWS_S3_FORCE_PATH_STYLE="${POSTGRES_BACKUP_S3_FORCE_PATH_STYLE:-true}"
else
  export AWS_S3_FORCE_PATH_STYLE="${POSTGRES_BACKUP_S3_FORCE_PATH_STYLE:-false}"
fi
export WALG_S3_PREFIX="s3://$POSTGRES_BACKUP_AWS_S3_BUCKET/${POSTGRES_BACKUP_AWS_S3_PATH%/}"

# Without a key wal-g stores the plain gzip, so an inherited WALG_LIBSODIUM_KEY must not leak in
if [ -n "$POSTGRES_BACKUP_LIBSODIUM_KEY" ]; then
  export WALG_LIBSODIUM_KEY="$POSTGRES_BACKUP_LIBSODIUM_KEY"
  export WALG_LIBSODIUM_KEY_TRANSFORM="${POSTGRES_BACKUP_LIBSODIUM_KEY_TRANSFORM:-base64}"
else
  unset WALG_LIBSODIUM_KEY
fi

TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
DUMPFILE="/backup/${TIMESTAMP}_dump_${POSTGRES_BACKUP_SOURCE_DB_HOST}_${POSTGRES_BACKUP_SOURCE_DB_NAME}.sql"
GZIPPED_DUMPFILE="${DUMPFILE}.gz"

# A partial dump must not stay in /backup, it would look like a valid backup.
# Without owners and grants the dump restores strictly into a target that lacks the source roles.
echo "saving pg_dump to $DUMPFILE"
if ! PGPASSWORD="$POSTGRES_BACKUP_SOURCE_PASSWORD" pg_dump -h "$POSTGRES_BACKUP_SOURCE_DB_HOST" -p "$POSTGRES_BACKUP_SOURCE_DB_PORT" -U "$POSTGRES_BACKUP_SOURCE_USER" -d "$POSTGRES_BACKUP_SOURCE_DB_NAME" --no-owner --no-privileges > "$DUMPFILE"; then
  rm -f "$DUMPFILE"
  fail "pg_dump of $POSTGRES_BACKUP_SOURCE_DB_NAME on $POSTGRES_BACKUP_SOURCE_DB_HOST failed"
fi

if ! dos2unix "$DUMPFILE"; then
  rm -f "$DUMPFILE"
  fail "dos2unix on $DUMPFILE failed"
fi
echo "compressing $DUMPFILE to $GZIPPED_DUMPFILE"
if ! gzip "$DUMPFILE"; then
  rm -f "$DUMPFILE" "$GZIPPED_DUMPFILE"
  fail "compressing $DUMPFILE failed"
fi

# Upload to S3
if [ -n "$POSTGRES_BACKUP_AWS_S3_BUCKET" ] && [ -n "$POSTGRES_BACKUP_AWS_S3_PATH" ]; then
  if [ -n "$POSTGRES_BACKUP_S3_ENDPOINT" ]; then
    echo "Using custom S3 endpoint: $POSTGRES_BACKUP_S3_ENDPOINT"
  fi
  if [ -n "${WALG_LIBSODIUM_KEY:-}" ]; then
    echo "Uploading encrypted (libsodium) to $WALG_S3_PREFIX/"
  else
    echo "Uploading unencrypted to $WALG_S3_PREFIX/ (POSTGRES_BACKUP_LIBSODIUM_KEY is not set)"
  fi

  # --no-compress: the dump is already gzipped and wal-g would otherwise append .lz4 to the name.
  # The complete local dump stays in /backup when only the upload fails.
  if ! wal-g st put --no-compress "$GZIPPED_DUMPFILE" "$(basename "$GZIPPED_DUMPFILE")"; then
    fail "uploading $GZIPPED_DUMPFILE to $WALG_S3_PREFIX/ failed"
  fi
  echo "Backup successfully uploaded to S3: $WALG_S3_PREFIX/$(basename "$GZIPPED_DUMPFILE")"
else
  echo "POSTGRES_BACKUP_AWS_S3_BUCKET or POSTGRES_BACKUP_AWS_S3_PATH is not set. Skipping S3 upload."
fi
