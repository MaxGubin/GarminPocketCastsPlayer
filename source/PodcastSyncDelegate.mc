import Toybox.Application;
import Toybox.Communications;
import Toybox.Lang;
import Toybox.Media;
import Toybox.PersistedContent;
import Toybox.Time;
import Toybox.Timer;

// The running sync, if any. Global rather than a delegate field: the system
// can call onStopSync on a different delegate instance than onStartSync.
var gSyncJob = null;

// Sync started by the user from the app.
function startManualSync() as Void {
    Log.line("sync", "manual sync requested");
    Media.startSync();
}

// Invoked by the system when the user starts a sync (normally over Wi-Fi).
//
// Uses the older Media sync API (Media.SyncDelegate, Media.notifySync*,
// Media.startSync), deprecated in favour of the Communications versions.
// With the Communications API, syncs the watch starts on the charger showed
// no progress and stayed "syncing" after notifySyncComplete; audio content
// providers predate that API, so the firmware may only follow the Media one
// there. Deprecated, not removed: still in SDK 9.3 for all listed products.
class PodcastSyncDelegate extends Media.SyncDelegate {

    function initialize() {
        SyncDelegate.initialize();
    }

    function onStartSync() as Void {
        Log.line("sync", "onStartSync");
        // Stop the player for every sync (manual, sync screen, charger). Left
        // playing, it came back from the sync in an odd state until an
        // episode was picked again. The SDK only stops playback the app
        // started, so this may do nothing in sync mode. Not playing also
        // makes the app open its menu after the sync, not the player.
        Media.stopPlayback();
        EpisodeStore.setNowPlaying(null, false);
        if (gSyncJob != null) {
            // Leftover from a sync that never finished. Also cancel its web
            // request still in flight: otherwise a download keeps running
            // next to the new sync, and its file is stored but never used.
            gSyncJob.cancel();
            Communications.cancelAllRequests();
        }
        gSyncJob = new SyncJob();
        gSyncJob.start();
    }

    // Asked by the watch before every sync; when false, the sync doesn't
    // run. There is no cheap way to know whether Up Next changed, so always
    // sync.
    function isSyncNeeded() as Boolean {
        Log.line("sync", "isSyncNeeded -> true");
        return true;
    }

    function onStopSync() as Void {
        Log.line("sync", "onStopSync");
        if (gSyncJob != null) {
            gSyncJob.cancel();
            gSyncJob = null;
        }
        Communications.cancelAllRequests();
        EpisodeStore.setPlayerStale(true);
        Media.notifySyncComplete("Sync cancelled");
        Log.line("sync", "notifySyncComplete(Sync cancelled)");
    }
}

// Sync steps, chained through web request callbacks:
//   login (if needed) -> push queued progress -> fetch Up Next
//   -> delete episodes no longer queued -> download new ones -> done
class SyncJob {

    // Up Next episodes per request to the speed server (about 10 KB).
    const UP_NEXT_PAGE = 25;

    // /prepare polls per episode; each waits up to about 20 s on the server,
    // so this outlasts the server's conversion limit (840 s).
    const MAX_PREPARE_POLLS = 60;
    // Failed /prepare requests in a row (network, 5xx) retried after a pause:
    // the service can briefly refuse requests while it is busy converting.
    const MAX_PREPARE_ERRORS = 3;
    const PREPARE_RETRY_MS = 5000;

    hidden var _api;
    hidden var _cancelled = false;
    hidden var _reloggedIn = false;
    hidden var _afterLogin;      // Method to resume after (re)login

    hidden var _pendingKeys;
    hidden var _pendingIdx = 0;
    hidden var _pushed;          // the pending update being sent
    hidden var _removeDirect = false; // removing from Up Next without the speed server

    hidden var _remote;          // Up Next episode uuids from server, in order
    hidden var _remoteEps;       // uuid -> {"title", "url", "podcast"}
    hidden var _remoteIdx = 0;
    hidden var _remoteTotal = 0; // episodes in the whole queue
    hidden var _offset = 0;      // position of _remote in the whole queue
    hidden var _upNextViaService = false;
    hidden var _old;             // episodes stored before this sync
    hidden var _max = 5;

