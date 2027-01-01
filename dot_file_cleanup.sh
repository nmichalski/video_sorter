#!/bin/bash

# Removes dot-file markers from completed_downloads when the source no longer exists.
#
# Never touches qBittorrent's part files (".<infohash>.parts"). libtorrent keeps the
# data of deselected files that share a piece with wanted files there, in the
# torrent's save path, which is this folder once a torrent has finished. They look
# like stale markers (no "<infohash>.parts" beside them), but deleting one puts the
# torrent into qBittorrent's error state ("partfile_read ... Bad file descriptor"):
# that happened to "Walt Disney Movie Collection 1080p Part 1" (MAC-35, 2027-01-01).
#
# ORIGIN_DIR and DOT_FILE_CLEANUP_PIDFILE may be set from the environment (the tests do).

ORIGIN_DIR="${ORIGIN_DIR:-/Users/nick/Torrent/completed_downloads}"
PIDFILE="${DOT_FILE_CLEANUP_PIDFILE:-/tmp/dot_file_cleanup.pid}"

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  log "QUITTING: DotFileCleanup instance already running; exiting now!"
  exit 0
fi
echo $$ > "$PIDFILE"
trap 'rm -f "$PIDFILE"' EXIT

for dot_file in "${ORIGIN_DIR}"/.*; do
  [ -f "$dot_file" ] || continue

  dot_name=$(basename "$dot_file")
  case "$dot_name" in
    .*.parts) continue ;;   # qBittorrent/libtorrent part file, not a sorter marker
  esac
  source_name="${dot_name#.}"
  source_path="${ORIGIN_DIR}/${source_name}"

  if [ ! -e "$source_path" ]; then
    log "deleting: ${dot_file}"
    rm -f "$dot_file"
  fi
done

log "QUITTING: done"
