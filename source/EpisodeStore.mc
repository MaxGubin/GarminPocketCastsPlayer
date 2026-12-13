import Toybox.Application;
import Toybox.Lang;

// Persistent state kept in Application.Storage.
//
// "episodes": Array of Dictionary, in Up Next order:
//     "uuid"    episode uuid (Pocket Casts)
//     "podcast" podcast uuid
//     "title"   episode title
//     "podcastTitle" podcast name (from /user/episode; may be missing)
//     "url"     audio URL
//     "ref"     media cache ContentRef id once downloaded, else null
//     "pos"     resume position in seconds
//     "done"    true once played to the end on the watch
//     "speed"   speed of the downloaded file in percent (100 = original
//               timing, 150 = converted to 1.5x by the speed service)
//     "kbps"    bitrate requested from the speed service, null for originals
//
// "pos" is always in the episode's real timeline, as Pocket Casts uses it.
// The player works in the file's timeline; at 150 %, 20:00 in the file is
// 30:00 in the episode. toFileTime / toEpisodeTime convert between them.
// "pending": Dictionary uuid -> {"podcast", "position", "status"} of progress
//            updates not yet sent to Pocket Casts (sent on next sync).
module EpisodeStore {

    const KEY_TOKEN = "token";
    const KEY_EPISODES = "episodes";
    const KEY_PENDING = "pending";
    const KEY_ERROR = "lastError";
    const KEY_RESULT = "lastResult";
    const KEY_NOW = "nowRef";
    const KEY_PLAYING = "playing";
    const KEY_PLAYER_STALE = "playerStale";

    // Pocket Casts playing status values
    const STATUS_IN_PROGRESS = 2;
    const STATUS_PLAYED = 3;

    function getToken() {
        return Application.Storage.getValue(KEY_TOKEN);
    }

    function setToken(token) {
        Application.Storage.setValue(KEY_TOKEN, token);
    }

    function clearToken() {
        Application.Storage.deleteValue(KEY_TOKEN);
    }

    // Message from the last sync if it failed, else null. Shown on the
    // sync and no-episodes screens.
    function getLastError() {
        return Application.Storage.getValue(KEY_ERROR);
    }

    function setLastError(message) {
        if (message == null) {
            Application.Storage.deleteValue(KEY_ERROR);
        } else {
            Application.Storage.setValue(KEY_ERROR, message);
        }
    }

    // Outcome of the last completed sync, shown on the sync screen:
    // {"downloaded" => new this sync, "failed" => failed downloads,
    //  "onWatch" => episodes on the watch, "queued" => episodes targeted,
    //  "serviceError" => speed server error code if it failed, else null,
    //  "time" => when it finished, seconds since the epoch; missing in
    //  results saved by older versions}.
    function getLastResult() {
        return Application.Storage.getValue(KEY_RESULT);
    }

    function setLastResult(result) {
        Application.Storage.setValue(KEY_RESULT, result);
    }

    // Episode the player last started, and whether it is playing right now.
    // There is no API to ask the player, so this is tracked from onSong events.
    function setNowPlaying(refId, playing) {
        if (refId != null) {
            Application.Storage.setValue(KEY_NOW, refId);
        }
        Application.Storage.setValue(KEY_PLAYING, playing);
    }

    // A sync replaced the file of an episode (oldRef -> newRef, or null if
    // it was deleted). Keeps the episode to continue with pointing at a file
    // that exists, so the player starts there and not at the first episode.
    function replaceNowRef(oldRef, newRef) {
        var now = getNowRef();
        if (now == null || oldRef == null || !now.equals(oldRef)) {
            return;
        }
        if (newRef != null) {
            Application.Storage.setValue(KEY_NOW, newRef);
        } else {
            Application.Storage.deleteValue(KEY_NOW);
            Application.Storage.setValue(KEY_PLAYING, false);
        }
    }

    // File of the episode to continue with, if it is still playable, else
    // null (the player then starts at the first episode).
    function getResumeRef() {
        var now = getNowRef();
        if (now == null) {
            return null;
        }
        var eps = getPlayable();
        for (var i = 0; i < eps.size(); i++) {
            if (now.equals(eps[i]["ref"])) {
                return now;
            }
        }
        return null;
    }

    function getNowRef() {
        return Application.Storage.getValue(KEY_NOW);
    }