    hidden var _targets;         // episodes to keep, in order
    hidden var _toDownload;      // indices into _targets
    hidden var _dlIdx = 0;
    hidden var _failed = 0;
    hidden var _speed = 100;     // wanted speed in percent (settings)
    hidden var _kbps = 64;       // wanted bitrate (settings)
    hidden var _viaService = false;  // current download goes through the speed service
    hidden var _serviceError = null; // last speed server error code this sync
    hidden var _hasPrepare = true;   // false once the service answered /prepare with 404
    hidden var _polls = 0;           // /prepare polls for the current episode
    hidden var _pollErrors = 0;      // failed /prepare requests in a row
    hidden var _timer = null;        // pause before retrying /prepare
    hidden var _loggedProgress = -10;

    function initialize() {
        _api = new PocketCastsApi();
    }

    function start() {
        log("sync start, version " + APP_VERSION);
        ensureLogin(method(:pushProgress));
    }

    function cancel() {
        _cancelled = true;
        if (_timer != null) {
            _timer.stop();
            _timer = null;
        }
    }

    // ---- login ---------------------------------------------------------

    hidden function ensureLogin(next) {
        if (EpisodeStore.getToken() != null) {
            next.invoke();
            return;
        }
        var email = Application.Properties.getValue("email");
        var password = Application.Properties.getValue("password");
        if (email == null || password == null || email.length() == 0 || password.length() == 0) {
            fail("Enter your Pocket Casts email and password in the app settings (Garmin Connect)");
            return;
        }
        _afterLogin = next;
        _api.login(email, password, method(:onLogin));
    }

    function onLogin(code as Number, data) as Void {
        if (_cancelled) { return; }
        log("login -> " + code);
        if (code == 200 && data instanceof Dictionary && data["token"] != null) {
            EpisodeStore.setToken(data["token"]);
            _afterLogin.invoke();
        } else {
            fail(loginError(code, data));
        }
    }

    // Human-readable reason for a failed login.
    hidden function loginError(code, data) {
        if (code < 0) {
            return "Can't reach Pocket Casts. Check the watch's Wi-Fi connection (error " + code + ")";
        }
        var serverMsg = (data instanceof Dictionary) ? data["errorMessage"] : null;
        if (code == 400 || code == 401 || code == 403) {
            return "Pocket Casts login failed: "
                + (serverMsg != null ? serverMsg : "wrong email or password")
                + ". Check the app settings in Garmin Connect";
        }
        return "Pocket Casts login failed (HTTP " + code + ")";
    }

    // On 401, drop the token and log in again once, then retry `retry`.
    hidden function handleUnauthorized(code, retry) {
        if (code != 401 || _reloggedIn) {
            return false;
        }
        _reloggedIn = true;
        EpisodeStore.clearToken();
        ensureLogin(retry);
        return true;
    }

    // ---- push playback progress ----------------------------------------

    function pushProgress() as Void {
        _upNextViaService = _api.hasUpNextService();
        _pendingKeys = EpisodeStore.getPending().keys();
        _pendingIdx = 0;
        pushNext();
    }

    function pushNext() as Void {
        if (_cancelled) { return; }
        if (_pendingIdx >= _pendingKeys.size()) {
            fetchUpNext();
            return;
        }
        var uuid = _pendingKeys[_pendingIdx];
        var p = EpisodeStore.getPending()[uuid];
        if (p == null) {
            _pendingIdx++;
            pushNext();
            return;
        }
        _pushed = p;
        _api.updateEpisode(uuid, p["podcast"], p["position"], p["status"], method(:onPushed));
    }

    function onPushed(code as Number, data) as Void {
        if (_cancelled) { return; }
        log("update_episode " + _pendingKeys[_pendingIdx] + " -> " + code);
        if (handleUnauthorized(code, method(:pushNext))) { return; }
        if (code == 200) {
            if (_pushed["status"] == EpisodeStore.STATUS_PLAYED) {
                // Played doesn't take it out of Up Next; the update stays
                // queued until that is done too.
                _removeDirect = !_upNextViaService;
                removeFromUpNext();
                return;
            }
            EpisodeStore.removePending(_pendingKeys[_pendingIdx], _pushed);
        }
        // On other errors keep the update queued for the next sync.
        _pendingIdx++;
        pushNext();
    }

