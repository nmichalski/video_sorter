#!/bin/bash
# Behavior tests for video_sorter.sh and plex_refresh. Run: tests/test_video_sorter.sh
# Each test builds a throwaway completed_downloads + destination tree, runs the
# real scripts against it, and checks what ended up on disk.
#
# Plex here is a stub (tests/stub_plex_curl, installed as "curl" on the PATH): these
# are fixture tests. They say nothing about how the real Plex behaves or how long a
# real import takes; `plex_refresh --check` against the live Plex is for that.
# The real queue in ~/.local/state/video_sorter and the real Plex are never touched:
# every run gets STATE_DIR, VIDEO_SORTER_CONFIG and the stub.

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/video_sorter.sh"
# Never the real notifier: a test that sets no NOTIFY_CMD of its own inherits this empty one
# (config.sh only fills it in when it is unset). On 2026-12-30 the cooldown tests, which ran
# without it, posted five fixture copies to the real #nick-media.
export NOTIFY_CMD=""
REFRESH="$ROOT/plex_refresh"
PASS=0
FAIL=0
TAB=$'\t'

setup() {
  T=$(mktemp -d "${TMPDIR:-/tmp}/video-sorter-test.XXXXXX")
  T=$(cd "$T" && pwd -P)
  mkdir -p "$T/downloads" "$T/tv" "$T/movies" "$T/audio" "$T/bin" "$T/state" "$T/plexlog"
  for f in plex_calls looping late_copy plex_down curl_args curl_stdin scanning indexed refresh_requests \
           full_scans lookup_types hang slow count_drift log_mode run.log; do : > "$T/$f"; done
  echo yes > "$T/auto_index"      # a scan request indexes what is in the folder
  # Stub out macOS banners (each one is a line in $T/banners)
  printf '#!/bin/sh\nfor a in "$@"; do last="$a"; done\necho "$*" >> "%s/banners"\nexit 0\n' "$T" > "$T/bin/osascript"
  : > "$T/banners"
  # Stand-in for landing_page's bin/notify: one line of arguments per call, then the text.
  printf '#!/bin/sh\nfor a in "$@"; do printf "[%%s]" "$a"; done >> "%s/notify-calls"; echo >> "%s/notify-calls"\ncat >> "%s/notify-texts"; echo >> "%s/notify-texts"\n[ -f "%s/notify-sleep" ] && sleep 5\necho queued\nexit $(cat "%s/notify-code" 2>/dev/null || echo 0)\n' "$T" "$T" "$T" "$T" "$T" "$T" > "$T/notify"
  chmod +x "$T/notify"
  : > "$T/notify-calls"; : > "$T/notify-texts"
  cp "$ROOT/tests/stub_plex_curl" "$T/bin/curl"
  # ls -f of a folder named in $T/looping returns the SMB fault: the first
  # names repeated over and over, the rest missing. Everything else is real ls.
  cat > "$T/bin/ls" <<EOF
#!/bin/sh
if [ "\$1" = "-f" ] && grep -qxF "\$2" "$T/looping"; then
  for r in 1 2 3; do echo .; echo ..; echo "Some Old Movie.mkv"; done
  exit 0
fi
exec /bin/ls "\$@"
EOF
  # date +%s answers from $T/now_epoch once a test has written one (see "aged");
  # every other call, and every call before that, is the real date.
  cat > "$T/bin/date" <<EOF
#!/bin/sh
if [ "\$1" = "+%s" ] && [ -s "$T/now_epoch" ]; then cat "$T/now_epoch"; exit 0; fi
exec /bin/date "\$@"
EOF
  chmod +x "$T/bin/"*
  echo 'PLEX_TOKEN="test-token"' > "$T/config.sh"
  NOW=1000000
}

teardown() {
  chmod -R u+w "$T" 2>/dev/null
  rm -rf "$T"
}

# 11MB sparse file (above the 10MB sample threshold)
make_video() {
  mkdir -p "$(dirname "$1")"
  dd if=/dev/zero of="$1" bs=1 count=0 seek=11534336 2>/dev/null
}

# The tests' clock. Nothing waits: a later run is just given a later time.
later() { NOW=$((NOW + $1)); }

run_sorter() {
  # $1 = settle window for downloads in seconds
  PATH="$T/bin:$PATH" \
  ORIGIN_DIR="$T/downloads" TV_DESTINATION="$T/tv" MOVIE_DESTINATION="$T/movies" \
  PIDFILE="$T/sorter.pid" VIDEO_SORTER_CONFIG="$T/config.sh" SETTLE_SECONDS="$1" \
  REFRESH_SETTLE="${SETTLE:-180}" STATE_DIR="$T/state" PLEX_REFRESH_NOW="$NOW" PLEX_REFRESH_FIXTURE=1 \
  NOTIFY_CMD="${NOTIFY-}" NOTIFY_TIMEOUT="${NOTIFY_TIMEOUT-30}" \
    "$SCRIPT" >> "$T/run.log" 2>&1
  status=$?
}

run_refresh() {  # one plex_refresh call at the tests' clock; arguments are passed on
  PATH="$T/bin:$PATH" \
  TV_DESTINATION="$T/tv" MOVIE_DESTINATION="$T/movies" VIDEO_SORTER_CONFIG="$T/config.sh" \
  REFRESH_SETTLE="${SETTLE:-180}" STATE_DIR="$T/state" PLEX_REFRESH_NOW="$NOW" PLEX_REFRESH_FIXTURE=1 \
  PLEX_LOG_DIR="$T/plexlog" PLEX_REFRESH_CHECK_WAIT=0 PLEX_REFRESH_CHECK_MIN_AGE="${MIN_AGE:-0}" \
  PLEX_REFRESH_BUDGET="${BUDGET:-12}" \
    "$REFRESH" "$@" >> "$T/run.log" 2>&1
  status=$?
}

queue() {  # queue <section> <path>: what another job (or the sorter) appends
  echo "$2" >> "$T/state/refresh_pending_$1"
}

# A file queued and seen once, then seen again after the settle time: ready.
queue_ready() {  # queue_ready <section> <path>
  make_video "$2"; queue "$1" "$2"
  run_refresh; later 181
}

requests() {  # scan requests for a section; with $2, only those for that folder
  if [ -n "$2" ]; then grep -cxF "$1$TAB$2" "$T/refresh_requests"; else grep -c "^$1$TAB" "$T/refresh_requests"; fi | tr -d ' '
}
events() {  # events <name> [path]: how many lines of that event (for that path)
  [ -f "$T/state/refresh_events.tsv" ] || { echo 0; return; }
  awk -F'\t' -v e="$1" -v p="$2" '$2 == e && (p == "" || $4 == p)' "$T/state/refresh_events.tsv" | wc -l | tr -d ' '
}
in_state() {  # how many files plex_refresh is still holding
  [ -f "$T/state/refresh_state.json" ] || { echo 0; return; }
  /usr/bin/ruby -rjson -e 'puts JSON.parse(File.read(ARGV[0]))["entries"].length' "$T/state/refresh_state.json" 2>/dev/null || echo unreadable
}
no_whole_scan() {  # no refresh without path= was ever sent
  test ! -s "$T/full_scans" && ! grep -qE '/library/sections/[0-9]+/refresh($|\?($|[^p]))' "$T/plex_calls"
}

check() {
  local desc="$1"; shift
  if "$@"; then
    PASS=$((PASS + 1)); echo "  ok   - $desc"
  else
    FAIL=$((FAIL + 1)); echo "  FAIL - $desc"; sed 's/^/         /' "$T/run.log"
  fi
}

