#!/bin/bash
# Nightly offsite backup of the Immich library to Backblaze B2 (cron: 30 3 * * *).
# Runs after Immich's own 02:00 database dump, which lands in the library folder,
# so the dump gets backed up too. Thumbnails and transcoded video are skipped
# because Immich can regenerate them.
source /home/dane/.restic-env
restic backup /mnt/immich/library \
  --exclude /mnt/immich/library/thumbs \
  --exclude /mnt/immich/library/encoded-video
restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6 --prune
