# video_sorter

Auto-sorts Movies & TV Shows from qBittorrent's `completed_downloads` folder into the Plex
`TV Shows` and `New Movies` folders, then has Plex scan just the new file's folder once the
copy has settled and shows up cleanly in the folder listing.

TV Shows are sorted into folders by Title and then Season, detected from an `SxxEyy` tag.
Year-based seasons (e.g. `S1952E08`) are supported.

## Scripts

| Script | Status |
|---|---|
| `video_sorter.sh` | **Active.** Run by cron every minute. |
| `plex_refresh` | **Active.** Tells Plex about new files, one folder at a time. Run by `video_sorter.sh` at the end of each run and by `~/Code/arr-stack/bin/arr-import-watch` every 5 seconds. |
| `config.sh` | Settings shared by the two above; loads `config.local.sh`. |
| `dot_file_cleanup.sh` | **Active.** Run by cron every minute; removes stale dot-file markers. Never removes qBittorrent's part files (`.<infohash>.parts`, see Notes). |
| `video_sorter.rb`, `dot_file_cleanup.rb` | **Defunct.** Superseded by the `.sh` versions; kept for reference only. |

## Notices

Each file copied to the NAS is one routine notice in Slack's private `#nick-media` (`C0D10R0P08J`),
queued through `~/Code/landing_page/bin/notify` (its README, "Slack notices"): no mention of Nick,
one thread per movie folder and one per show a day, keyed by the file's NAS path and size so a
download retried after a failed copy is never announced twice. While the notifier's `media` route
is off (it exits 3), or it fails or takes over 30 seconds, the macOS banner "Copied <file>" is
shown instead, as before. `NOTIFY_CMD=""` (environment or `config.local.sh`) means banners only.
Since 2026-12-30.

## Setup

```sh
cp config.local.sh.example config.local.sh   # then set PLEX_TOKEN (file is gitignored)
```

crontab:
```
*  *  *  *  *  /Users/nick/Code/video_sorter/video_sorter.sh >> /tmp/video_sorter.log 2>&1
*  *  *  *  *  /Users/nick/Code/video_sorter/dot_file_cleanup.sh >> /tmp/dot_file_cleanup.log 2>&1
```

## Tests

```sh
tests/test_video_sorter.sh   # runs the real scripts against throwaway temp folders
```

Plex in the tests is a stub (`tests/stub_plex_curl`, put on the `PATH` as `curl`), and a clock
override (`PLEX_REFRESH_NOW`) stands in for waiting. They show what the scripts do, not how the
real Plex behaves; `plex_refresh --check` below is for that.

## Notes

- Video files are **copied**, not moved, so the torrent can keep seeding.
- A download is left alone until nothing in it has changed for `SETTLE_SECONDS` (default 30 seconds),
  so a multi-file download that qBittorrent is still moving in is never half-copied.
  "Changed" means ctime, which a move updates even though it keeps the file's old mtime.
- After **every** video in an item is copied, a dot file (`.<name>`) is created next to it in `completed_downloads`;
  that item is never processed again while the dot file exists. If any copy fails, no dot file is
  made and the next run retries the item, skipping files already on the NAS at the same size.
- Plex is **not** told the moment a copy finishes. Each copied file is queued in
  `~/.local/state/video_sorter/refresh_pending_<section>`; `plex_refresh` does the rest. Why: on
  2026-11-27 and 11-28 a refresh fired one second after a copy into `New Movies`. Plex's scan then
  got a looping SMB listing (the first 500 names repeated 16 times) and dropped the movies it
  couldn't see, because Plex's "empty trash automatically" is on. See `automount_nas_shares`'
  `nas-listing-watch`.