echo "a download folder that changed within the settle window is left alone"
setup
make_video "$T/downloads/Shrek 4 Pack/Shrek 2001.mkv"
make_video "$T/downloads/Shrek 4 Pack/Shrek 2 2004.mkv"
run_sorter 300
check "no movies copied yet" test -z "$(ls -A "$T/movies")"
check "folder not marked as processed" test ! -e "$T/downloads/.Shrek 4 Pack"
teardown

echo "a settled download folder has every video copied, then is marked processed"
setup
make_video "$T/downloads/Shrek 4 Pack/Shrek 2001.mkv"
make_video "$T/downloads/Shrek 4 Pack/Shrek 2 2004.mkv"
make_video "$T/downloads/Shrek 4 Pack/Shrek The Third 2007.mkv"
make_video "$T/downloads/Shrek 4 Pack/Shrek Forever After 2010.mkv"
run_sorter 0
check "all four movies copied, each into its own folder" test "$(ls "$T/movies"/*/*.mkv | wc -l | tr -d ' ')" = 4
check "folder marked as processed" test -e "$T/downloads/.Shrek 4 Pack"
teardown

echo "a file moved late into an otherwise settled folder holds the whole folder back"
setup
make_video "$T/downloads/Show S01/Show S01E01.mkv"
make_video "$T/staging/Show S01E02.mkv"
touch -t 202001010000 "$T/staging/Show S01E02.mkv"   # finished long ago, as qBittorrent leaves it
sleep 3                                              # E01 is now older than the 2s window
mv "$T/staging/Show S01E02.mkv" "$T/downloads/Show S01/"
run_sorter 2
check "no episodes copied while the folder is still changing" test ! -d "$T/tv/Show"
check "folder not marked as processed" test ! -e "$T/downloads/.Show S01"
teardown

echo "a recently written loose video file is left alone; once settled it is copied"
setup
make_video "$T/downloads/Loose Movie 2020.mkv"
run_sorter 300
check "not copied while recent" test ! -e "$T/movies/Loose Movie (2020)/Loose Movie 2020.mkv"
check "not marked while recent" test ! -e "$T/downloads/.Loose Movie 2020.mkv"
run_sorter 0
check "copied once settled" test -e "$T/movies/Loose Movie (2020)/Loose Movie 2020.mkv"
check "marked once settled" test -e "$T/downloads/.Loose Movie 2020.mkv"
teardown

echo "if any copy in a folder fails, the folder is not marked, so the next run retries it"
setup
make_video "$T/downloads/Mixed Pack/Some Movie 2019.mkv"
make_video "$T/downloads/Mixed Pack/Show S02E01.mkv"
chmod a-w "$T/tv"            # TV destination unwritable -> episode copy fails
run_sorter 0
check "folder not marked after a failed copy" test ! -e "$T/downloads/.Mixed Pack"
chmod u+w "$T/tv"
run_sorter 0
check "episode copied on the retry" test -e "$T/tv/Show/Season 02/Show S02E01.mkv"
check "movie present after the retry" test -e "$T/movies/Some Movie (2019)/Some Movie 2019.mkv"
check "folder marked after the retry succeeds" test -e "$T/downloads/.Mixed Pack"
teardown

echo "a retry does not re-copy files already on the NAS at the same size"
setup
make_video "$T/downloads/Mixed Pack/Some Movie 2019.mkv"
make_video "$T/downloads/Mixed Pack/Show S02E01.mkv"
chmod a-w "$T/tv"
run_sorter 0
touch -t 202001010000 "$T/movies/Some Movie (2019)/Some Movie 2019.mkv"   # stamp the copy from the first run
chmod u+w "$T/tv"
run_sorter 0
check "movie from the first run left untouched" \
  test "$(stat -f %m "$T/movies/Some Movie (2019)/Some Movie 2019.mkv")" = "$(touch -t 202001010000 "$T/ref" && stat -f %m "$T/ref")"
check "missing episode copied" test -e "$T/tv/Show/Season 02/Show S02E01.mkv"
check "folder marked" test -e "$T/downloads/.Mixed Pack"
teardown

echo "a same-named file of a different size on the NAS is replaced"
setup
make_video "$T/downloads/Some Movie 2019.mkv"
mkdir -p "$T/movies/Some Movie (2019)"; echo "truncated" > "$T/movies/Some Movie (2019)/Some Movie 2019.mkv"
run_sorter 0
check "NAS copy now matches the download" \
  test "$(stat -f %z "$T/movies/Some Movie (2019)/Some Movie 2019.mkv")" = "$(stat -f %z "$T/downloads/Some Movie 2019.mkv")"
teardown

echo "TV episodes still sort into Show/Season folders"
setup
make_video "$T/downloads/The Show S03E07 1080p.mkv"
run_sorter 0
check "episode in The Show/Season 03" test -e "$T/tv/The Show/Season 03/The Show S03E07 1080p.mkv"
teardown

echo "each movie is copied into its own Title (Year) folder"
setup
make_video "$T/downloads/Blade.Runner.2049.2017.1080p.BluRay.x265-LAMA.mkv"
make_video "$T/downloads/The Odyssey (2026) 1080p BRRip AAC ESub  x265.mkv"
make_video "$T/downloads/Napoleon 2023 {edition-Director's Cut} 1080p WEBRip DDP Atmos 5 1 10bit H 265-iVy.mkv"
make_video "$T/downloads/2001.A.Space.Odyssey.1968.720p.mkv"
make_video "$T/downloads/Fantastic Fungi.mp4"
run_sorter 0
check "a year in the title is kept in the title" test -e "$T/movies/Blade Runner 2049 (2017)/Blade.Runner.2049.2017.1080p.BluRay.x265-LAMA.mkv"
check "a year already in parentheses" test -e "$T/movies/The Odyssey (2026)/The Odyssey (2026) 1080p BRRip AAC ESub  x265.mkv"
check "tags after the year are dropped" test -d "$T/movies/Napoleon (2023)"
check "a title that starts with a number" test -d "$T/movies/2001 A Space Odyssey (1968)"
check "no year: the file's name" test -e "$T/movies/Fantastic Fungi/Fantastic Fungi.mp4"
check "nothing loose at the top level" test -z "$(find "$T/movies" -maxdepth 1 -type f)"
teardown

echo "an existing folder for the movie is reused, whatever its case"
setup
mkdir -p "$T/movies/Shrek the Third (2007)"
make_video "$T/downloads/Shrek The Third 2007 BluRay 10Bit 1080p.mkv"
run_sorter 0
check "copied into the existing folder" test -e "$T/movies/Shrek the Third (2007)/Shrek The Third 2007 BluRay 10Bit 1080p.mkv"
check "no second folder" test "$(ls "$T/movies" | wc -l | tr -d ' ')" = 1
teardown

# --- the download cooldown (SETTLE_SECONDS) on its tracked default ---
#
# These run the sorter with SETTLE_SECONDS unset, so the default in config.sh is what
# is tested. A "date" stub answers +%s from $T/now_epoch, so an entry's age is exact
# and nothing sleeps. Fixture checks: they time nothing on the real machine.

