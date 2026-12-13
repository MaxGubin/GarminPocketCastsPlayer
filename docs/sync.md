# Podcast Sync: how the watch sync works

As of 2026-12-11. Line links point at the code as of that date; after later changes they can be a few lines off.

## Overview

A sync makes the watch hold the first *N* unplayed episodes of the Pocket Casts Up Next queue, at the chosen speed, after first sending the watch's listening progress back to Pocket Casts. It runs as one chain of web requests, each step started from the previous step's callback, in the `SyncJob` class ([PodcastSyncDelegate.mc](../source/PodcastSyncDelegate.mc#L77)).

The steps, in order:

1. Log in to Pocket Casts if there is no token.
2. Upload the progress queued on the watch since the last sync.
3. Read Up Next and each episode's play state; pick the episodes to keep.
4. Delete files no longer needed; mark files made with other settings for download again.
5. Download the missing episodes, converted by the speed server or as originals.
6. Report the result and end the sync.

```mermaid
sequenceDiagram
    participant W as Watch app
    participant S as Speed server
    participant P as Pocket Casts
    participant H as Podcast host
    Note over W,H: 1 Login
    W->>P: POST /user/login (only without a token)
    Note over W,H: 2 Upload progress
    W->>P: POST /sync/update_episode, one per queued entry
    W->>S: POST /up_next/remove, episodes finished on the watch
    S->>P: POST /up_next/remove
    Note over W,H: 3 Read Up Next
    W->>S: GET /up_next, pages of 25
    S->>P: POST /up_next/list
    W->>P: POST /user/episode, one per candidate
    Note over W,H: 4 Reconcile
    Note over W: delete and mark files
    Note over W,H: 5 Download
    W->>S: GET /prepare until ready
    S->>H: original into ffmpeg, then to storage
    W->>S: GET /audio, 302 to storage
    W-->>H: original if the server fails
    Note over W,H: 6 Complete
    Note over W: notifySyncComplete
```

The dashed arrow is the fallback when the speed server fails. Requests from the watch go through the phone unless the watch is on Wi-Fi.

| Part | Where | Role in a sync |
| --- | --- | --- |
| Watch app (sync mode) | [`source/PodcastSyncDelegate.mc`](../source/PodcastSyncDelegate.mc) | Runs the steps above |
| Watch app storage | [`source/EpisodeStore.mc`](../source/EpisodeStore.mc) | Episode list, queued progress, token, last result |
| Watch app (playback mode) | [`PodcastContentDelegate.mc`](../source/PodcastContentDelegate.mc), [`PodcastContentIterator.mc`](../source/PodcastContentIterator.mc) | Gives the player episodes and positions; records progress |
| API wrapper | [`source/PocketCastsApi.mc`](../source/PocketCastsApi.mc) | Every web request the sync makes |
| Phone (Garmin Connect) | — | Relays the watch's requests when it isn't on Wi-Fi; resends a request after about 37 s without an answer |
| Pocket Casts API | `api.pocketcasts.com` (unofficial) | Login, Up Next, episode state, progress upload |
| Speed server | [`server/main.py`](../server/main.py) on Cloud Run | Up Next in pages; speeds up and converts episodes |

## Starting and stopping a sync

Every sync enters through `onStartSync`, and at most one `SyncJob` is active: a new sync cancels the one before it. The watch firmware starts the app in sync mode for all three triggers:

| Trigger | How it reaches `onStartSync` |
| --- | --- |
| Music → Podcast Sync → Sync, or START on the sync screen | Firmware calls [`getSyncDelegate`](../source/PodcastSyncApp.mc#L33); [`SyncConfigDelegate.onSelect`](../source/ConfigViews.mc#L64) calls `startManualSync` |
| "Sync now" in the app's Podcasts menu [`startManualSync`](../source/PodcastSyncDelegate.mc#L14) calls `Media.startSync()`, which exits playback mode and relaunches the app in sync mode |
| Watch on the charger | Firmware starts the sync itself |

- [`isSyncNeeded`](../source/PodcastSyncDelegate.mc#L56) always answers true. There is no cheap way to know whether Up Next changed, and false would make the watch skip even a manual sync.
- [`onStartSync`](../source/PodcastSyncDelegate.mc#L33) stops the player (`Media.stopPlayback()`) and clears the "playing" flag, so that after the sync opening the app shows the menu rather than the player's leftover state. The SDK only stops playback the app started, so in sync mode the stop may do nothing. It then cancels a leftover job, calls `Communications.cancelAllRequests()` so its download stops, then starts a new `SyncJob`.
- The running job lives in the global `gSyncJob`, not in the delegate, because the firmware can call `onStopSync` on a different delegate instance than `onStartSync`.
- [`onStopSync`](../source/PodcastSyncDelegate.mc#L61) (the user cancels) cancels the job and all requests, marks the player state out of date and reports "Sync cancelled".
- [`SyncJob.cancel`](../source/PodcastSyncDelegate.mc#L132) only sets `_cancelled` and stops the retry timer. Every callback, including download progress, returns at once when `_cancelled` is set, so a cancelled job never writes to storage again.

The app uses the older `Media.SyncDelegate` API, deprecated in favour of `Communications.SyncDelegate`. With the newer API, charger syncs showed no progress and stayed "syncing" after completion.

## Steps 1–2: login and progress upload

The sync uploads the watch's queued progress before it reads anything, so that the state it reads back already includes the watch's listening.

### Login

- [`ensureLogin`](../source/PodcastSyncDelegate.mc#L142) reuses the stored token. Without one it posts the email and password from the app settings to `/user/login` with `scope: webplayer` ([`login`](../source/PocketCastsApi.mc#L17)) and stores the returned token. Empty settings end the sync with a message.
- [`handleUnauthorized`](../source/PodcastSyncDelegate.mc#L183): a 401 on any later step clears the token, logs in again and retries that step, once per sync.
- Changing the settings in Garmin Connect clears the token ([`onSettingsChanged`](../source/PodcastSyncApp.mc#L50)), so the next sync logs in with the new credentials.

### The progress queue

Playback events fill a queue in storage (`pending`): one entry per episode, `{podcast, position, status}`, the latest event winning. [`recordProgress`](../source/EpisodeStore.mc#L210) writes it and [`queueProgress`](../source/EpisodeStore.mc#L246) applies two rules:

- A queued "played" (status 3) is never turned back into "in progress" (status 2) before it is sent.
- An episode already finished on the watch ignores later events, so a stop after the end, or the player resuming it from 0 after a sync, can't mark it unplayed again.

Positions in the queue are in the episode's timeline, as Pocket Casts uses them, not the converted file's (see [Playback](#playback-positions-in-and-out)).

### Upload

1. [`pushProgress`](../source/PodcastSyncDelegate.mc#L195) takes the list of queued episodes.
2. [`pushNext`](../source/PodcastSyncDelegate.mc#L202) posts each one to `/sync/update_episode` as `{uuid, podcast, position, status}` ([`updateEpisode`](../source/PocketCastsApi.mc#L82)), one at a time.
3. [`onPushed`](../source/PodcastSyncDelegate.mc#L219): on 200 the entry is removed, but only if it is still exactly what was sent ([`removePending`](../source/EpisodeStore.mc#L259)); an event that arrived meanwhile stays queued. Any other result leaves the entry for the next sync, and the upload moves on.
4. For a "played" entry, the watch then removes the episode from Up Next ([`removeFromUpNext`](../source/PodcastSyncDelegate.mc#L238)), because Pocket Casts keeps a played episode in Up Next. The entry stays queued until the removal succeeds too. With a speed server it goes through the server's `POST /up_next/remove`; without one, or if the server fails, it posts to Pocket Casts' `/up_next/remove` directly. Pocket Casts answers that with the whole queue, often too large for the watch, so -402 and -403 count as success there ([`onRemoved`](../source/PodcastSyncDelegate.mc#L243)).
5. After the last entry the sync reads Up Next, whether or not every upload succeeded.

The request carries no timestamp, so Pocket Casts most likely keeps whichever update arrives last. A position from the watch uploaded after a newer one from the phone overwrites it.

## Step 3: Up Next and choosing episodes

The sync walks Up Next in queue order and keeps the first *N* episodes that are not played, where *N* is the "episodeCount" setting (default 5). Up Next itself carries no play state, so each candidate costs one more request.

### Reading the queue

[`fetchUpNext`](../source/PodcastSyncDelegate.mc#L269) uses one of two sources:

| Source | When | Request | Size |
| --- | --- | --- | --- |
| Speed server | Service URL (https) and API key are set | `GET /up_next?offset&limit=25` with the token in `X-Pocket-Casts-Token` ([`upNextPage`](../source/PocketCastsApi.mc#L35)) | 25 episodes per page, about 10 KB |
| Pocket Casts directly | No server, or the server failed | `POST /up_next/list {}` ([`upNext`](../source/PocketCastsApi.mc#L28)) | The whole queue at once |

The whole queue can exceed what the watch accepts (error -402), which is why the server pages it. [`onUpNext`](../source/PodcastSyncDelegate.mc#L279) handles the answer:

- A server error switches to Pocket Casts directly and starts over at offset 0.
- A direct answer too large for the watch (-402, -403) ends the sync with "Up Next is too long for the watch"; other errors end it with the reason.
- A response in an unknown format ends the sync. It is never read as an empty queue, because that would delete every episode on the watch.
- On the first page it reads the settings once for the whole sync: episode count, play speed (50–300 %, default 100) and bitrate (32–128 kbps, default 64), and keeps the stored episode list as `_old`.

### Picking the episodes

[`fetchDetailNext`](../source/PodcastSyncDelegate.mc#L339) asks `/user/episode` for each candidate in turn ([`episode`](../source/PocketCastsApi.mc#L77)), about 1 KB each. It requests the next page when a page runs out before *N* episodes are found, skips an episode already picked (the queue moved between two pages), and stops at *N* episodes or the end of the queue.

[`onDetail`](../source/PodcastSyncDelegate.mc#L363) decides each candidate:

1. Played on the watch but not uploaded yet (a queued status 3) → skipped.
2. Played in Pocket Casts (`playingStatus` 3) → skipped.
3. Otherwise kept. An episode already on the watch keeps its stored entry and file; a new one starts with no file.

For a kept episode, the position comes from the queued watch update if one is still waiting, otherwise from Pocket Casts' `playedUpTo`. The file type and podcast name come from the details. If the details request fails, the episode is still kept, with what the watch already knew.

The sync reports progress from 5 % to 10 % during this step.

## Step 4: reconcile

[`reconcile`](../source/PodcastSyncDelegate.mc#L414) turns the picked episodes into the new stored list, frees space, and works out what to download.

1. **Delete.** Every stored episode that was not picked (played, removed from Up Next, or now beyond the first *N*) has its file deleted with `Media.deleteCachedItem`, including a leftover `oldRef` from an interrupted re-download. If the deleted file was the episode to continue with (`nowRef`), that is cleared ([`replaceNowRef`](../source/EpisodeStore.mc#L91)).
2. **Mark for re-download.** A kept episode whose file was made with another speed or bitrate ([`needsNewFile`](../source/PodcastSyncDelegate.mc#L558)) moves its file to `oldRef` and gets no file. The old file stays playable until the new one arrives. An original downloaded as a fallback counts as 1.0x, so while a speed server is set it is tried again at every sync. Without a speed server, files are never replaced.
3. **Save.** The picked list is stored as the new episode list ([`setEpisodes`](../source/EpisodeStore.mc#L158)). From here the menus and the player see it.
4. **Download list.** Every picked episode without a file goes on the download list, in queue order.

Each stored episode is a dictionary:

| Key | Meaning |
| --- | --- |
| `uuid`, `podcast` | Pocket Casts episode and podcast ids |
| `title`, `podcastTitle`, `url`, `type` | From Up Next and the episode details |
| `ref` | Id of the downloaded file in the watch's media cache, or null |
| `oldRef` | Previous file, kept while a replacement downloads |
| `pos` | Resume position in seconds, episode timeline |
| `done` | Finished on the watch |
| `speed`, `kbps` | Speed (100 = 1.0x) and bitrate the file was made with; null `kbps` = original |

## Step 5: downloads

Episodes download one at a time, in queue order. With a speed server set, the watch first has the server convert the episode (`/prepare`), then downloads the converted file from the server's cache (`/audio`); if the server fails, it downloads the original from the podcast host.

### Order of calls

1. [`downloadNext`](../source/PodcastSyncDelegate.mc#L453) takes the next episode, or finishes the sync when none is left. Each episode tries the speed server again, even after an earlier one fell back.
2. [`startDownload`](../source/PodcastSyncDelegate.mc#L471) picks the path: `/prepare` first, `/audio` directly (a server without `/prepare`), or the original.
3. [`prepare`](../source/PodcastSyncDelegate.mc#L497) sends `GET /prepare` with the episode URL, speed, bitrate and the URL of the following episode as `next` ([`nextUrl`](../source/PodcastSyncDelegate.mc#L466)), so the server converts that one in the background meanwhile.
4. [`onPrepared`](../source/PodcastSyncDelegate.mc#L504) acts on the answer (table below).
5. [`downloadConverted`](../source/PodcastSyncDelegate.mc#L491) downloads `GET /audio` as MP3 ([`PocketCastsApi.downloadConverted`](../source/PocketCastsApi.mc#L154)). The server answers with a redirect to a signed Cloud Storage URL, which gives the watch a file size for its progress bar.
6. [`onDownloaded`](../source/PodcastSyncDelegate.mc#L573) stores the result and moves to the next episode.

```mermaid
flowchart LR
    next[Next episode] --> prep[GET /prepare]
    prep --> ready{Ready?}
    ready -- "no: the server already waited 20 s, ask again" --> prep
    ready -- yes --> audio[GET /audio] --> save[Save the file]
    prep -- "network error, other 5xx" --> wait[Wait 5 s]
    wait -- "up to 3 times" --> prep
    ready -- "502, or 60 asks" --> orig[Original from host]
    orig -- "saved at 1.0x" --> save
```

A 404 or repeated errors skip the loop and download `/audio` directly; the table below lists every answer.

### Answers to /prepare

| Answer | What the watch does |
| --- | --- |
| `200 {"ready": true}` | Downloads `/audio` (a cache hit), without `next` |
| `200 {"ready": false}` | Asks again at once; the server already waited up to 20 s. At most 60 asks per episode (`MAX_PREPARE_POLLS`), then falls back with error 504, shown as "Conversion too slow" |
| `502` | The conversion failed: falls back to the original |
| Network error or other 5xx | Waits 5 s and asks again, at most 3 times in a row (`MAX_PREPARE_ERRORS`, `PREPARE_RETRY_MS`). Covers Cloud Run refusing a request while its only instance converts |
| `404`, other 4xx, or errors after 3 retries | Downloads `/audio` directly, waiting for the conversion as before. After a 404, the rest of the sync skips `/prepare` |
| Request cancelled by the watch | Ends the sync: "Sync was interrupted. Try again" |

The phone resends a request after about 37 s without an answer, and converting a long episode can take more than a minute. `/prepare` answers within 20 s so that no request outlives the phone's timeout.

### Results of a download

- **Success:** the file's id is stored as `ref`, with the speed and bitrate it was made at (100 and none for an original). A replaced file (`oldRef`) is deleted, and the episode to continue with moves to the new file.
- **Speed server failed** ([`serviceFailed`](../source/PodcastSyncDelegate.mc#L541)): the error is kept for the menu ("Speed server failed"). If an older file exists it is kept ([`restoreOld`](../source/PodcastSyncDelegate.mc#L607)); otherwise the original is downloaded, with MP3 or M4A chosen from the episode's file type ([`encodingFor`](../source/PodcastSyncDelegate.mc#L615)).
- **Original failed:** the older file is restored if there is one, and the episode counts as failed.
- **Cancelled by the watch:** the older file is restored and the sync ends.

### Progress bar

[`onDownloadProgress`](../source/PodcastSyncDelegate.mc#L565) maps the downloads onto 10–100 %: each episode takes an equal share, filled by bytes received over the file size. The bar holds still while `/prepare` waits, stays at the episode's start until the size is known, and drops back when an episode falls back to its original and starts again.

## Step 6: completion and errors

Every sync ends in exactly one call to [`complete`](../source/PodcastSyncDelegate.mc#L680), which marks the player's state out of date and calls `Media.notifySyncComplete` with null (success) or an error message. Without that call the watch would keep showing "syncing".

- [`finish`](../source/PodcastSyncDelegate.mc#L635) runs after the last download. It stores the result (`lastResult`): episodes downloaded, failed, on the watch and picked, the speed server error if any, and the time. If any download failed, the message is "Downloaded X of Y episodes, Z failed".
- [`fail`](../source/PodcastSyncDelegate.mc#L661) ends the sync early, stores the message as `lastError` and leaves `lastResult` from the last completed sync.

| Ends the sync early | Message |
| --- | --- |
| No email or password in the settings | Enter your Pocket Casts email and password… |
| Login rejected or unreachable | Pocket Casts login failed… / Can't reach Pocket Casts… |
| Up Next too large for the watch | Up Next is too long for the watch… |
| Up Next request failed | Couldn't load Up Next (HTTP n) / Can't reach Pocket Casts… |
| Up Next in an unknown format | Unexpected Up Next response from Pocket Casts |
| A request cancelled by the watch | Sync was interrupted. Try again |

A failed upload or episode details request does not end the sync; a failed download ends only that episode.

The result appears in two places. The sync screen ([`SyncConfigView`](../source/ConfigViews.mc#L32)) shows the last error, or the episode count and last result. The Podcasts menu ([`PlayerMenu.fill`](../source/ConfigViews.mc#L101)) shows "Last sync failed", "Speed server failed" with the reason ([`serviceErrorText`](../source/ConfigViews.mc#L217)), and when the last sync finished ([`syncTimeText`](../source/ConfigViews.mc#L135)).

The player's out-of-date mark is used on the playback side, described next.

## Playback: positions in and out

The built-in player plays the files; the app only tells it what to play and from where, and records where playback stopped. Those records are the progress queue that step 2 uploads.

### Two timelines

Stored positions are in the episode's timeline, as Pocket Casts uses them; the player works in the file's timeline. For a file converted at 1.75x, 35:00 into the episode is 20:00 into the file.

- [`toFileTime`](../source/EpisodeStore.mc#L189): episode seconds × 100 / speed.
- [`toEpisodeTime`](../source/EpisodeStore.mc#L194): file seconds × speed / 100.

The file's speed is stored with it, so an original downloaded as a fallback (speed 100) converts correctly too.

### Giving the player an episode

- Opening the app: [`getPlaybackConfigurationView`](../source/PodcastSyncApp.mc#L41) goes straight to the player if an episode is playing, otherwise shows the Podcasts menu. Play, or a pick in Episodes, calls `Media.startPlayback` with the episode's file (for Play, the episode to continue with: [`getResumeRef`](../source/EpisodeStore.mc#L106)), which reaches [`getContentDelegate`](../source/PodcastSyncApp.mc#L26).
- The iterator ([`initialize`](../source/PodcastContentIterator.mc#L16)) starts at the picked episode, else the one played last (`nowRef`), else the first.
- Every request from the player (`get`, `next`, `previous`, `peekNext`, `peekPrevious`) first re-reads the stored list and finds the current episode by uuid ([`refresh`](../source/PodcastContentIterator.mc#L41)). A sync can delete or replace files while the player holds the iterator; if the current episode is gone, the iterator continues with the one that followed it.
- [`contentAt`](../source/PodcastContentIterator.mc#L139) answers with `Media.ActiveContent(file, metadata, start position)`. The start position is [`getPosition`](../source/EpisodeStore.mc#L199): the stored position in file time, 0 if none. [`metadataFor`](../source/PodcastContentIterator.mc#L158) fills an empty title or artist from the stored title and podcast name.

### Recording what was played

[`onSong`](../source/PodcastContentDelegate.mc#L26) receives the player's events with the position in file time:

| Event | Effect |
| --- | --- |
| Start, resume | Remembers the episode as playing (`nowRef`, `playing`) |
| Pause, stop | Not playing; position saved and queued as in progress |
| Skip next, skip previous, playback notify | Position saved and queued as in progress |
| Complete | Not playing; episode marked done and queued as played |

[`recordProgress`](../source/EpisodeStore.mc#L210) finds the episode by its file id. An event for a file a sync already replaced matches nothing: its progress is not saved, and the log says so. A done episode drops out of the playable list at once and out of the stored list at the next sync.

### Resuming after a sync

After a sync, the player restarts its current episode from 0 without asking the app, so it never sees the stored position, and the app has no call to seek. [`restartIfReset`](../source/PodcastContentDelegate.mc#L56) works around this:

1. Every sync end marks the player's state out of date (`playerStale`).
2. When the player asks the app for an episode (`get`), it gets the stored position and the mark is cleared.
3. On the first start or resume while the mark is still set, if the episode is not done, its stored position is past 30 s and the player is more than 30 s behind it, the app clears the mark and calls `Media.startPlayback` for that episode, the same path as picking it in Episodes. The mark is cleared first, so this runs at most once per sync.

## Speed server

The speed server is a Flask app on Cloud Run (`podcast-speed`, us-central1) that pages Up Next for the watch and converts episodes to the chosen speed. Every request needs the API key from the app settings, in `X-Api-Key` or as `key` ([`check_key`](../server/main.py#L134)).

| Endpoint | Parameters | Answers |
| --- | --- | --- |
| [`GET /up_next`](../server/main.py#L324) | `offset`, `limit` (25, at most 50); header `X-Pocket-Casts-Token` | 200 `{total, order, episodes}`; 401 token rejected; 403 wrong key; 502 Pocket Casts failed or answered in an unknown format |
| [`GET /prepare`](../server/main.py#L301) | `url`, `speed` (0.5–3.0), `kbps` (32–128, default 64), `next` | 200 `{ready}` within 20 s; 400; 401; 502 conversion failed |
| [`GET /audio`](../server/main.py#L289) | Same as `/prepare` | 302 to a signed Cloud Storage URL, valid 1 hour; 400; 401; 502 |
| [`POST /up_next/remove`](../server/main.py#L377) | JSON `{"uuids": [...]}` (1–50); header `X-Pocket-Casts-Token` | 200 `{removed}`; 400; 401 token rejected; 403 wrong key; 502 |

### /up_next

It posts the token to Pocket Casts' `/up_next/list`, without following redirects so the token goes to no other host, and returns one page with only title, URL and podcast per episode. The token is never logged or stored. Like the watch, it refuses to read an unknown format as an empty queue.

### Conversion

[`convert`](../server/main.py#L165) streams the original straight into ffmpeg: first audio stream only, tags kept (the watch reads the title), mono at 22.05 kHz below 96 kbps (44.1 kHz above), `atempo` for the speed with pitch kept, LAME MP3 at quality 7. An hour-long episode takes about 30 s; ffmpeg is stopped after 840 s.

- **One conversion per file.** [`start_conversion`](../server/main.py#L220) runs each conversion in a background thread, keyed by a hash of URL, speed and bitrate ([`cache_name`](../server/main.py#L193)). A request for a file already converting waits for that thread instead of starting another. This works within one instance, hence `--max-instances 1`.
- **Waiting.** `/prepare` waits up to 20 s and answers `ready: false` if the file isn't done; `/audio` waits for the whole conversion ([`ensure_converted`](../server/main.py#L264)). The conversion keeps running after the request that started it is gone.
- **Next episode.** `next` is converted ahead in the background ([`convert_next`](../server/main.py#L275)), so the following `/prepare` is usually ready at once. `--no-cpu-throttling` keeps CPU available for it between requests.
- **Failures.** A failed conversion is remembered for 5 minutes ([`recently_failed`](../server/main.py#L255)): `/prepare` answers 502 at once instead of converting again on every poll.
- **Cache.** Converted files go to the Cloud Storage bucket `CACHE_BUCKET` and are deleted after 7 days by the bucket's lifecycle rule. Without a bucket (local runs) they go to `CACHE_DIR` and are returned directly.

## Known limitations and open questions

### Limitations

- **Last upload wins.** Progress updates carry no timestamp. Listening on the watch, then on the phone, then syncing the watch moves the phone's position back to the watch's.
- **Progress for replaced files is lost.** Events for a file that a sync replaced match no episode and are dropped (logged as `no episode for ref`).
- **The sync overwrites playback during the sync.** Progress and "done" recorded while a sync runs are queued for upload, but the stored list is rewritten from the sync's own copy (`setEpisodes(_targets)`), so the watch shows the older state until the next sync.
- **Only episodes finished on the watch leave Up Next.** Marking an episode played through `/sync/update_episode` leaves it in Up Next (tested 2026-12-11), so the watch removes the ones it finished. An episode marked played elsewhere and left in Up Next is skipped by the watch, not removed.
- **One server instance.** With more than one Cloud Run instance, the same episode can be converted twice; the result is still correct.
- **Unofficial API.** The Pocket Casts endpoints are the ones its web player uses and can change without notice. [`scripts/pc_api_check.sh`](../scripts/pc_api_check.sh) checks the fields the app relies on.

### Open questions

- [ ] Does `Media.startPlayback` from inside `onSong` restart playback at the stored position? Check the log after a sync for `player restarted at … starting playback again` followed by `[iter] get … start at … s`.
- [ ] Does the watch report a non-200 `/prepare` answer as its HTTP code, or as a negative code because the body isn't JSON? The second costs up to 15 s of retries against a server without `/prepare`.
- [x] Does Pocket Casts accept `/sync/update_episode` with numeric `position` and `status`? Yes (2026-12-11): status 3 marks the episode played, status 2 sets it in progress, and neither changes Up Next. [`scripts/pc_queue_experiment.sh`](../scripts/pc_queue_experiment.sh) repeats the test on the last Up Next episode and restores it.

The app logs every step with a UTC timestamp (`[sync]`, `[play]`, `[iter]`) to `GARMIN/Apps/LOGS/<app file>.TXT` when that file exists; see "Debug log" in the [README](../README.md).