- **All copies first, then Plex.** While the sorter is copying a file to the NAS, and until
  `REFRESH_SETTLE` seconds after its last copy ended, `plex_refresh` asks Plex for nothing, for any
  queue. Why: a scan makes Plex read the new film from the NAS for minutes afterwards ("Detecting
  Voice Activity" and other analysis), and on 2026-12-31 three copies failed while such a read
  ran beside them (3 of 3; the one clean copy had none): the Mac dropped and reconnected its SMB
  session (Ichabod at 04:22, Dumbo twice) and left files on the NAS that could not be opened until the
  shares were remounted. The sorter marks a running copy with its pid in
  `~/.local/state/video_sorter/copying` and writes the time each copy ends to `last_copy_at`.
  Not covered: a copy that starts while Plex is analysing for any other reason (an earlier,
  already announced batch, or Plex's own schedule). Both Dumbo failures were of that kind, so this
  rule alone would not have prevented them. With `REFRESH_SETTLE=15` (the live setting) the hold
  after the last copy is only 15 seconds.
- Other jobs use the same queue: append one host path per line to `refresh_pending_<section>`
  (`~/Code/arr-stack/bin/arr-import-watch` does this for what Radarr and Sonarr import, and
  `bin/books-file-audiobooks` for section 17). `plex_refresh` stays the only thing that asks Plex
  to scan. More libraries are drained by listing them in `config.local.sh`:
  `EXTRA_REFRESH_SECTIONS=("17|audiobooks|/Volumes/Media/Audiobooks")` (section id, name, top folder).
- Each movie is copied into its own `Title (Year)` folder in New Movies (title = the name up to the
  last year before the first release tag, e.g. `Blade Runner 2049 (2017)`; an existing folder is reused
  whatever its case). That keeps New Movies under 500 entries, the size the macOS SMB listing fault has
  needed. TV episodes still go to `Show/Season NN`.
- Files with the word "sample" in their path, or under 10MB, are skipped as samples.
- `dot_file_cleanup.sh` removes a marker once its download is gone from `completed_downloads`. It skips
  `.*.parts` files: those are libtorrent part files, which hold the parts of deselected files that share a
  piece with wanted ones. Deleting one sends the torrent into qBittorrent's error state
  ("partfile_read ... Bad file descriptor"); that happened on 2026-12-31 and 2027-01-01 (MAC-35).

## plex_refresh

Run with no arguments it makes one pass over the queue and returns in a few seconds. It never
sleeps and never waits for Plex: whatever is not ready or not indexed yet is picked up by the next
pass. The contract with the arr-stack watcher is in `~/Code/arr-stack/README.md`, "Import to Plex
to Seerr".

What a pass does:

1. **Lock.** A call that finds the lock held exits 0 and asks Plex nothing (it has two callers).
2. **Intake.** Each `refresh_pending_<section>` is renamed, merged into `refresh_state.json`
   (written by temp file and rename) and removed. The same path queued twice is one entry. A
   pending or `refresh_draining_<section>` file left by the old script is taken in the same way.
3. **Ready?** A file is ready when its size is not zero and is the size seen on an earlier call at
   least `REFRESH_SETTLE` seconds before (default 180), and its own folder and the library's top
   folder list it with no repeated names ("held back" in the log otherwise).
   **Copies hold everything:** nothing is asked while `copying` names a live process or until
   `REFRESH_SETTLE` seconds after the time in `last_copy_at` ("Plex is asked nothing until ..."
   in the log). A `copying` file whose process is gone holds nothing. Readbacks go on during a
   hold; retries and the 10-minute give-up do not, and a file that had already been asked for
   starts its retry clock again when the hold ends.
4. **Scan.** `refresh?path=<the file's folder>`. One outstanding request per folder, none while
   Plex reports that library scanning, one request per library per pass. **There is no
   whole-library request anywhere in the code.** A file sitting directly in a library's top
   folder, or outside the folders Plex has for that library, is not asked for (asking would scan
   everything): it is logged, gets a `not_requested` event and is left to Plex's own scan.
5. **Readback.** A lookup by file path. Only an item whose file is the queued path counts, so an
   upgrade is not "done" from the old file.
6. **Retries.** Asked again 1, 3 and 7 minutes after the first request. At 10 minutes it logs
   `NOT INDEXED`, drops the file and exits 1 for that pass. A file that could not even be asked
   for within a day (never ready, never listed) is dropped the same way.
7. **Plex down.** Files stay, the pass exits 1, and the time Plex was away is not counted.

Each curl call is capped at 5 seconds and a pass starts no new Plex call after about 12 seconds.
State is saved after every step, so a pass that is killed resumes on the next call. The token is
read from the config through a pipe and given to curl on stdin; it is never an argument or a log
line. `video_sorter.sh` exits with `plex_refresh`'s exit code, so a failed pass shows on the
status page for that minute.

Files in `~/.local/state/video_sorter/`:

| File | What |
|---|---|
| `refresh_pending_<section>` | the queue: one host path per line, appended by anyone |
| `refresh_state.json` | files under way: sizes seen, when listed, when asked |
| `refresh_events.tsv` | `<UTC time><TAB><event><TAB><section><TAB><path as queued>`; events `listed`, `refresh_requested` (one per request, so retries show), `indexed`, `not_indexed`, `not_requested` |
| `copying` | pid of the `video_sorter.sh` run that is copying a file to the NAS right now |
| `last_copy_at` | epoch second the sorter's last copy ended (copied or failed) |
| `gates.jsonl` | results of `plex_refresh --check` |

### Settings

In `config.local.sh` (see `config.local.sh.example`):

- `REFRESH_SETTLE` — seconds a file's size must stay the same before Plex is asked, and seconds
  after the sorter's last copy before Plex is asked for anything. Default 180.
  `REFRESH_SETTLE=15` is what brings import-to-Plex under a minute; set it only after gate 1 below
  has passed. `REFRESH_DELAY` is gone and is ignored if still set.
- `SETTLE_SECONDS` — the download cooldown: seconds nothing in a `completed_downloads` item may
  have changed before `video_sorter.sh` picks it up. Default 30, in `config.sh`. The value used
  is, highest first: a `SETTLE_SECONDS=` line in `config.local.sh`, `SETTLE_SECONDS` in the
  environment of the run (the crontab, say), the default in `config.sh`. `config.sh` is read on
  every run, so a change needs no restart. An item that changed 29 seconds ago is skipped; at
  exactly 30 it is picked up.

  This is not a 30-second end-to-end figure. Cron runs the sorter once a minute, so pickup
  starts about 30 to 90 seconds after the last change; the copy itself and the wait in
  `plex_refresh` (`REFRESH_SETTLE`) come after that.

  The cost of a short cooldown: the only guards against an unfinished download are the
  `completed_downloads` path, the video extensions and this quiet time. If qBittorrent pauses
  30 seconds or more between moving the files of one download in, the folder can be copied and
  marked early, and the files that arrive later are not copied until its dot file is removed.

### Checking the live Plex: `plex_refresh --check`

Run by hand; nothing else runs it. It reads the token itself, prints only PASS, FAIL or
"no sample" with counts and UTC times, appends the same rows to
`~/.local/state/video_sorter/gates.jsonl`, and touches neither the queue nor the events file.

```sh
VIDEO_SORTER_CONFIG=~/Code/video_sorter/config.local.sh ./plex_refresh --check
```

- **Gate 1** picks the first movie folder in which nothing has changed for a day, reads the
  library's item count, sends one `refresh?path=` for that folder, waits for the scan to end and
  reads the count again. Then it reads `~/Library/Logs/Plex Media Server/Plex Media Server*.log`
  for the request and for scan lines since it. PASS needs the same count **and** the log showing
  the request arriving with that folder and no folder of that library outside it scanned. An
  unchanged count with nothing recognisable in the log is "count unchanged, log not confirmed",
  which is not a pass. A whole-library scan that something else asked for during the check is
  "no sample": run it again.
- **Gate 2** looks up one film file and one episode file, each more than a day old, by path: the
  same lookup the readback uses. If it fails, nothing would ever count as indexed.

It exits 0 only when both pass. Plex's log had never recorded a one-folder scan on this server
when the log reading was written (every earlier refresh was whole-library), so the line shapes it
expects for one are an inference from the whole-library lines; anything else lands on
"not confirmed" rather than on a pass.

### Rollback

`REFRESH_SETTLE=180` in `config.local.sh` restores the long wait without touching code. A full
rollback is reverting the merge; the queue format (`refresh_pending_<section>`) is unchanged, but
files held in `refresh_state.json` at that moment are not re-queued and would need Plex's own scan.

The download cooldown was 120 seconds up to revision `7ac1b50`. To go back, first check that
`config.sh` still reads `: "${SETTLE_SECONDS:=30}"` (if it does not, something else has changed
it since; stop and look). Then either add `SETTLE_SECONDS=120` to `config.local.sh`, which needs
no code change and takes effect on the next cron run, or revert the commit that changed that
line. `REFRESH_SETTLE` is a separate setting and is not part of this.
