#!/bin/sh

# NextCloud to BackBlaze B2 Backup Script
# Adapted from script by Autoize (autoize.com) - see https://gist.github.com/simulacra10/b4bf2443d5912ff27959d7290e4b24d9

# This script creates an incremental backup of your NextCloud instance at BackBlaze's off-site location.
# BackBlaze B2 is an object storage service that is much less expensive than using Amazon S3 for the same purpose, with similar versioning and lifecycle management features.
# Uploads are free, and storage costs only $0.005/GB/month compared to S3's $0.022/GB/month.

# Exit non-zero on any error so onFailure alerts fire
set -euo pipefail

NEXTCLOUD_DATA_DIR='/tank9000/ds1/nextcloud'
IMMICH_DATA_DIR='/tank9000/ds1/immich'

MIN_DUMP_BYTES=$((1024 * 1024))

# Check if running as root
if [ "$(id -u)" != "0" ]; then
   echo "This script must be run as root" 1>&2
   exit 1
fi

echo 'Started'
date +'%a %b %e %H:%M:%S %Z %Y'

source /run/agenix/backup-b2-env
export RCLONE_CONFIG_B2_TYPE=$RCLONE_CONFIG_B2_TYPE
export RCLONE_CONFIG_B2_ACCOUNT=$NEXTCLOUD_RCLONE_CONFIG_B2_ACCOUNT
export RCLONE_CONFIG_B2_KEY=$NEXTCLOUD_RCLONE_CONFIG_B2_KEY
export RCLONE_FAST_LIST=1

# Private dir; filename kept so the B2 path is unchanged
DUMP_DIR=$(mktemp -d)
DUMP_FILE="$DUMP_DIR/nextcloud.sql"
MAINTENANCE_ON=0

# Always leave maintenance mode and clean up the dump
cleanup() {
  status=$?
  if [ "$MAINTENANCE_ON" = 1 ]; then
    docker exec -u www-data nextcloud-aio-nextcloud php occ maintenance:mode --off \
      || echo "ERROR: failed to turn off Nextcloud maintenance mode" >&2
  fi
  rm -rf "$DUMP_DIR"
  exit "$status"
}
trap cleanup EXIT
# Without this, `systemctl stop` kills the script without running the EXIT trap
trap 'exit 143' TERM INT HUP

# Put NextCloud into maintenance mode.
# This ensures consistency between the database and data directory.
docker exec -u www-data nextcloud-aio-nextcloud php occ maintenance:mode --on
MAINTENANCE_ON=1

# Dump database
docker exec "$PGHOST" pg_dump -c -U "$PGUSER" "$PGDATABASE" > "$DUMP_FILE"

# Verify the dump before it overwrites the B2 copy
dump_bytes=$(stat -c %s "$DUMP_FILE")
if [ "$dump_bytes" -lt "$MIN_DUMP_BYTES" ]; then
  echo "ERROR: DB dump is only $dump_bytes bytes; refusing to upload" >&2
  exit 1
fi
if ! tail -n 5 "$DUMP_FILE" | grep -q 'PostgreSQL database dump complete'; then
  echo "ERROR: DB dump has no completion trailer (truncated?); refusing to upload" >&2
  exit 1
fi
echo "DB dump OK: $dump_bytes bytes"

rclone sync -Pvc --transfers 10 "$DUMP_FILE" "B2:$NEXTCLOUD_B2_BUCKET/nextcloud-database/nextcloud.sql"

# Sync data to B2 in place, then disable maintenance mode
# NextCloud will be unavailable during the sync. This will take a while if you added much data since your last backup.
rclone sync -Pvc --transfers 10 --exclude "*/cache/*" "$NEXTCLOUD_DATA_DIR" "B2:$NEXTCLOUD_B2_BUCKET/nextcloud-data/"

# Turn off maintenance mode
docker exec -u www-data nextcloud-aio-nextcloud php occ maintenance:mode --off
MAINTENANCE_ON=0

# Sync Immich data to B2
export RCLONE_CONFIG_B2_KEY=$IMMICH_RCLONE_CONFIG_B2_KEY
export RCLONE_CONFIG_B2_ACCOUNT=$IMMICH_RCLONE_CONFIG_B2_ACCOUNT
rclone sync -Pvc --transfers 10 "$IMMICH_DATA_DIR" "B2:$IMMICH_B2_BUCKET/"

date +'%a %b %e %H:%M:%S %Z %Y'
echo 'Finished'