    function removeFromUpNext() as Void {
        if (_cancelled) { return; }
        _api.removeFromUpNext(_pendingKeys[_pendingIdx], !_removeDirect, method(:onRemoved));
    }

    function onRemoved(code as Number, data) as Void {
        if (_cancelled) { return; }
        log("up_next remove " + _pendingKeys[_pendingIdx] + (_removeDirect ? " direct" : " via service")
            + " -> " + code);
        if (handleUnauthorized(code, method(:removeFromUpNext))) { return; }
        // Directly, Pocket Casts answers with the whole queue: too large for
        // the watch, but the episode was removed.
        var removed = code == 200 || (_removeDirect
            && (code == Communications.NETWORK_RESPONSE_TOO_LARGE
                || code == Communications.NETWORK_RESPONSE_OUT_OF_MEMORY));
        if (!removed && !_removeDirect) {
            _removeDirect = true;   // e.g. an older server without /up_next/remove
            removeFromUpNext();
            return;
        }
        if (removed) {
            EpisodeStore.removePending(_pendingKeys[_pendingIdx], _pushed);
        }
        _pendingIdx++;
        pushNext();
    }

    // ---- Up Next -------------------------------------------------------

    // Through the speed server, page by page, when it is configured: the
    // whole queue can be too large for the watch. Otherwise all at once.
    function fetchUpNext() as Void {
        if (_cancelled) { return; }
        if (_offset == 0) { progress(5); }
        if (_upNextViaService) {
            _api.upNextPage(_offset, UP_NEXT_PAGE, method(:onUpNext));
        } else {
            _api.upNext(method(:onUpNext));
        }
    }

    function onUpNext(code as Number, data) as Void {
        if (_cancelled) { return; }
        log("up_next " + (_upNextViaService ? "via service offset=" + _offset : "direct") + " -> " + code);
        if (code == Communications.REQUEST_CANCELLED) {
            fail("Sync was interrupted. Try again");
            return;
        }
        if (handleUnauthorized(code, method(:fetchUpNext))) { return; }
        if (_upNextViaService && code != 200) {
            // E.g. server not updated yet or wrong API key. Start over with
            // the whole queue from Pocket Casts.
            log("up_next: service failed (" + code + "), asking Pocket Casts");
            _upNextViaService = false;
            _offset = 0;
            fetchUpNext();
            return;
        }
        if (code != 200 || !(data instanceof Dictionary)) {
            if (code == Communications.NETWORK_RESPONSE_TOO_LARGE
                || code == Communications.NETWORK_RESPONSE_OUT_OF_MEMORY) {
                fail("Up Next is too long for the watch. Remove some episodes from it in Pocket Casts (error " + code + ")");
                return;
            }
            fail(code < 0
                ? "Can't reach Pocket Casts. Check the watch's Wi-Fi connection (error " + code + ")"
                : "Couldn't load Up Next (HTTP " + code + ")");
            return;
        }
        _remote = data["order"];
        if (_remote == null) { _remote = []; }
        _remoteEps = data["episodes"];
        if (_remoteEps == null) { _remoteEps = {}; }
        if (!(_remote instanceof Array) || !(_remoteEps instanceof Dictionary)
            || (_remote.size() == 0 && _remoteEps.size() > 0)
            || (_upNextViaService && !(data["total"] instanceof Number))) {
            // Don't treat an unknown format as an empty queue: that would
            // delete every episode from the watch.
            fail("Unexpected Up Next response from Pocket Casts");
            return;
        }
        _remoteTotal = _upNextViaService ? data["total"] : _remote.size();
        if (_offset > 0) {   // next page
            _remoteIdx = 0;
            fetchDetailNext();
            return;
        }
        _max = Application.Properties.getValue("episodeCount");
        if (_max == null || _max < 1) { _max = 5; }
        _speed = Application.Properties.getValue("playSpeed");
        if (_speed == null || _speed < 50 || _speed > 300) { _speed = 100; }
        _kbps = Application.Properties.getValue("bitrate");
        if (_kbps == null || _kbps < 32 || _kbps > 128) { _kbps = 64; }
        _old = EpisodeStore.getEpisodes();
        _targets = [];
        _remoteIdx = 0;
        fetchDetailNext();
    }

