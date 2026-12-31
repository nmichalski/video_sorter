#!/bin/bash

# --- Config ---

HERE="$(cd "$(dirname "$0")" && pwd)"
# Paths, Plex address, section ids, STATE_DIR and config.local.sh: all in config.sh,
# which plex_refresh reads too.
source "${HERE}/config.sh"

# --- Helpers ---

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

# NFD -> NFC, so names from the SMB listing compare equal to local names
nfc() { iconv -f UTF-8-MAC -t UTF-8 2>/dev/null; }

# "Blade.Runner.2049.2017.1080p.BluRay.mkv" -> "Blade Runner 2049 (2017)".
# The title runs up to the last year before the first release tag; with no
# year it is the name up to the first tag. Each movie gets its own folder so
# New Movies stays under 500 entries, the size the SMB listing fault needs.
movie_folder_name() {
  local stem="${1%.*}" w bare i year_at=-1 title=""
  local -a words kept=()
  read -ra words <<< "$(printf '%s' "$stem" | tr '._' '  ')"
  shopt -s nocasematch
  for w in "${words[@]}"; do
    if [[ "$w" =~ ^[\[\(\{]?(2160p|1080p|720p|576p|480p|4k|uhd|hdr|bluray|blu-ray|brrip|bdrip|web-?dl|webrip|web|hdtv|dvdrip|hdrip|dvdscr|x264|x265|h264|h265|hevc|xvid|10bit|8bit|remux|proper|repack)([^[:alnum:]].*)?$ ]]; then
      break
    fi
    kept+=("$w")
  done
  shopt -u nocasematch
  [ "${#kept[@]}" -gt 0 ] || kept=("${words[@]}")
  for i in "${!kept[@]}"; do
    bare="${kept[$i]//[\[\]\(\)]/}"
    [ "$i" -gt 0 ] && [[ "$bare" =~ ^(19|20)[0-9]{2}$ ]] && year_at=$i
  done
  if [ "$year_at" -gt 0 ]; then
    title="${kept[*]:0:$year_at}"
    bare="${kept[$year_at]//[\[\]\(\)]/}"
    title="$(printf '%s' "$title" | sed -E 's/[[:space:]-]+$//') (${bare})"
  else
    title="$(printf '%s' "${kept[*]}" | sed -E 's/[[:space:]-]+$//')"
  fi
  printf '%s' "$title" | tr '/:\\*?"<>|' '---------' | sed -E 's/^[[:space:].]+//; s/[[:space:].]+$//'
}

# The movie's folder in New Movies, reusing an existing one whatever its case
find_or_create_movie_folder() {
  local name="$1" existing
  existing=$(ls -f "$MOVIE_DESTINATION" 2>/dev/null | nfc | grep -ixF "$(printf '%s' "$name" | nfc)" | head -1)
  [ -n "$existing" ] && name="$existing"
  mkdir -p "${MOVIE_DESTINATION}/${name}" && echo "${MOVIE_DESTINATION}/${name}"
}

# Remember a copied file. plex_refresh (run at the end, and every few seconds by
# arr-import-watch) asks Plex to scan its folder once the file is ready.
queue_refresh() {
  local section_id="$1" file="$2"
  mkdir -p "$STATE_DIR"
  echo "$file" >> "${STATE_DIR}/refresh_pending_${section_id}"
}

# One copy to the NAS. While it runs STATE_DIR/copying holds this run's pid, and when it
# ends (copied or failed) STATE_DIR/last_copy_at gets the time. plex_refresh asks Plex
# nothing while the first exists or until REFRESH_SETTLE seconds after the second: a
# Plex scan and the analysis that follows it read from the NAS for minutes, and on
# 2026-12-31 those reads broke the copies still running (Ichabod, Dumbo).
copy_to_nas() {
  local status
  mkdir -p "$STATE_DIR"
  echo $$ > "${STATE_DIR}/copying"
  cp "$1" "$2/"
  status=$?
  echo "${PLEX_REFRESH_NOW:-$(date +%s)}" > "${STATE_DIR}/last_copy_at"
  rm -f "${STATE_DIR}/copying"
  return $status
}

# Says one copy happened: a routine notice on the notifier's media route (#nick-media,
# no mention of Nick; one thread per movie folder and one per show a day; keyed by the
# file's NAS path and size, so a download retried after a failed copy is not announced
# twice), or the macOS banner while that route is off (exit 3) or the notifier fails or
# takes over 30 seconds (it is a local file write, so it should never).
announce() {
  local filename="$1" target="$2" kind="$3" show="$4" thread key text code=1 shown
  if [ -n "$NOTIFY_CMD" ]; then
    key="video_sorter:$(/sbin/md5 -q -s "$target"):$(stat -f%z "$target" 2>/dev/null)"
    if [ "$kind" = tv ]; then
      thread="video_sorter:tv:$(/sbin/md5 -q -s "$show"):$(date +%F)"
    else
      thread="video_sorter:movie:$(/sbin/md5 -q -s "$(dirname "$target")")"
    fi
    shown=$(printf '%s' "$filename" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')   # Slack markup
    text=":movie_camera: video_sorter copied \`${shown}\` to the NAS ($( [ "$kind" = tv ] && echo "TV Shows" || echo "New Movies" ))"
    printf '%s' "$text" | /usr/bin/perl -e 'alarm shift; exec @ARGV or exit 127' "${NOTIFY_TIMEOUT:-30}" \
      "$NOTIFY_CMD" post --route media --key "$key" --thread "$thread" > /dev/null 2> "${STATE_DIR}/.notify.err"
    code=$?
    [ "$code" -eq 0 ] && return 0
    [ "$code" -eq 3 ] || log "notice not queued (exit ${code}: $(tail -1 "${STATE_DIR}/.notify.err" 2>/dev/null | cut -c1-200)); banner instead"
  fi
  osascript -e "display notification \"Copied ${filename}\" with title \"Video Sorter\"" 2>/dev/null &
}

# Seconds since anything in the entry (itself, files, subfolders) last changed
seconds_since_last_change() {
  local newest
  newest=$(find "$1" -exec stat -f %c {} + 2>/dev/null | sort -n | tail -1)
  echo $(( $(date +%s) - ${newest:-0} ))
}

# A sample has the word "sample" in its path (file or folder name), or is under MIN_SIZE_BYTES
is_sample() {
  local file="$1" rel size
  rel="${file#${ORIGIN_DIR}/}"
  shopt -s nocasematch
  if [[ "$rel" =~ (^|[^[:alpha:]])sample([^[:alpha:]]|$) ]]; then
    shopt -u nocasematch
    return 0
  fi
  shopt -u nocasematch
  size=$(stat -f%z "$file" 2>/dev/null || echo 0)
  [ "$size" -lt "$MIN_SIZE_BYTES" ]
}

find_or_create_show_folder() {
  local show_title="$1"
  local existing
  existing=$(ls -1d "${TV_DESTINATION}/"* 2>/dev/null | grep -i "/${show_title}$" | head -1)
  if [ -n "$existing" ]; then
    echo "$existing"
  else
    local new_folder="${TV_DESTINATION}/${show_title}"
    mkdir "$new_folder"
    echo "$new_folder"
  fi
}

find_or_create_season_folder() {
  local show_folder="$1" season="$2"
  local existing
  existing=$(ls -1d "${show_folder}/"* 2>/dev/null | grep -i "/[Ss]eason ${season}$" | head -1)
  if [ -n "$existing" ]; then
    echo "$existing"
  else
    local new_folder="${show_folder}/Season ${season}"
    mkdir "$new_folder"
    echo "$new_folder"
  fi
}

# --- Single-instance lock ---

if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  log "QUITTING: VideoSorter instance already running; exiting now!"
  exit 0
fi
echo $$ > "$PIDFILE"
trap 'rm -f "$PIDFILE"; [ "$(cat "${STATE_DIR}/copying" 2>/dev/null)" = "$$" ] && rm -f "${STATE_DIR}/copying"' EXIT

# --- Main ---

for entry in "${ORIGIN_DIR}"/*; do
  [ -e "$entry" ] || continue

  entry_name=$(basename "$entry")
  dot_file="${ORIGIN_DIR}/.${entry_name}"

  [ -f "$dot_file" ] && continue

  # Still downloading / still being moved in? Leave it for a later run.
  [ "$(seconds_since_last_change "$entry")" -lt "$SETTLE_SECONDS" ] && continue

  # Collect video files, skipping samples
  declare -a video_files=()
  if [ -f "$entry" ]; then
    if [[ "$entry" =~ \.(mkv|mp4|avi|m4v)$ ]] && ! is_sample "$entry"; then
      video_files+=("$entry")
    fi
  else
    while IFS= read -r -d '' file; do
      if ! is_sample "$file"; then
        video_files+=("$file")
      fi
    done < <(find "$entry" -type f \( -name "*.mkv" -o -name "*.mp4" -o -name "*.avi" -o -name "*.m4v" \) -print0 2>/dev/null)
  fi

  [ "${#video_files[@]}" -eq 0 ] && continue

  log "Files to process (${#video_files[@]}):"
  for f in "${video_files[@]}"; do
    log "    ${f#${ORIGIN_DIR}/}"
  done

  all_copied=1
  for video_file in "${video_files[@]}"; do
    filename=$(basename "$video_file")

    # Detect TV show via SxxExx pattern (also year-based seasons, e.g. S1952E08)
    if [[ "$filename" =~ [Ss]([0-9]{2,4})[[:space:]]*[Ee][0-9]{2,3} ]]; then
      season="${BASH_REMATCH[1]}"
      # Extract show title: everything before the SxxExx, minus separators (" - ", ".", "_")
      show_title=$(echo "$filename" | sed -E 's/[[:space:]._-]*[Ss][0-9]{2,4}[[:space:]]*[Ee][0-9]{2,3}.*//')

      log "┌─ COPYING ───────────────────────────────────────────────────"
      log "│  FROM: ${video_file#${ORIGIN_DIR}/}"

      show_folder=$(find_or_create_show_folder "$show_title")
      season_folder=$(find_or_create_season_folder "$show_folder" "$season")
      destination="${season_folder}"
    else
      log "┌─ COPYING ───────────────────────────────────────────────────"
      log "│  FROM: ${video_file#${ORIGIN_DIR}/}"
      destination=$(find_or_create_movie_folder "$(movie_folder_name "$filename")")
    fi

    log "│    TO: ${destination}/"

    target="${destination}/${filename}"
    if [ -f "$target" ] && [ "$(stat -f%z "$target")" = "$(stat -f%z "$video_file")" ]; then
      log "└─ already on the NAS at the same size; skipped"
    elif [ -n "$destination" ] && [ -d "$destination" ] && copy_to_nas "$video_file" "$destination"; then
      log "└─ copied"
      case "$destination" in
        "$MOVIE_DESTINATION"/*) queue_refresh "$PLEX_MOVIE_SECTION" "$target"; announce "$filename" "$target" movie ;;
        *) queue_refresh "$PLEX_TV_SECTION" "$target"; announce "$filename" "$target" tv "$show_title" ;;
      esac
    else
      log "└─ ERROR: copy failed for ${filename}"
      all_copied=0
    fi
  done

  # Only mark the download done once every video in it made it across;
  # otherwise the next run retries the whole thing.
  if [ "$all_copied" -eq 1 ]; then
    touch "$dot_file"
    log "marked as processed: .${entry_name}"
  else
    log "NOT marked as processed (a copy failed; will retry): ${entry_name}"
  fi
done

# One pass of the Plex refresh queue. It never waits for Plex; what is not ready or
# not indexed yet is picked up by the next pass. A failed pass (Plex not answering, a
# file given up on) is this run's exit code, so it shows on the status page.
refresh_status=0
"${HERE}/plex_refresh" || refresh_status=$?
[ "$refresh_status" -eq 0 ] || log "plex_refresh exited ${refresh_status}"

log "QUITTING: done"
exit "$refresh_status"
