# Settings shared by video_sorter.sh and plex_refresh. Sourced by bash, never run.
# video_sorter.sh sources it directly; plex_refresh has bash source it and print the
# values down a pipe, so both read the same thing and the token is never an argument.

# Paths can be overridden from the environment (the tests do this)
: "${ORIGIN_DIR:=/Users/nick/Torrent/completed_downloads}"
: "${TV_DESTINATION:=/Volumes/Media/TV Shows}"
: "${MOVIE_DESTINATION:=/Volumes/Media/New Movies}"
PLEX_IP="192.168.1.184"
PLEX_TOKEN=""  # set in config.local.sh (gitignored); see config.local.sh.example
PLEX_TV_SECTION=3
PLEX_MOVIE_SECTION=1
MIN_SIZE_BYTES=$((10 * 1024 * 1024))  # 10MB — skip tiny clips (short cartoons can be ~30MB)
# A download is only processed once nothing in it has changed for this long.
# qBittorrent moves finished files into ORIGIN_DIR one by one; a move keeps the
# old mtime but updates ctime (and the folder's ctime), so ctime is what we watch.
# 30 since 2026-12-28 (was 120). With the one-minute cron that is pickup about 30 to
# 90 seconds after the last change. A SETTLE_SECONDS in config.local.sh wins over this.
: "${SETTLE_SECONDS:=30}"
: "${PIDFILE:=/tmp/video_sorter.pid}"
# Plex is asked to scan a new file's folder only once the file's size has stayed the
# same for this long and its folder lists cleanly. On 2026-11-27 and 11-28 a refresh
# fired the second a copy finished; Plex's scan then got a looping SMB listing (the
# first 500 names over and over) and dropped the movies it couldn't see. plex_refresh
# does the waiting and the asking; its queue and state are kept in STATE_DIR.
: "${REFRESH_SETTLE:=180}"
: "${STATE_DIR:=$HOME/.local/state/video_sorter}"
# Each copy is one routine notice in Slack (#nick-media) through landing_page's notifier
# (README there, "Slack notices"); the macOS banner while its media route is off or the
# notifier cannot take it. Empty = banners only.
: "${NOTIFY_CMD=$HOME/Code/landing_page/bin/notify}"

CONFIG_FILE="${VIDEO_SORTER_CONFIG:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/config.local.sh}"
[ -f "$CONFIG_FILE" ] && source "$CONFIG_FILE"

# Libraries whose queued files plex_refresh handles, as "section id|name|top folder".
# Other jobs may append paths to ${STATE_DIR}/refresh_pending_<section id> (one host
# path per line; ~/Code/arr-stack/bin/arr-import-watch does); plex_refresh is the only
# thing that ever asks Plex to scan for them. More libraries can be added in
# config.local.sh:  EXTRA_REFRESH_SECTIONS=("17|audiobooks|/Volumes/Media/Audiobooks")
REFRESH_SECTIONS=(
  "${PLEX_MOVIE_SECTION}|movies_unwatched|${MOVIE_DESTINATION}"
  "${PLEX_TV_SECTION}|tv_shows|${TV_DESTINATION}"
  "${EXTRA_REFRESH_SECTIONS[@]}"
)