newest_change() {  # the same reading the sorter takes: newest ctime in the entry
  find "$1" -exec stat -f %c {} + 2>/dev/null | sort -n | tail -1
}
aged() {  # aged <entry> <seconds>: "now" is that long after the entry last changed
  echo $(( $(newest_change "$1") + $2 )) > "$T/now_epoch"
}
run_sorter_default() {
  env -u SETTLE_SECONDS PATH="$T/bin:$PATH" \
  ORIGIN_DIR="$T/downloads" TV_DESTINATION="$T/tv" MOVIE_DESTINATION="$T/movies" \
  PIDFILE="$T/sorter.pid" VIDEO_SORTER_CONFIG="$T/config.sh" NOTIFY_CMD="${NOTIFY-}" \
  REFRESH_SETTLE="${SETTLE:-180}" STATE_DIR="$T/state" PLEX_REFRESH_NOW="$NOW" PLEX_REFRESH_FIXTURE=1 \
    "$SCRIPT" >> "$T/run.log" 2>&1
  status=$?
}
nothing_copied() { test -z "$(find "$T/movies" "$T/tv" -type f)"; }
no_markers() { test -z "$(find "$T/downloads" "$T/incomplete" -maxdepth 1 -name '.?*' 2>/dev/null)"; }

echo "default cooldown: a download that changed 29 seconds ago is left alone"
setup
make_video "$T/downloads/Quiet Film 2020.mkv"
aged "$T/downloads/Quiet Film 2020.mkv" 29
run_sorter_default
check "not copied at 29s" nothing_copied
check "not marked at 29s" test ! -e "$T/downloads/.Quiet Film 2020.mkv"
teardown

echo "default cooldown: exactly 30 seconds after the last change it is picked up"
setup
make_video "$T/downloads/Quiet Film 2020.mkv"
aged "$T/downloads/Quiet Film 2020.mkv" 30
run_sorter_default
check "copied at exactly 30s" test -e "$T/movies/Quiet Film (2020)/Quiet Film 2020.mkv"
check "marked at exactly 30s" test -e "$T/downloads/.Quiet Film 2020.mkv"
teardown

echo "default cooldown: 31 seconds after the last change it is picked up"
setup
make_video "$T/downloads/Quiet Pack/Quiet Film 2020.mkv"
aged "$T/downloads/Quiet Pack" 31
run_sorter_default
check "copied at 31s" test -e "$T/movies/Quiet Film (2020)/Quiet Film 2020.mkv"
check "marked at 31s" test -e "$T/downloads/.Quiet Pack"
teardown

echo "default cooldown: a folder that had settled and then changed is held back whole"
setup
make_video "$T/downloads/Show S01/Show S01E01.mkv"
before=$(newest_change "$T/downloads/Show S01")
sleep 2                                               # so the change below has a later ctime
make_video "$T/downloads/Show S01/Show S01E02.mkv"    # a second file arrives
after=$(newest_change "$T/downloads/Show S01")
check "the change moved the folder's newest ctime" test "$after" -gt "$before"
echo $((before + 31)) > "$T/now_epoch"                # E01 alone has been quiet for 31s
run_sorter_default
check "nothing copied: the cooldown counts from the newest change" nothing_copied
check "folder not marked" test ! -e "$T/downloads/.Show S01"
aged "$T/downloads/Show S01" 30
run_sorter_default
check "both episodes copied 30s after the last change" \
  test -e "$T/tv/Show/Season 01/Show S01E01.mkv" -a -e "$T/tv/Show/Season 01/Show S01E02.mkv"
check "folder marked" test -e "$T/downloads/.Show S01"
teardown

echo "default cooldown: partial files (.!qB, .part) are never copied or marked, however old"
setup
make_video "$T/downloads/Partial Film 2021.mkv.!qB"
make_video "$T/downloads/Other Film 2022.mkv.part"
make_video "$T/downloads/Partial Pack/Third Film 2023.mkv.!qB"
aged "$T/downloads" 1000
run_sorter_default
check "nothing copied" nothing_copied
check "nothing marked" no_markers
teardown

echo "default cooldown: a finished video beside a partial still being written is held back"
setup
make_video "$T/downloads/Mixed Pack/Done Film 2020.mkv"
make_video "$T/downloads/Mixed Pack/Next Film 2021.mkv.!qB"
echo "more" >> "$T/downloads/Mixed Pack/Next Film 2021.mkv.!qB"    # the write that is under way
aged "$T/downloads/Mixed Pack" 10
run_sorter_default
check "the finished video is not copied yet" nothing_copied
check "folder not marked" test ! -e "$T/downloads/.Mixed Pack"
teardown

echo "default cooldown: a video outside ORIGIN_DIR (an incomplete folder beside it) is never touched"
setup
make_video "$T/incomplete/Unfinished Film 2024.mkv"
make_video "$T/incomplete/Unfinished Pack/Unfinished Show S01E01.mkv"
aged "$T/incomplete" 1000
run_sorter_default
check "nothing copied" nothing_copied
check "nothing marked in either folder" no_markers
check "the run itself was clean" test "$status" = 0
teardown

echo "default cooldown: a processed download is not copied or queued again by later runs"
setup
make_video "$T/downloads/Once Film 2020.mkv"
aged "$T/downloads/Once Film 2020.mkv" 30
run_sorter_default
check "copied and marked by the first run" \
  test -e "$T/movies/Once Film (2020)/Once Film 2020.mkv" -a -e "$T/downloads/.Once Film 2020.mkv"
touch -t 202001010000 "$T/movies/Once Film (2020)/Once Film 2020.mkv"     # stamp the first copy
aged "$T/downloads/Once Film 2020.mkv" 90;  run_sorter_default
aged "$T/downloads/Once Film 2020.mkv" 150; run_sorter_default
check "found for processing once in three runs" test "$(grep -c 'Files to process' "$T/run.log")" = 1
check "copied once in three runs" test "$(grep -c '└─ copied' "$T/run.log")" = 1
check "the first copy was not written again" \
  test "$(stat -f %m "$T/movies/Once Film (2020)/Once Film 2020.mkv")" = "$(touch -t 202001010000 "$T/ref" && stat -f %m "$T/ref")"
check "queued for Plex once" test "$(in_state)" = 1
teardown

echo "default cooldown: a run that finds a live sorter's pidfile exits and copies nothing"
setup
make_video "$T/downloads/Locked Film 2020.mkv"
aged "$T/downloads/Locked Film 2020.mkv" 1000
echo $$ > "$T/sorter.pid"                             # this test shell: a live pid
run_sorter_default
check "nothing copied" nothing_copied
check "not marked" test ! -e "$T/downloads/.Locked Film 2020.mkv"
check "exit 0, saying why" test "$status" = 0 && grep -q "instance already running" "$T/run.log"
check "the other run's pidfile is left in place" test "$(cat "$T/sorter.pid")" = "$$"
teardown

echo "cooldown precedence: config.local.sh, then the environment, then the default in config.sh"
setup
make_video "$T/downloads/Env Film 2020.mkv"
aged "$T/downloads/Env Film 2020.mkv" 20
run_sorter 10
check "an environment value (10) beats the default: copied at 20s" test -e "$T/movies/Env Film (2020)/Env Film 2020.mkv"
teardown
setup
echo 'SETTLE_SECONDS=120' >> "$T/config.sh"
make_video "$T/downloads/Local Film 2020.mkv"
aged "$T/downloads/Local Film 2020.mkv" 60
run_sorter_default
check "a config-file value (120) beats the default: not copied at 60s" nothing_copied
run_sorter 10
check "a config-file value (120) beats the environment (10): not copied at 60s" nothing_copied
check "not marked" test ! -e "$T/downloads/.Local Film 2020.mkv"
aged "$T/downloads/Local Film 2020.mkv" 120
run_sorter 10
check "copied once the config-file value is reached" test -e "$T/movies/Local Film (2020)/Local Film 2020.mkv"
teardown