    // Set when a sync ends. After a sync the player restarts its current
    // episode from 0 without asking the app for it (and so for its saved
    // position); cleared when the player does ask (ContentIterator.get).
    function setPlayerStale(stale) {
        Application.Storage.setValue(KEY_PLAYER_STALE, stale);
    }

    function isPlayerStale() {
        return Application.Storage.getValue(KEY_PLAYER_STALE) == true;
    }

    // Episode whose file has this ContentRef id, or null.
    function findByRef(refId) {
        if (refId == null) {
            return null;
        }
        var eps = getEpisodes();
        for (var i = 0; i < eps.size(); i++) {
            if (eps[i]["ref"] != null && refId.equals(eps[i]["ref"])) {
                return eps[i];
            }
        }
        return null;
    }

    function isPlaying() {
        return Application.Storage.getValue(KEY_PLAYING) == true;
    }

    function getEpisodes() {
        var eps = Application.Storage.getValue(KEY_EPISODES);
        return eps == null ? [] : eps;
    }

    function setEpisodes(eps) {
        Application.Storage.setValue(KEY_EPISODES, eps);
    }

    function findByUuid(eps, uuid) {
        for (var i = 0; i < eps.size(); i++) {
            if (uuid.equals(eps[i]["uuid"])) {
                return eps[i];
            }
        }
        return null;
    }

    // Downloaded episodes that haven't been finished, in queue order.
    function getPlayable() {
        var all = getEpisodes();
        var out = [];
        for (var i = 0; i < all.size(); i++) {
            if (all[i]["ref"] != null && all[i]["done"] != true) {
                out.add(all[i]);
            }
        }
        return out;
    }

    function speedOf(ep) {
        var s = ep["speed"];
        return (s == null || s <= 0) ? 100 : s;
    }

    // Episode seconds -> seconds in the downloaded file.
    function toFileTime(ep, seconds) {
        return (seconds * 100) / speedOf(ep);
    }

    // Seconds in the downloaded file -> episode seconds.
    function toEpisodeTime(ep, seconds) {
        return (seconds * speedOf(ep)) / 100;
    }

    // Resume position for the player, in the file's timeline.
    function getPosition(uuid) {
        var ep = findByUuid(getEpisodes(), uuid);
        if (ep == null || ep["pos"] == null) {
            return 0;
        }
        return toFileTime(ep, ep["pos"]);
    }

    // Called from playback events with the player's position (file timeline).
    // Updates the local resume position and queues it for upload to Pocket
    // Casts, both converted to the episode's timeline.
    function recordProgress(refId, position, finished) {
        if (refId == null) {
            return;
        }
        var eps = getEpisodes();
        for (var i = 0; i < eps.size(); i++) {
            var ep = eps[i];
            if (ep["ref"] != null && refId.equals(ep["ref"])) {
                if (ep["done"] == true && !finished) {
                    // Already finished. A later event for it (the player
                    // resuming its last track from 0 after a sync, or a stop
                    // after the end) would mark it unplayed in Pocket Casts,
                    // and the next sync would bring it back.
                    Log.line("play", "finished, progress ignored: " + ep["title"]);
                    return;
                }
                if (position != null && position >= 0) {
                    ep["pos"] = toEpisodeTime(ep, position);
                }
                if (finished) {
                    ep["done"] = true;
                }
                setEpisodes(eps);
                queueProgress(ep["uuid"], ep["podcast"], ep["pos"],
                              finished ? STATUS_PLAYED : STATUS_IN_PROGRESS);
                return;
            }
        }
        Log.line("play", "no episode for ref " + refId + ", progress not saved");
    }

    function getPending() {
        var p = Application.Storage.getValue(KEY_PENDING);
        return p == null ? {} : p;
    }

    function queueProgress(uuid, podcast, position, status) {
        var p = getPending();
        // Never downgrade a "played" update that hasn't been sent yet.
        var prev = p[uuid];
        if (prev != null && prev["status"] == STATUS_PLAYED) {
            status = STATUS_PLAYED;
        }
        p[uuid] = {"podcast" => podcast, "position" => position, "status" => status};
        Application.Storage.setValue(KEY_PENDING, p);
    }

    // Drops the update `sent` once Pocket Casts has it, unless a newer one
    // was queued for the episode while it was being sent.
    function removePending(uuid, sent) {
        var p = getPending();
        var now = p[uuid];
        if (now == null || now["position"] != sent["position"] || now["status"] != sent["status"]) {
            return;
        }
        p.remove(uuid);
        Application.Storage.setValue(KEY_PENDING, p);
    }
}
