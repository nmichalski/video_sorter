#!/bin/bash
# Behavior tests for video_sorter.sh. Run: tests/test_video_sorter.sh
# Each test builds a throwaway completed_downloads + destination tree, runs the
# real script against it, and checks what ended up on disk.

SCRIPT="$(cd "$(dirname "$0")/.." && pwd)/video_sorter.sh"
PASS=0
FAIL=0

setup() {
  T=$(mktemp -d)
  mkdir -p "$T/downloads" "$T/tv" "$T/movies" "$T/bin" "$T/state"
  : > "$T/plex_calls"; : > "$T/looping"; : > "$T/late_copy"; : > "$T/plex_down"; : > "$T/curl_args"; : > "$T/curl_stdin"
  # Stub out macOS banners
  printf '#!/bin/sh\nexit 0\n' > "$T/bin/osascript"
  # Plex: record each refresh URL and every argument; save stdin when given
  # "-K -" (config on stdin); fail while $T/plex_down is non-empty
  cat > "$T/bin/curl" <<EOF
#!/bin/sh
prev=
for a in "\$@"; do
  echo "\$a" >> "$T/curl_args"
  case "\$a" in http*) echo "\$a" >> "$T/plex_calls";; esac
  [ "\$prev" = "-K" ] && [ "\$a" = "-" ] && cat >> "$T/curl_stdin"
  prev="\$a"
done
[ -s "$T/plex_down" ] && exit 7
exit 0
EOF
  # ls -f of a folder named in $T/looping returns the SMB fault: the first
  # names repeated over and over, the rest missing. Everything else is real ls.
  cat > "$T/bin/ls" <<EOF
#!/bin/sh
# While $T/late_copy holds a path, a listing check makes "another job" report that
# copy (one append to the pending file), once.
if [ "\$1" = "-f" ] && [ -s "$T/late_copy" ]; then
  cat "$T/late_copy" >> "$T/state/refresh_pending_1"; : > "$T/late_copy"
fi
if [ "\$1" = "-f" ] && grep -qxF "\$2" "$T/looping"; then
  for r in 1 2 3; do echo .; echo ..; echo "Some Old Movie.mkv"; done
  exit 0
fi
exec /bin/ls "\$@"
EOF
  chmod +x "$T/bin/"*
  echo 'PLEX_TOKEN="test-token"' > "$T/config.sh"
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

run_sorter() {
  # $1 = settle window in seconds, $2 = Plex refresh delay in seconds (default 0)
  PATH="$T/bin:$PATH" \
  ORIGIN_DIR="$T/downloads" TV_DESTINATION="$T/tv" MOVIE_DESTINATION="$T/movies" \
  PIDFILE="$T/sorter.pid" VIDEO_SORTER_CONFIG="$T/config.sh" SETTLE_SECONDS="$1" \
  REFRESH_DELAY="${2:-0}" STATE_DIR="$T/state" \
    "$SCRIPT" >> "$T/run.log" 2>&1
}