echo "tracked defaults: config.sh alone gives SETTLE_SECONDS=30 and REFRESH_SETTLE=180"
setup
: > "$T/empty_config.sh"
defaults=$(env -i HOME="$T" PATH=/usr/bin:/bin VIDEO_SORTER_CONFIG="$T/empty_config.sh" \
  bash -c 'source "$1"; echo "SETTLE_SECONDS=$SETTLE_SECONDS REFRESH_SETTLE=$REFRESH_SETTLE"' _ "$ROOT/config.sh")
check "SETTLE_SECONDS defaults to 30" test "${defaults%% *}" = "SETTLE_SECONDS=30"
check "REFRESH_SETTLE still defaults to 180" test "${defaults##* }" = "REFRESH_SETTLE=180"
teardown

# --- plex_refresh, against the stub Plex ---

echo "a copied movie: Plex is asked for its folder only, once the file has settled, then read back"
setup
make_video "$T/downloads/New Film 2026.mkv"
FILM="$T/movies/New Film (2026)/New Film 2026.mkv"
run_sorter 0
check "copied" test -e "$FILM"
check "nothing asked of Plex right after the copy" test "$(requests 1)" = 0 -a ! -s "$T/plex_calls"
later 100; run_sorter 0
check "nothing asked inside the settle time" test "$(requests 1)" = 0 -a "$(events listed)" = 0
later 81; run_sorter 0
check "after the settle time: listed, and one request for the movie's own folder" \
  test "$(events listed "$FILM")" = 1 -a "$(requests 1 "$T/movies/New Film (2026)")" = 1 -a "$(requests 1)" = 1
check "not counted as indexed before the readback" test "$(events indexed)" = 0 -a "$(in_state)" = 1
later 5; run_sorter 0
check "indexed on the next pass, by the readback" test "$(events indexed "$FILM")" = 1 -a "$(in_state)" = 0
later 60; run_sorter 0; later 600; run_sorter 0
check "asked only once" test "$(requests 1)" = 1 -a "$(events refresh_requested)" = 1
check "no whole-library scan was ever requested" no_whole_scan
check "the TV library was not asked" test "$(requests 3)" = 0
check "events are whole lines: time, event, section, path as queued" \
  test "$(awk -F'\t' 'NF == 4 && $1 ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$/ && $3 == "1"' "$T/state/refresh_events.tsv" | wc -l | tr -d ' ')" = 3
check "in the order listed, refresh_requested, indexed" \
  test "$(cut -f2 "$T/state/refresh_events.tsv" | tr '\n' ' ')" = "listed refresh_requested indexed "
check "every run exited 0" test "$status" = 0
teardown

echo "a file that is still growing is held back until its size has stopped changing"
setup
F="$T/movies/Growing Film (2026)/Growing.Film.2026.mkv"
make_video "$F"; queue 1 "$F"
run_refresh
later 200; echo "more" >> "$F"; run_refresh
check "not ready on the call that sees a new size, however long since the last" test "$(events listed)" = 0 -a "$(requests 1)" = 0
later 100; run_refresh
check "not ready 100s after the size changed" test "$(events listed)" = 0 -a "$(requests 1)" = 0
later 81; run_refresh
check "ready once the same size was seen 180s apart" test "$(events listed "$F")" = 1 -a "$(requests 1)" = 1
teardown

echo "an empty file is never ready"
setup
F="$T/movies/Empty Film (2026)/Empty.Film.2026.mkv"
mkdir -p "$(dirname "$F")"; : > "$F"; queue 1 "$F"
run_refresh; later 200; run_refresh; later 200; run_refresh
check "not listed, not requested" test "$(events listed)" = 0 -a "$(requests 1)" = 0 -a "$(in_state)" = 1
teardown

echo "Plex is not asked while a folder's listing repeats names or lacks the file"
setup
F="$T/movies/New Film (2026)/New.Film.2026.mkv"
queue_ready 1 "$F"
echo "$T/movies" > "$T/looping"      # the movie's own folder lists fine; the top level loops
run_refresh; later 5; run_refresh
check "held back while the top folder loops" test "$(requests 1)" = 0 -a "$(events listed)" = 0
check "the log says why" grep -q "lists repeated names (SMB fault)" "$T/run.log"
echo "$T/movies/New Film (2026)" > "$T/looping"
later 5; run_refresh
check "held back while the movie's own folder loops" test "$(requests 1)" = 0
: > "$T/looping"
# the listing loses the new file (it is still there on disk)
cat > "$T/bin/ls" <<EOF
#!/bin/sh
[ "\$1" = "-f" ] && { /bin/ls -f "\$2" | grep -v "New.Film.2026.mkv"; exit 0; }
exec /bin/ls "\$@"
EOF
later 5; run_refresh
check "held back while the file is not in the listing" test "$(requests 1)" = 0 -a "$(events listed)" = 0
rm "$T/bin/ls"
later 5; run_refresh
check "asked once the listings are healthy" test "$(requests 1)" = 1 -a "$(events listed "$F")" = 1
teardown

echo "one request per folder: a path queued twice, and two files in one folder"
setup
A="$T/tv/Show/Season 01/Show S01E01.mkv"; B="$T/tv/Show/Season 01/Show S01E02.mkv"
make_video "$A"; make_video "$B"
queue 3 "$A"; queue 3 "$A"; queue 3 "$B"
run_refresh
check "the path queued twice is one entry" test "$(in_state)" = 2
queue 3 "$A"; later 181; run_refresh
check "queued a third time while under way: still one entry" test "$(in_state)" = 2
check "one request covers both files" test "$(requests 3)" = 1 -a "$(requests 3 "$T/tv/Show/Season 01")" = 1
check "each file has its own events" test "$(events refresh_requested "$A")" = 1 -a "$(events refresh_requested "$B")" = 1
later 5; run_refresh
check "both indexed" test "$(events indexed)" = 2 -a "$(in_state)" = 0
teardown

echo "one outstanding request per folder: a later file waits until the earlier request is due again"
setup
: > "$T/auto_index"
A="$T/tv/Show/Season 01/Show S01E01.mkv"; B="$T/tv/Show/Season 01/Show S01E02.mkv"
make_video "$A"; queue 3 "$A"; SETTLE=10 run_refresh
later 11; make_video "$B"; queue 3 "$B"; SETTLE=10 run_refresh       # A asked for; B seen for the first time
check "first file requested" test "$(requests 3)" = 1 -a "$(events refresh_requested "$A")" = 1
later 11; SETTLE=10 run_refresh                                      # B ready; A's request 11s old
check "B is listed but not asked for while A's request is outstanding" test "$(events listed "$B")" = 1 -a "$(requests 3)" = 1
later 30; SETTLE=10 run_refresh
check "still one request 41s in" test "$(requests 3)" = 1
later 20; SETTLE=10 run_refresh                                      # 61s: A is due again
check "A's second request and B's first went as one request" \
  test "$(requests 3)" = 2 -a "$(events refresh_requested "$A")" = 2 -a "$(events refresh_requested "$B")" = 1
teardown

