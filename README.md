# video_sorter

Auto-sorts Movies & TV Shows from qBittorrent's `completed_downloads` folder into the Plex
`TV Shows` and `New Movies` folders, then triggers a Plex library refresh once the copy
shows up cleanly in the folder listing.

TV Shows are sorted into folders by Title and then Season, detected from an `SxxEyy` tag.
Year-based seasons (e.g. `S1952E08`) are supported.

## Scripts

| Script | Status |
|---|---|
| `video_sorter.sh` | **Active.** Run by cron every minute. |
| `dot_file_cleanup.sh` | **Active.** Run by cron every minute; removes stale dot-file markers. |
| `video_sorter.rb`, `dot_file_cleanup.rb` | **Defunct.** Superseded by the `.sh` versions; kept for reference only. |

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
tests/test_video_sorter.sh   # runs the real script against throwaway temp folders
```

## Notes

- Video files are **copied**, not moved, so the torrent can keep seeding.
- A download is left alone until nothing in it has changed for `SETTLE_SECONDS` (default 2 min),
  so a multi-file download that qBittorrent is still moving in is never half-copied.
  "Changed" means ctime, which a move updates even though it keeps the file's old mtime.
- After **every** video in an item is copied, a dot file (`.<name>`) is created next to it in `completed_downloads`;
  that item is never processed again while the dot file exists. If any copy fails, no dot file is
  made and the next run retries the item, skipping files already on the NAS at the same size.
- Plex is **not** refreshed the moment a copy finishes. Each copied file is queued in
  `~/.local/state/video_sorter/refresh_pending_<section>`, and a later run refreshes that library
  once the last copy is `REFRESH_DELAY` old (default 3 min) **and** every queued file's folder lists
  cleanly: no repeated names, and the new file present. Otherwise the refresh waits for the next run
  (it logs "refresh held back"). A failed refresh is retried. Why: on 2026-11-27 and 11-28 a refresh
  fired one second after a copy into `New Movies`. Plex's scan then got a looping SMB listing (the
  first 500 names repeated 16 times) and dropped the movies it couldn't see, because Plex's
  "empty trash automatically" is on. See `automount_nas_shares`' `nas-listing-watch`.
- Other jobs can use the same queue: append one host path per line to
  `refresh_pending_<section>` (`~/Code/arr-stack/bin/arr-import-watch` does this for what
  Radarr and Sonarr import). This script stays the only thing that refreshes Plex. The queue
  file is renamed before it is read, so a line appended at that moment is never lost; if one
  arrives while the queue is being checked, the refresh waits (a copy has just finished) and
  everything stays queued. More libraries can be drained by listing them in `config.local.sh`:
  `EXTRA_REFRESH_SECTIONS=("17|audiobooks|/Volumes/Media/Audiobooks")` (section id, name, top folder).
- Each movie is copied into its own `Title (Year)` folder in New Movies (title = the name up to the
  last year before the first release tag, e.g. `Blade Runner 2049 (2017)`; an existing folder is reused
  whatever its case). That keeps New Movies under 500 entries, the size the macOS SMB listing fault has
  needed. TV episodes still go to `Show/Season NN`.
- Files with the word "sample" in their path, or under 10MB, are skipped as samples.