    // Up Next has no play state, so fetch it per episode (/user/episode,
    // ~1 KB each) until we have enough unplayed episodes.
    function fetchDetailNext() as Void {
        if (_cancelled) { return; }
        if (_targets.size() < _max && _remoteIdx >= _remote.size()
            && _remote.size() > 0 && _offset + _remote.size() < _remoteTotal) {
            _offset += _remote.size();
            fetchUpNext();
            return;
        }
        if (_targets.size() >= _max || _remoteIdx >= _remote.size()) {
            reconcile();
            return;
        }
        progress(5 + (5 * _targets.size()) / _max);
        var uuid = _remote[_remoteIdx];
        var e = _remoteEps[uuid];
        // Already listed: the queue moved between two pages.
        if (e == null || EpisodeStore.findByUuid(_targets, uuid) != null) {
            _remoteIdx++;
            fetchDetailNext();
            return;
        }
        _api.episode(uuid, e["podcast"], method(:onDetail));
    }

    function onDetail(code as Number, data) as Void {
        if (_cancelled) { return; }
        if (handleUnauthorized(code, method(:fetchDetailNext))) { return; }
        var uuid = _remote[_remoteIdx];
        var e = _remoteEps[uuid];
        _remoteIdx++;
        log("episode " + e["title"] + " -> " + code
            + (data instanceof Dictionary ? " status=" + data["playingStatus"] + " pos=" + data["playedUpTo"] : ""));

        var detail = (code == 200 && data instanceof Dictionary) ? data : null;
        // An update that couldn't be sent (or was queued while sending) is
        // newer than what Pocket Casts has: a watch "played" wins, and so
        // does the watch position.
        var pending = EpisodeStore.getPending()[uuid];
        if (pending != null && pending["status"] == EpisodeStore.STATUS_PLAYED) {
            log("played on the watch, not sent yet: " + e["title"]);
            fetchDetailNext();
            return;
        }
        if (detail != null && detail["playingStatus"] == EpisodeStore.STATUS_PLAYED) {
            fetchDetailNext();
            return;
        }

        var ep = EpisodeStore.findByUuid(_old, uuid);
        if (ep == null) {
            ep = {
                "uuid" => uuid,
                "podcast" => e["podcast"],
                "title" => e["title"],
                "url" => e["url"],
                "ref" => null,
                "pos" => 0,
                "done" => false
            };
        }
        ep["done"] = false;
        if (pending != null) {
            ep["pos"] = pending["position"];
        } else if (detail != null && detail["playedUpTo"] != null) {
            // Queued progress was sent first, so Pocket Casts is current.
            ep["pos"] = detail["playedUpTo"].toNumber();
        }
        if (detail != null) {
            ep["type"] = detail["fileType"];
            ep["podcastTitle"] = detail["podcastTitle"];
        }
        _targets.add(ep);
        fetchDetailNext();
    }

    hidden function reconcile() {
        // Free space: drop cached audio for episodes that left the queue or were played.
        for (var i = 0; i < _old.size(); i++) {
            if (EpisodeStore.findByUuid(_targets, _old[i]["uuid"]) == null) {
                // "oldRef" is left over if a re-download was interrupted.
                var refs = [_old[i]["ref"], _old[i]["oldRef"]];
                for (var j = 0; j < refs.size(); j++) {
                    if (refs[j] != null) {
                        Media.deleteCachedItem(new Media.ContentRef(refs[j], Media.CONTENT_TYPE_AUDIO));
                        EpisodeStore.replaceNowRef(refs[j], null);
                    }
                }
            }
        }
        // Files made with other speed/bitrate settings are downloaded again.
        // The old file stays playable ("oldRef") until the new one arrives.
        for (var i = 0; i < _targets.size(); i++) {
            var ep = _targets[i];
            if (ep["ref"] != null && needsNewFile(ep)) {
                log("settings changed, re-download " + ep["title"]);
                ep["oldRef"] = ep["ref"];
                ep["ref"] = null;
            }
        }
        EpisodeStore.setEpisodes(_targets);
        _old = null;
        _remote = null;
        _remoteEps = null;

        _toDownload = [];
        for (var i = 0; i < _targets.size(); i++) {
            if (_targets[i]["ref"] == null) { _toDownload.add(i); }
        }
        _dlIdx = 0;
        downloadNext();
    }