echo "Plex is not asked while it reports that library scanning; one request per library per pass"
setup
A="$T/movies/First Film (2026)/First.Film.2026.mkv"; B="$T/movies/Second Film (2026)/Second.Film.2026.mkv"
make_video "$A"; make_video "$B"; queue 1 "$A"; queue 1 "$B"
run_refresh; later 181
echo 1 > "$T/scanning"
run_refresh; later 5; run_refresh
check "listed, but nothing asked while library 1 is scanning" test "$(events listed)" = 2 -a "$(requests 1)" = 0
echo 3 > "$T/scanning"
later 5; run_refresh
check "another library scanning does not hold it; one folder asked in this pass" test "$(requests 1)" = 1
later 5; run_refresh
check "the second folder asked on the next pass" test "$(requests 1)" = 2
check "one request for each folder" test "$(requests 1 "$T/movies/First Film (2026)")" = 1 -a "$(requests 1 "$T/movies/Second Film (2026)")" = 1
later 5; run_refresh
check "both indexed" test "$(events indexed)" = 2
check "no whole-library scan" no_whole_scan
teardown

echo "a TV episode copied by the sorter asks the TV library for its season folder"
setup
make_video "$T/downloads/The Show S03E07 1080p.mkv"
run_sorter 0; later 181; run_sorter 0; later 5; run_sorter 0
check "season folder requested in library 3" test "$(requests 3 "$T/tv/The Show/Season 03")" = 1 -a "$(requests 3)" = 1
check "movie library not asked" test "$(requests 1)" = 0
check "looked up as an episode" grep -qxF "3${TAB}4" "$T/lookup_types"
check "indexed" test "$(events indexed "$T/tv/The Show/Season 03/The Show S03E07 1080p.mkv")" = 1
teardown

echo "an extra library from the config (audiobooks, section 17) is still drained"
setup
echo "EXTRA_REFRESH_SECTIONS=(\"17|audiobooks|$T/audio\")" >> "$T/config.sh"
F="$T/audio/Some Author/Some Book/01 - Chapter.mp3"
queue_ready 17 "$F"
echo "$T/audio" > "$T/looping"
run_refresh
check "held back while the extra library's top folder lists badly" test "$(requests 17)" = 0
: > "$T/looping"
later 5; run_refresh
check "the book's folder requested in library 17" test "$(requests 17 "$T/audio/Some Author/Some Book")" = 1
later 5; run_refresh
check "looked up as a track, and indexed" test "$(events indexed "$F")" = 1 && grep -qxF "17${TAB}10" "$T/lookup_types"
check "movies and TV not asked" test "$(requests 1)" = 0 -a "$(requests 3)" = 0
teardown

echo "a library not in the config is not drained"
setup
F="$T/audio/Some Author/Some Book/01 - Chapter.mp3"
make_video "$F"; queue 17 "$F"
run_refresh; later 181; run_refresh
check "its queue file is left alone" test -s "$T/state/refresh_pending_17" -a "$(requests 17)" = 0
teardown

echo "an upgrade is not indexed until Plex has the new file's path"
setup
: > "$T/auto_index"
OLD="$T/movies/Some Film (2019)/Some.Film.2019.720p.mkv"; NEW="$T/movies/Some Film (2019)/Some.Film.2019.1080p.mkv"
make_video "$OLD"; echo "$OLD" > "$T/indexed"
queue_ready 1 "$NEW"
run_refresh; later 5; run_refresh; later 5; run_refresh
check "requested, but the old file in the same folder does not count" test "$(requests 1)" = 1 -a "$(events indexed)" = 0 -a "$(in_state)" = 1
echo "$NEW" >> "$T/indexed"
later 5; run_refresh
check "indexed once Plex has the queued path" test "$(events indexed "$NEW")" = 1 -a "$(in_state)" = 0
teardown

echo "a file directly in a library's top folder is refused: asking would scan the whole library"
setup
F="$T/movies/Loose.Film.2026.mkv"
make_video "$F"; queue 1 "$F"
run_refresh; first=$status; later 181; run_refresh; later 5; run_refresh
check "never requested" test "$(requests 1)" = 0 && no_whole_scan
check "dropped with a not_requested event and a log line" test "$(in_state)" = 0 -a "$(events not_requested "$F")" = 1 && grep -q "left to Plex's own scan" "$T/run.log"
check "not a failure" test "$first" = 0 -a "$status" = 0
teardown

echo "a file outside the library's folders in Plex is refused too"
setup
F="$T/elsewhere/Stray Film (2026)/Stray.Film.2026.mkv"
queue_ready 1 "$F"
run_refresh
check "never requested, dropped, exit 1" test "$(requests 1)" = 0 -a "$(in_state)" = 0 -a "$status" = 1 -a "$(events not_requested "$F")" = 1
teardown

echo "folder names with spaces, & and accents reach Plex whole"
setup
F="$T/movies/Songbirds & Snakes - Pokémon #1 (2023)/Songbirds & Snakes é.mkv"
queue_ready 1 "$F"
run_refresh; later 5; run_refresh
check "the request names the exact folder" test "$(requests 1 "$T/movies/Songbirds & Snakes - Pokémon #1 (2023)")" = 1
check "the path is percent-encoded in the URL" bash -c 'grep "refresh?path=" "$1" | grep -q "Songbirds%20%26%20Snakes" && ! grep "refresh?path=" "$1" | grep -q "[ &#+]"' _ "$T/plex_calls"
check "indexed" test "$(events indexed "$F")" = 1
teardown

echo "Plex not answering: files stay queued and the retry clock does not start"
setup
: > "$T/auto_index"
F="$T/movies/New Film (2026)/New.Film.2026.mkv"
queue_ready 1 "$F"
echo down > "$T/plex_down"
run_refresh
check "exit 1, nothing recorded as requested, file kept" test "$status" = 1 -a "$(events refresh_requested)" = 0 -a "$(in_state)" = 1
later 2000; run_refresh
check "still kept after a long outage" test "$status" = 1 -a "$(in_state)" = 1 -a "$(events not_indexed)" = 0
: > "$T/plex_down"
later 5; run_refresh
check "asked as soon as Plex answers" test "$status" = 0 -a "$(requests 1)" = 1 -a "$(events refresh_requested "$F")" = 1

echo "not indexed: asked again at 1, 3 and 7 minutes, given up at 10"
later 30; run_refresh
check "30s: not asked again" test "$(requests 1)" = 1
later 31; run_refresh
check "1 minute: second request" test "$(requests 1)" = 2
later 60; run_refresh
check "2 minutes: nothing" test "$(requests 1)" = 2
later 60; run_refresh
check "3 minutes: third request" test "$(requests 1)" = 3
later 200; run_refresh
check "6m21s: nothing" test "$(requests 1)" = 3
later 40; run_refresh
check "7 minutes: fourth request" test "$(requests 1)" = 4 -a "$(events refresh_requested "$F")" = 4
later 170; run_refresh
check "9m51s: still waiting, exit 0" test "$(requests 1)" = 4 -a "$status" = 0 -a "$(in_state)" = 1
later 10; run_refresh
check "10 minutes: NOT INDEXED, exit 1, dropped" test "$status" = 1 -a "$(events not_indexed "$F")" = 1 -a "$(in_state)" = 0 && grep -q "NOT INDEXED" "$T/run.log"
later 60; run_refresh
check "the next pass is clean" test "$status" = 0 -a "$(requests 1)" = 4
check "no whole-library fallback at any point" no_whole_scan
teardown