refreshes() {  # number of refresh calls for a section
  grep -c "/library/sections/$1/refresh" "$T/plex_calls" | tr -d ' '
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

echo "Plex is not refreshed right after a copy, only on a later run once the delay has passed"
setup
make_video "$T/downloads/New Film 2026.mkv"
run_sorter 0 300
check "copied" test -e "$T/movies/New Film (2026)/New Film 2026.mkv"
check "no Plex refresh within the delay" test "$(refreshes 1)" = 0
run_sorter 0 300
check "still no refresh on the next run inside the delay" test "$(refreshes 1)" = 0
run_sorter 0 0
check "movie library refreshed once the delay has passed" test "$(refreshes 1)" = 1
run_sorter 0 0
check "refreshed only once per copy" test "$(refreshes 1)" = 1
teardown

echo "Plex is not refreshed while the destination folder's listing repeats names"
setup
make_video "$T/downloads/New Film 2026.mkv"
echo "$T/movies" > "$T/looping"
run_sorter 0 0
run_sorter 0 0
check "no refresh while the listing is bad" test "$(refreshes 1)" = 0
: > "$T/looping"
run_sorter 0 0
check "refreshed once the listing is healthy again" test "$(refreshes 1)" = 1
teardown

echo "Plex is not refreshed while the copied file is missing from the folder listing"
setup
make_video "$T/downloads/New Film 2026.mkv"
run_sorter 0 300                       # copy now, refresh later
# the listing loses the new file (it is still there on disk)
cat > "$T/bin/ls" <<EOF
#!/bin/sh
[ "\$1" = "-f" ] && { /bin/ls -f "\$2" | grep -v "New Film 2026.mkv"; exit 0; }
exec /bin/ls "\$@"
EOF
chmod +x "$T/bin/ls"
run_sorter 0 0
check "no refresh while the new file is not listed" test "$(refreshes 1)" = 0
rm "$T/bin/ls"
run_sorter 0 0
check "refreshed once the new file shows up" test "$(refreshes 1)" = 1
teardown

echo "a failed Plex refresh is retried on the next run"
setup
make_video "$T/downloads/New Film 2026.mkv"
echo down > "$T/plex_down"
run_sorter 0 0
check "refresh attempted" test "$(refreshes 1)" = 1
: > "$T/plex_down"
run_sorter 0 0
check "refresh retried after the failure" test "$(refreshes 1)" = 2
run_sorter 0 0
check "not retried again after it succeeded" test "$(refreshes 1)" = 2
teardown

echo "the Plex token is not on curl's command line, where any process could read it"
setup
make_video "$T/downloads/New Film 2026.mkv"
run_sorter 0 0
check "movie library refreshed" test "$(refreshes 1)" = 1
check "token not in any curl argument" bash -c '! grep -qF test-token "$1"' _ "$T/curl_args"
check "token sent to curl on stdin" grep -qF test-token "$T/curl_stdin"
teardown

echo "a TV episode refreshes only the TV library"
setup
make_video "$T/downloads/The Show S03E07 1080p.mkv"
run_sorter 0 0
check "TV library refreshed" test "$(refreshes 3)" = 1
check "movie library not refreshed" test "$(refreshes 1)" = 0
teardown

echo "nothing copied means no Plex refresh"
setup
make_video "$T/downloads/Some Movie 2019.mkv"
mkdir -p "$T/movies/Some Movie (2019)"; cp "$T/downloads/Some Movie 2019.mkv" "$T/movies/Some Movie (2019)/"   # already on the NAS at the same size
run_sorter 0 0
check "no refresh" test "$(refreshes 1)" = 0
teardown

echo "each movie is copied into its own Title (Year) folder"
setup
make_video "$T/downloads/Blade.Runner.2049.2017.1080p.BluRay.x265-LAMA.mkv"
make_video "$T/downloads/The Odyssey (2026) 1080p BRRip AAC ESub  x265.mkv"
make_video "$T/downloads/Napoleon 2023 {edition-Director's Cut} 1080p WEBRip DDP Atmos 5 1 10bit H 265-iVy.mkv"
make_video "$T/downloads/2001.A.Space.Odyssey.1968.720p.mkv"
make_video "$T/downloads/Fantastic Fungi.mp4"
run_sorter 0 300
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
run_sorter 0 300
check "copied into the existing folder" test -e "$T/movies/Shrek the Third (2007)/Shrek The Third 2007 BluRay 10Bit 1080p.mkv"
check "no second folder" test "$(ls "$T/movies" | wc -l | tr -d ' ')" = 1
teardown

echo "Plex is not refreshed while the top-level New Movies listing repeats names"
setup
make_video "$T/downloads/New Film 2026.mkv"
run_sorter 0 300
echo "$T/movies" > "$T/looping"     # the movie's own folder lists fine; the top level loops
run_sorter 0 0
check "no refresh while the top level is bad" test "$(refreshes 1)" = 0
: > "$T/looping"
run_sorter 0 0
check "refreshed once it is healthy" test "$(refreshes 1)" = 1
teardown

echo "a path queued by another job is refreshed like a copy of our own"
setup
mkdir -p "$T/movies/Queued Film (2026)"; make_video "$T/movies/Queued Film (2026)/Queued.Film.2026.mkv"
echo "$T/movies/Queued Film (2026)/Queued.Film.2026.mkv" > "$T/state/refresh_pending_1"
run_sorter 0 300
check "not refreshed inside the delay" test "$(refreshes 1)" = 0
run_sorter 0 0
check "refreshed once the delay has passed" test "$(refreshes 1)" = 1
check "queue emptied" test ! -e "$T/state/refresh_pending_1" -a ! -e "$T/state/refresh_draining_1"
teardown

echo "a copy reported while the queue is being checked holds the refresh back and is not lost"
setup
mkdir -p "$T/movies/First Film (2026)" "$T/movies/Late Film (2026)"
make_video "$T/movies/First Film (2026)/First.Film.2026.mkv"; make_video "$T/movies/Late Film (2026)/Late.Film.2026.mkv"
echo "$T/movies/First Film (2026)/First.Film.2026.mkv" > "$T/state/refresh_pending_1"
echo "$T/movies/Late Film (2026)/Late.Film.2026.mkv" > "$T/late_copy"
run_sorter 0 0
check "no refresh on the run the late copy arrived in" test "$(refreshes 1)" = 0
check "both paths are still queued" test "$(sort -u "$T/state/refresh_pending_1" | wc -l | tr -d ' ')" = 2
check "nothing left in the draining file" test ! -e "$T/state/refresh_draining_1"
run_sorter 0 300
check "the late copy restarts the delay" test "$(refreshes 1)" = 0
run_sorter 0 0
check "refreshed once on a later run" test "$(refreshes 1)" = 1
check "queue emptied afterwards" test ! -e "$T/state/refresh_pending_1" -a ! -e "$T/state/refresh_draining_1"
teardown

echo "a queue left half-drained by a killed run is recovered"
setup
mkdir -p "$T/movies/Crash Film (2026)"; make_video "$T/movies/Crash Film (2026)/Crash.Film.2026.mkv"
echo "$T/movies/Crash Film (2026)/Crash.Film.2026.mkv" > "$T/state/refresh_draining_1"
run_sorter 0 0
check "refreshed from the recovered queue" test "$(refreshes 1)" = 1
check "nothing left behind" test ! -e "$T/state/refresh_pending_1" -a ! -e "$T/state/refresh_draining_1"
teardown

echo "a recovered queue is merged with newer entries, not written over them"
setup
mkdir -p "$T/movies/Old Film (2026)" "$T/movies/New Film (2026)"
make_video "$T/movies/Old Film (2026)/Old.Film.2026.mkv"; make_video "$T/movies/New Film (2026)/New.Film.2026.mkv"
echo "$T/movies/Old Film (2026)/Old.Film.2026.mkv" > "$T/state/refresh_draining_1"
echo "$T/movies/New Film (2026)/New.Film.2026.mkv" > "$T/state/refresh_pending_1"
run_sorter 0 300
check "both paths queued, none refreshed yet" test "$(sort -u "$T/state/refresh_pending_1" | wc -l | tr -d ' ')" = 2 -a "$(refreshes 1)" = 0
teardown

echo "a bad listing or a failed refresh keeps the queue and its age"
setup
mkdir -p "$T/movies/Held Film (2026)"; make_video "$T/movies/Held Film (2026)/Held.Film.2026.mkv"
echo "$T/movies/Held Film (2026)/Held.Film.2026.mkv" > "$T/state/refresh_pending_1"
touch -t 202601010000 "$T/state/refresh_pending_1" "$T/age_ref"
echo "$T/movies" > "$T/looping"
run_sorter 0 60
check "held back while the listing is bad" test "$(refreshes 1)" = 0 -a -s "$T/state/refresh_pending_1" -a ! -e "$T/state/refresh_draining_1"
check "queue keeps its age (retried every run, not every delay)" test "$(stat -f %m "$T/state/refresh_pending_1")" = "$(stat -f %m "$T/age_ref")"
: > "$T/looping"; echo down > "$T/plex_down"
run_sorter 0 60
check "refresh tried and failed: still queued" test "$(refreshes 1)" = 1 -a -s "$T/state/refresh_pending_1" -a ! -e "$T/state/refresh_draining_1"
: > "$T/plex_down"
run_sorter 0 60
check "refreshed on the next run" test "$(refreshes 1)" = 2 -a ! -e "$T/state/refresh_pending_1"
teardown

echo "an extra library from the config is drained too, with its own top folder checked"
setup
mkdir -p "$T/audio/Some Author/Some Book"; make_video "$T/audio/Some Author/Some Book/book.mkv"
echo "EXTRA_REFRESH_SECTIONS=(\"17|audiobooks|$T/audio\")" >> "$T/config.sh"
echo "$T/audio/Some Author/Some Book/book.mkv" > "$T/state/refresh_pending_17"
echo "$T/audio" > "$T/looping"
run_sorter 0 0
check "held back while the extra library's top folder lists badly" test "$(refreshes 17)" = 0
: > "$T/looping"
run_sorter 0 0
check "extra library refreshed" test "$(refreshes 17)" = 1
check "movies and TV not refreshed" test "$(refreshes 1)" = 0 -a "$(refreshes 3)" = 0
teardown

echo
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