    // ---- downloads -----------------------------------------------------

    hidden function downloadNext() {
        if (_cancelled) { return; }
        if (_dlIdx >= _toDownload.size()) {
            finish();
            return;
        }
        var ep = _targets[_toDownload[_dlIdx]];
        _viaService = _api.hasAudioService();
        startDownload(ep);
    }

    // URL of the episode downloaded after the current one, for the speed
    // service to convert while this one downloads.
    hidden function nextUrl() {
        var i = _dlIdx + 1;
        return i < _toDownload.size() ? _targets[_toDownload[i]]["url"] : null;
    }

    hidden function startDownload(ep) {
        if (_viaService && _hasPrepare) {
            // Have the service convert the episode first, then download it
            // from its cache: a request that waits for a long conversion
            // outlasts the phone's timeout.
            log("prepare " + ep["title"] + " via service at " + _speed + "% " + _kbps + " kbps");
            _polls = 0;
            _pollErrors = 0;
            prepare();
        } else if (_viaService) {
            downloadConverted(ep, nextUrl());
        } else {
            log("download " + ep["title"] + " (original)");
            _api.downloadOriginal(ep["url"], encodingFor(ep),
                method(:onDownloadProgress), method(:onDownloaded));
        }
    }

    // next: URL of the episode to convert meanwhile, or null when /prepare
    // has already started it.
    hidden function downloadConverted(ep, next) {
        log("download " + ep["title"] + " via service at " + _speed + "% " + _kbps + " kbps");
        _api.downloadConverted(ep["url"], next, _speed, _kbps,
            method(:onDownloadProgress), method(:onDownloaded));
    }

    function prepare() as Void {
        _timer = null;
        if (_cancelled) { return; }
        _api.prepareConverted(_targets[_toDownload[_dlIdx]]["url"], nextUrl(), _speed, _kbps,
            method(:onPrepared));
    }

    function onPrepared(code as Number, data) as Void {
        if (_cancelled) { return; }
        var ready = (code == 200 && data instanceof Dictionary) ? data["ready"] : null;
        log("prepare -> " + code + (ready != null ? " ready=" + ready : ""));
        if (code == Communications.REQUEST_CANCELLED) {
            restoreOld(_targets[_toDownload[_dlIdx]]);
            fail("Sync was interrupted. Try again");
            return;
        }
        var ep = _targets[_toDownload[_dlIdx]];
        if (ready == true) {
            downloadConverted(ep, null);
        } else if (ready == false) {
            _pollErrors = 0;
            _polls++;
            if (_polls < MAX_PREPARE_POLLS) {
                prepare();   // the server waits before answering, no pause needed
            } else {
                serviceFailed(ep, 504);   // still converting after about 20 min
            }
        } else if (code == 502) {
            serviceFailed(ep, code);      // the conversion failed
        } else if ((code < 0 || code >= 500) && _pollErrors < MAX_PREPARE_ERRORS) {
            _pollErrors++;
            _timer = new Timer.Timer();
            _timer.start(method(:prepare), PREPARE_RETRY_MS, false);
        } else {
            // An older service without /prepare, or /prepare keeps failing:
            // download as before, waiting on the conversion.
            if (code == 404) {
                _hasPrepare = false;
            }
            downloadConverted(ep, nextUrl());
        }
    }

    // Service unreachable or failed: fall back to the original file.
    hidden function serviceFailed(ep, code) {
        log("service failed (" + code + "), falling back to original");
        _serviceError = code;
        _viaService = false;
        if (ep["oldRef"] != null) {
            // An older file exists; keep it rather than downloading the original.
            restoreOld(ep);
            _dlIdx++;
            downloadNext();
        } else {
            startDownload(ep);
        }
    }

    // A file must be replaced if it doesn't match the current settings.
    // Originals downloaded as a fallback (service unreachable) are retried
    // through the service on each sync, while it's configured.
    hidden function needsNewFile(ep) {
        if (!_api.hasAudioService()) {
            return false;   // no service: keep whatever we have
        }
        return EpisodeStore.speedOf(ep) != _speed || ep["kbps"] != _kbps;
    }