echo "an outage after the request is not counted against the file"
setup
: > "$T/auto_index"
F="$T/movies/New Film (2026)/New.Film.2026.mkv"
queue_ready 1 "$F"
run_refresh
later 10; echo down > "$T/plex_down"; run_refresh
later 900; run_refresh
: > "$T/plex_down"; later 5; run_refresh
check "not given up when Plex comes back 15 minutes later" test "$(events not_indexed)" = 0 -a "$(in_state)" = 1
echo "$F" > "$T/indexed"; later 5; run_refresh
check "indexed once Plex has it" test "$(events indexed "$F")" = 1
teardown

echo "a pass killed mid-way leaves a whole state file and the next pass resumes"
setup
: > "$T/auto_index"
A="$T/movies/First Film (2026)/First.Film.2026.mkv"; B="$T/movies/Second Film (2026)/Second.Film.2026.mkv"
make_video "$A"; make_video "$B"; queue 1 "$A"; queue 1 "$B"
run_refresh; later 181; run_refresh; later 5; run_refresh     # both requested
echo "$A" > "$T/indexed"; echo "$B" >> "$T/indexed"
echo "Second.Film" > "$T/hang"                                 # the readback of B never returns
later 5
( run_refresh ) & runner=$!
sleep 2
pkill -9 -f "^/usr/bin/ruby $REFRESH\$" 2>/dev/null; pkill -9 -f "$T/bin/curl" 2>/dev/null
wait "$runner" 2>/dev/null
check "A was indexed before the kill, B is still held" test "$(events indexed "$A")" = 1 -a "$(events indexed "$B")" = 0 -a "$(in_state)" = 1
: > "$T/hang"
later 5; run_refresh
check "the next pass is not locked out and finishes B" test "$status" = 0 -a "$(events indexed "$B")" = 1 -a "$(in_state)" = 0
check "nothing indexed twice, nothing asked twice" test "$(events indexed)" = 2 -a "$(requests 1)" = 2
teardown

echo "two calls at once: the second exits 0 and asks Plex nothing"
setup
F="$T/movies/New Film (2026)/New.Film.2026.mkv"
queue_ready 1 "$F"
echo 2 > "$T/slow"                     # the first call spends two seconds on Plex's library list
( run_refresh; echo "$status" > "$T/first_status" ) & runner=$!
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do [ -s "$T/plex_calls" ] && break; sleep 0.1; done
before=$(wc -l < "$T/plex_calls" | tr -d ' ')     # the first call is now inside that Plex call, lock held
run_refresh
check "the second call exits 0" test "$status" = 0
check "the second call made no Plex call" test "$before" = 1 -a "$(wc -l < "$T/plex_calls" | tr -d ' ')" = 1
wait "$runner"
check "the first call finished normally" test "$(cat "$T/first_status")" = 0
check "the folder was asked for once" test "$(requests 1)" = 1 -a "$(events refresh_requested)" = 1
teardown

echo "cutover: queue files left by the old video_sorter.sh are adopted"
setup
A="$T/movies/Old Film (2026)/Old.Film.2026.mkv"; B="$T/movies/New Film (2026)/New.Film.2026.mkv"; C="$T/movies/Third Film (2026)/Third.Film.2026.mkv"
make_video "$A"; make_video "$B"; make_video "$C"
echo "$A" > "$T/state/refresh_draining_1"       # the old script was mid-drain
echo "$B" > "$T/state/refresh_pending_1"
echo "$C" > "$T/state/refresh_intake_1"         # a new pass was killed after renaming
run_refresh
check "all three taken in" test "$(in_state)" = 3
check "no queue file left behind" test ! -e "$T/state/refresh_draining_1" -a ! -e "$T/state/refresh_pending_1" -a ! -e "$T/state/refresh_intake_1"
later 181; run_refresh; later 5; run_refresh; later 5; run_refresh; later 5; run_refresh; later 5; run_refresh
check "each folder asked for once, all indexed" test "$(requests 1)" = 3 -a "$(events indexed)" = 3 -a "$(in_state)" = 0
teardown

echo "an unreadable state file is set aside, not fatal"
setup
echo "{not json" > "$T/state/refresh_state.json"
F="$T/movies/New Film (2026)/New.Film.2026.mkv"; make_video "$F"; queue 1 "$F"
run_refresh
check "exit 1 once, the bad file kept aside, the new file taken in" test "$status" = 1 -a "$(in_state)" = 1 -a -n "$(ls "$T/state" | grep 'refresh_state.json.bad-')"
later 5; run_refresh
check "clean afterwards" test "$status" = 0
teardown

echo "an idle pass asks Plex nothing; a pass out of time stops and keeps its files"
setup
run_refresh
check "empty queue: exit 0, no Plex call" test "$status" = 0 -a ! -s "$T/plex_calls"
F="$T/movies/New Film (2026)/New.Film.2026.mkv"
queue_ready 1 "$F"
BUDGET=0 run_refresh
check "no time left: no Plex call, file kept" test ! -s "$T/plex_calls" -a "$(in_state)" = 1
later 5; run_refresh
check "the next pass carries on" test "$(requests 1)" = 1
teardown

echo "the Plex token is never an argument, a log line or in the state"
setup
F="$T/movies/New Film (2026)/New.Film.2026.mkv"
queue_ready 1 "$F"
run_refresh; later 5; run_refresh
check "Plex was asked and answered" test "$(requests 1)" = 1 -a "$(events indexed)" = 1
check "token not in any curl argument" bash -c '! grep -qF test-token "$1"' _ "$T/curl_args"
check "token sent to curl on stdin" grep -qF test-token "$T/curl_stdin"
check "token not in the log, the state or the events" bash -c '! grep -rqF test-token "$1/run.log" "$1/state"' _ "$T"
teardown

echo "without a token nothing is asked and the files are kept"
setup
: > "$T/config.sh"
F="$T/movies/New Film (2026)/New.Film.2026.mkv"
queue_ready 1 "$F"
run_refresh
check "exit 1, no Plex call, file kept" test "$status" = 1 -a ! -s "$T/plex_calls" -a "$(in_state)" = 1
teardown

echo "installed copy: config.local.sh is found beside the script, whatever the caller's folder"
setup
mkdir "$T/install"; cp "$ROOT/plex_refresh" "$ROOT/config.sh" "$ROOT/video_sorter.sh" "$T/install/"
echo 'PLEX_TOKEN="beside-token"' > "$T/install/config.local.sh"
F="$T/movies/New Film (2026)/New.Film.2026.mkv"; make_video "$F"; queue 1 "$F"
installed() {
  ( cd / && PATH="$T/bin:$PATH" MOVIE_DESTINATION="$T/movies" TV_DESTINATION="$T/tv" STATE_DIR="$T/state" \
      PLEX_REFRESH_NOW="$NOW" PLEX_REFRESH_FIXTURE=1 "$T/install/plex_refresh" >> "$T/run.log" 2>&1 )
}
installed; later 181; installed
check "the token from config.local.sh reached curl" grep -qF beside-token "$T/curl_stdin"
check "the folder was asked for" test "$(requests 1)" = 1
teardown

echo "an unknown argument does nothing"
setup
F="$T/movies/New Film (2026)/New.Film.2026.mkv"; make_video "$F"; queue 1 "$F"
run_refresh --chek
check "exit 2, queue untouched, no Plex call" test "$status" = 2 -a -s "$T/state/refresh_pending_1" -a ! -s "$T/plex_calls"
teardown

# --- plex_refresh --check (gates 1 and 2), against the stub ---

check_fixture() {
  setup
  : > "$T/auto_index"
  MOVIE="$T/movies/Old Film (2020)/Old.Film.2020.mkv"; EPISODE="$T/tv/Old Show/Season 01/Old Show S01E01.mkv"
  make_video "$MOVIE"; make_video "$EPISODE"
  printf '%s\n%s\n' "$MOVIE" "$EPISODE" > "$T/indexed"
  echo scoped > "$T/log_mode"
  queue 1 "$T/movies/Waiting Film (2026)/Waiting.Film.2026.mkv"     # the queue must not be touched
}
gate() {  # the result recorded for a gate in gates.jsonl
  /usr/bin/ruby -rjson -e 'r = File.readlines(ARGV[0]).map { |l| JSON.parse(l) }.select { |x| x["gate"] == ARGV[1] }.last; puts r ? r["result"] : "none"' "$T/state/gates.jsonl" "$1"
}

echo "--check: both gates pass against a Plex that scans only the folder"
check_fixture
run_refresh --check
check "exit 0" test "$status" = 0
check "gate 1 PASS with the counts and the folder" grep -q "^gate-1: PASS  library 1 count 1 -> 1; scan lines inside the folder 1, outside it 0; .*folder: $T/movies/Old Film (2020)\$" "$T/run.log"
check "gate 2 PASS for the film and the episode" bash -c 'grep "^gate-2: PASS" "$1" | grep -q "movie found by path.*episode found by path"' _ "$T/run.log"
check "one scan request, for that folder" test "$(requests 1 "$T/movies/Old Film (2020)")" = 1 -a "$(wc -l < "$T/refresh_requests" | tr -d ' ')" = 1
check "rows written to gates.jsonl, marked as a fixture run here" test "$(gate gate-1)" = pass -a "$(gate gate-2)" = pass && grep -q '"run":"fixture"' "$T/state/gates.jsonl"
check "the queue, the state and the events file are untouched" test -s "$T/state/refresh_pending_1" -a ! -e "$T/state/refresh_state.json" -a ! -e "$T/state/refresh_events.tsv"
check "the token is not printed or recorded" bash -c '! grep -rqF test-token "$1/run.log" "$1/state" "$1/curl_args"' _ "$T"
check "no whole-library scan" no_whole_scan
teardown

echo "--check: gate 1 fails when the item count changes"
check_fixture; echo yes > "$T/count_drift"
run_refresh --check
check "FAIL, exit 1" test "$status" = 1 -a "$(gate gate-1)" = fail && grep -q "^gate-1: FAIL  the item count changed. library 1 count 1 -> 2" "$T/run.log"
teardown

echo "--check: gate 1 fails when Plex's log shows the folder was dropped from the request"
check_fixture; echo dropped > "$T/log_mode"
run_refresh --check
check "FAIL, exit 1" test "$status" = 1 -a "$(gate gate-1)" = fail && grep -q "^gate-1: FAIL  Plex's log shows the request without its folder" "$T/run.log"
teardown

echo "--check: gate 1 fails when Plex's log shows another folder of the library scanned"
check_fixture; echo outside > "$T/log_mode"
run_refresh --check
check "FAIL, naming the folder" test "$status" = 1 -a "$(gate gate-1)" = fail && grep -q "scanned outside the folder: $T/movies/Some Other Film (2001)" "$T/run.log"
teardown

echo "--check: an unchanged count with nothing in Plex's log is not a pass"
check_fixture; echo none > "$T/log_mode"
run_refresh --check
check "count unchanged, log not confirmed; exit 1" test "$status" = 1 -a "$(gate gate-1)" = "count unchanged, log not confirmed" && grep -q "^gate-1: count unchanged, log not confirmed" "$T/run.log"
check "gate 2 still reported" test "$(gate gate-2)" = pass
teardown

echo "--check: a whole-library scan asked for by something else is no sample, not a fail"
check_fixture; echo other_whole > "$T/log_mode"
run_refresh --check
check "no sample; exit 1" test "$status" = 1 -a "$(gate gate-1)" = "no sample" && grep -q "^gate-1: no sample  something else asked for a whole scan" "$T/run.log"
teardown

echo "--check: no sample when no movie folder has been unchanged long enough"
check_fixture
MIN_AGE=3600 run_refresh --check
check "no sample for both; exit 1; Plex not asked to scan" test "$status" = 1 -a "$(gate gate-1)" = "no sample" -a "$(gate gate-2)" = "no sample" -a ! -s "$T/refresh_requests"
teardown

echo "--check: gate 2 fails when Plex does not return the episode by its path"
check_fixture; echo "$MOVIE" > "$T/indexed"
run_refresh --check
check "FAIL, exit 1, gate 1 unaffected" test "$status" = 1 -a "$(gate gate-2)" = fail -a "$(gate gate-1)" = pass && grep -q "episode NOT found by path" "$T/run.log"
teardown

echo "--check: Plex not answering is no sample"
check_fixture; echo down > "$T/plex_down"
run_refresh --check
check "no sample; exit 1" test "$status" = 1 -a "$(gate gate-1)" = "no sample" -a "$(gate gate-2)" = "no sample"
teardown

notices() { wc -l < "$T/notify-calls" | tr -d ' '; }
banners() { wc -l < "$T/banners" | tr -d ' '; }

echo "with the Slack route on, a copied movie is one routine notice on the media route, not a banner"
setup
make_video "$T/downloads/Tom & Jerry 2021.mkv"
NOTIFY="$T/notify" run_sorter 0
check "copied" test -e "$T/movies/Tom & Jerry (2021)/Tom & Jerry 2021.mkv"
key=$(/sbin/md5 -q -s "$T/movies/Tom & Jerry (2021)/Tom & Jerry 2021.mkv"); folder=$(/sbin/md5 -q -s "$T/movies/Tom & Jerry (2021)")
check "one notice: route media, keyed by the NAS path and size, the movie folder's thread, no action" \
  test "$(cat "$T/notify-calls")" = "[post][--route][media][--key][video_sorter:$key:11534336][--thread][video_sorter:movie:$folder]"
check "it names the file, Slack markup escaped" grep -qF ':movie_camera: video_sorter copied `Tom &amp; Jerry 2021.mkv` to the NAS (New Movies)' "$T/notify-texts"
check "no banner, nothing logged about it" test "$(banners)" = 0 -a "$(grep -c 'notice not queued' "$T/run.log")" = 0
NOTIFY="$T/notify" run_sorter 0
check "a second run: no second notice" test "$(notices)" = 1
teardown

echo "episodes of one show on one day share a thread"
setup
make_video "$T/downloads/Show S01/Show S01E01.mkv"
make_video "$T/downloads/Show S01/Show S01E02.mkv"
NOTIFY="$T/notify" run_sorter 0
check "two notices, two keys" test "$(notices)" = 2 -a "$(cut -d']' -f5 "$T/notify-calls" | sort -u | wc -l | tr -d ' ')" = 2
check "one thread: the show and today" test "$(grep -c "\[video_sorter:tv:$(/sbin/md5 -q -s Show):$(/bin/date +%F)\]" "$T/notify-calls")" = 2
check "they say TV Shows" test "$(grep -c 'to the NAS (TV Shows)' "$T/notify-texts")" = 2
teardown

echo "Slack route off (notify exit 3): the banner, as before, quietly"
setup
make_video "$T/downloads/Some Movie 2019.mkv"
echo 3 > "$T/notify-code"
NOTIFY="$T/notify" run_sorter 0; sleep 0.3
check "asked, then the banner, nothing logged" test "$(notices)" = 1 -a "$(banners)" = 1 -a "$(grep -c 'notice not queued' "$T/run.log")" = 0
teardown