    function onDownloadProgress(bytes as Number, total as Number?) as Void {
        // A cancelled job's download would mix its progress into the new sync's.
        if (_cancelled) { return; }
        var frac = (total == null || total == 0) ? 0.0 : bytes.toFloat() / total;
        var overall = (_dlIdx + frac) / _toDownload.size();
        progress((10 + 90 * overall).toNumber());
    }

    function onDownloaded(code as Number, data as Null or ByteArray or Dictionary or String or PersistedContent.Iterator) as Void {
        if (_cancelled) { return; }
        log("download -> " + code);
        if (code == Communications.REQUEST_CANCELLED) {
            // Cancelled by the system without onStopSync (which would have
            // set _cancelled first). Don't fall back to the original; end
            // the sync, or the watch keeps waiting for it.
            restoreOld(_targets[_toDownload[_dlIdx]]);
            fail("Sync was interrupted. Try again");
            return;
        }
        var ep = _targets[_toDownload[_dlIdx]];
        if (code == 200 && data != null) {
            ep["ref"] = (data as Media.ContentRef).getId();
            ep["speed"] = _viaService ? _speed : 100;
            ep["kbps"] = _viaService ? _kbps : null;
            if (ep["oldRef"] != null) {
                Media.deleteCachedItem(new Media.ContentRef(ep["oldRef"], Media.CONTENT_TYPE_AUDIO));
                EpisodeStore.replaceNowRef(ep["oldRef"], ep["ref"]);
                ep.remove("oldRef");
            }
            EpisodeStore.setEpisodes(_targets);
        } else if (_viaService) {
            serviceFailed(ep, code);
            return;
        } else {
            restoreOld(ep);
            _failed++;
        }
        _dlIdx++;
        downloadNext();
    }

    // Re-download failed: keep playing the previous file.
    hidden function restoreOld(ep) {
        if (ep["oldRef"] != null) {
            ep["ref"] = ep["oldRef"];
            ep.remove("oldRef");
            EpisodeStore.setEpisodes(_targets);
        }
    }

    hidden function encodingFor(ep) {
        var type = ep["type"];
        if (type != null) {
            type = type.toLower();
            if (type.find("mp4") != null || type.find("m4a") != null || type.find("aac") != null) {
                return Media.ENCODING_M4A;
            }
            if (type.find("mpeg") != null || type.find("mp3") != null) {
                return Media.ENCODING_MP3;
            }
        }
        var u = ep["url"].toLower();
        if (u.find(".m4a") != null || u.find(".mp4") != null || u.find(".aac") != null) {
            return Media.ENCODING_M4A;
        }
        return Media.ENCODING_MP3;
    }

    // ---- completion ----------------------------------------------------

    hidden function finish() {
        log("sync done, failed=" + _failed);
        progress(100);
        var onWatch = 0;
        for (var i = 0; i < _targets.size(); i++) {
            if (_targets[i]["ref"] != null) { onWatch++; }
        }
        EpisodeStore.setLastResult({
            "downloaded" => _toDownload.size() - _failed,
            "failed" => _failed,
            "onWatch" => onWatch,
            "queued" => _targets.size(),
            "serviceError" => _serviceError,
            "time" => Time.now().value()
        });
        if (_failed > 0) {
            var msg = "Downloaded " + (_toDownload.size() - _failed) + " of "
                + _toDownload.size() + " episodes, " + _failed + " failed";
            EpisodeStore.setLastError(msg);
            complete(msg);
        } else {
            EpisodeStore.setLastError(null);
            complete(null);
        }
    }

    hidden function fail(message) {
        log("sync failed: " + message);
        EpisodeStore.setLastError(message);
        complete(message);
    }

    hidden function log(msg) {
        Log.line("sync", msg);
    }

    // Reports progress to the watch; logged in steps of 10 %.
    hidden function progress(percent) {
        if (percent / 10 != _loggedProgress / 10) {
            _loggedProgress = percent;
            log("progress " + percent + "%");
        }
        Media.notifySyncProgress(percent);
    }

    hidden function complete(message) {
        EpisodeStore.setPlayerStale(true);
        Media.notifySyncComplete(message);
        log("notifySyncComplete(" + (message == null ? "null" : message) + ")");
    }
}