echo "the notifier failing: the banner, and a line in the log; the copy still counts"
setup
make_video "$T/downloads/Some Movie 2019.mkv"
echo 1 > "$T/notify-code"
NOTIFY="$T/notify" run_sorter 0; sleep 0.3
check "banner, logged, marked processed" test "$(banners)" = 1 -a "$(grep -c 'notice not queued (exit 1' "$T/run.log")" = 1 -a -e "$T/downloads/.Some Movie 2019.mkv"
teardown

echo "the notifier hanging: cut off, the banner instead"
setup
make_video "$T/downloads/Some Movie 2019.mkv"
: > "$T/notify-sleep"
began=$(/bin/date +%s); NOTIFY="$T/notify" NOTIFY_TIMEOUT=1 run_sorter 0; took=$(( $(/bin/date +%s) - began )); sleep 0.3
check "within a few seconds, banner, logged" test "$took" -lt 4 -a "$(banners)" = 1 -a "$(grep -c 'notice not queued' "$T/run.log")" = 1
teardown

echo "no notifier configured (NOTIFY_CMD empty): banners only, as before"
setup
make_video "$T/downloads/Some Movie 2019.mkv"
run_sorter 0; sleep 0.3
check "banner, nothing asked" test "$(banners)" = 1 -a "$(notices)" = 0
teardown

# --- all copies first, then Plex (2026-12-31: a scan's follow-up analysis read broke the next copy) ---

echo "a second download copied before the first was announced: Plex hears nothing until the settle time after the last copy"
setup
make_video "$T/downloads/First Film 2020.mkv"
A="$T/movies/First Film (2020)/First Film 2020.mkv"
B="$T/movies/Second Film (2021)/Second Film 2021.mkv"
run_sorter 0
later 100; make_video "$T/downloads/Second Film 2021.mkv"; run_sorter 0
check "both copied" test -e "$A" -a -e "$B"
later 100; run_sorter 0
check "200s after the first copy but 100s after the last: nothing asked of Plex" test "$(requests 1)" = 0
later 81; run_sorter 0
check "settle time after the last copy: Plex is asked" test "$(requests 1)" = 1
later 5; run_sorter 0; later 5; run_sorter 0; later 5; run_sorter 0
check "both films end up indexed, one request per folder" \
  test "$(events indexed "$A")" = 1 -a "$(events indexed "$B")" = 1 -a "$(requests 1)" = 2
check "no whole-library scan" no_whole_scan
teardown

echo "while the sorter is in the middle of a copy, a ready file from any queue waits"
setup
F="$T/movies/Ready Film (2026)/Ready.Film.2026.mkv"
queue_ready 1 "$F"
sleep 300 & COPIER=$!
echo "$COPIER" > "$T/state/copying"
run_refresh
check "nothing asked during the copy, file kept" test "$(requests 1)" = 0 -a "$(in_state)" = 1 -a "$status" = 0
check "the log says why" grep -q "copy" "$T/run.log"
kill "$COPIER" 2>/dev/null; wait "$COPIER" 2>/dev/null
rm -f "$T/state/copying"; echo "$NOW" > "$T/state/last_copy_at"
later 100; run_refresh
check "nothing asked 100s after the copy ended" test "$(requests 1)" = 0
later 81; run_refresh
check "asked once the settle time has passed" test "$(requests 1 "$T/movies/Ready Film (2026)")" = 1
teardown

echo "a copy marker left by a sorter that died does not hold the queue for ever"
setup
F="$T/movies/Ready Film (2026)/Ready.Film.2026.mkv"
queue_ready 1 "$F"
sleep 0 & DEAD=$!; wait "$DEAD"
echo "$DEAD" > "$T/state/copying"
run_refresh
check "asked despite the stale marker" test "$(requests 1)" = 1
teardown

echo "a file already asked for is not given up on, or asked for again, while copies hold the queue"
setup
: > "$T/auto_index"
F="$T/movies/Slow Film (2026)/Slow.Film.2026.mkv"
queue_ready 1 "$F"
run_refresh
check "asked once" test "$(requests 1)" = 1
sleep 300 & COPIER=$!
echo "$COPIER" > "$T/state/copying"
later 700; run_refresh
check "15 minutes of copying later: no further request, not given up" \
  test "$(requests 1)" = 1 -a "$(events not_indexed)" = 0 -a "$(in_state)" = 1 -a "$status" = 0
kill "$COPIER" 2>/dev/null; wait "$COPIER" 2>/dev/null
rm -f "$T/state/copying"; echo "$NOW" > "$T/state/last_copy_at"
later 181; run_refresh
check "after the hold: still kept, the wait is not counted against it" test "$(events not_indexed)" = 0 -a "$(in_state)" = 1
later 60; run_refresh
check "the retry comes a minute after the hold ended" test "$(requests 1)" = 2
teardown

echo "the sorter leaves no copy marker behind, and records when its last copy ended"
setup
make_video "$T/downloads/Some Movie 2019.mkv"
run_sorter 0
check "no marker after the run" test ! -e "$T/state/copying"
check "last copy time recorded on the tests' clock" test "$(cat "$T/state/last_copy_at" 2>/dev/null)" = "$NOW"
teardown

# dot_file_cleanup.sh, pointed at the test folder (it takes ORIGIN_DIR and its pid file from the environment)
run_cleanup() {
  ORIGIN_DIR="$T/downloads" DOT_FILE_CLEANUP_PIDFILE="$T/dot_file_cleanup.pid" \
    "$ROOT/dot_file_cleanup.sh" > "$T/run.log" 2>&1
}

echo "dot_file_cleanup: a sorter marker whose download is gone is removed, one whose download is there is kept"
setup
: > "$T/downloads/.Gone Movie 2020"
mkdir -p "$T/downloads/Kept Movie 2021"; : > "$T/downloads/.Kept Movie 2021"
: > "$T/downloads/Kept.Single.File.2022.mkv"; : > "$T/downloads/.Kept.Single.File.2022.mkv"
run_cleanup
check "stale marker removed" test ! -e "$T/downloads/.Gone Movie 2020"
check "marker of a folder kept" test -e "$T/downloads/.Kept Movie 2021"
check "marker of a single file kept" test -e "$T/downloads/.Kept.Single.File.2022.mkv"
teardown

echo "dot_file_cleanup: qBittorrent's part file (.<infohash>.parts) is never removed"
# libtorrent keeps the data of deselected files that share a piece with wanted files in
# .<infohash>.parts in the save path. Deleting it put "Walt Disney Movie Collection 1080p Part 1"
# into the error state on 2026-12-31 and 2027-01-01 (MAC-35).
setup
printf 'part-file-data' > "$T/downloads/.bf0b5a560e5a6a1db560f42574c22b2b7b68ee27.parts"
: > "$T/downloads/.Gone Movie 2020"
run_cleanup
check "part file still there, content unchanged" \
  test "$(cat "$T/downloads/.bf0b5a560e5a6a1db560f42574c22b2b7b68ee27.parts" 2>/dev/null)" = "part-file-data"
check "the stale marker beside it is still removed" test ! -e "$T/downloads/.Gone Movie 2020"
check "the part file is not logged as deleted" sh -c "! grep -q 'parts' '$T/run.log'"
teardown

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
