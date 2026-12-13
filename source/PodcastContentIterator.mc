import Toybox.Lang;
import Toybox.Media;
import Toybox.System;

// Plays downloaded, unfinished episodes in Up Next order, resuming each at
// its saved position.
class PodcastContentIterator extends Media.ContentIterator {

    hidden var _episodes;
    hidden var _index = 0;
    hidden var _uuid;            // episode at _index, to find it again after a sync
    hidden var _tagTitle;        // title tag of the last episode read, for the log
    hidden var _shownTitle;      // title given to the player for it
    // True after the iterator moved on by itself because the current episode
    // was finished (or deleted), until playback starts. The player asks
    // twice when an episode completes (get() or next(), then next()); without
    // this the second call skipped an episode, and the player went on with
    // the one after the next while saving its position under another ref.
    hidden var _movedOn = false;

    // startRef: episode to start with, or null for the one played last.
    function initialize(startRef) {
        ContentIterator.initialize();
        _episodes = EpisodeStore.getPlayable();
        // Continue with the chosen episode, or the one that was playing last,
        // rather than always the first.
        var now = startRef != null ? startRef : EpisodeStore.getNowRef();
        Log.line("iter", "startRef=" + startRef + " nowRef=" + EpisodeStore.getNowRef() + " playable=" + _episodes.size());
        if (now != null) {
            for (var i = 0; i < _episodes.size(); i++) {
                if (now.equals(_episodes[i]["ref"])) {
                    _index = i;
                    break;
                }
            }
        }
        _uuid = _index < _episodes.size() ? _episodes[_index]["uuid"] : null;
    }

    // A sync can run while the player keeps this iterator: it deletes played
    // episodes and replaces files downloaded again (new ContentRef ids).
    // Re-read the episodes and find the current one by uuid, so the player
    // isn't handed a deleted file (it then showed no title, podcast or
    // position). Returns false if the current episode is no longer playable
    // (finished, or deleted by a sync): _index then points at the episode
    // that followed it, or past the end.
    hidden function refresh() {
        _episodes = EpisodeStore.getPlayable();
        for (var i = 0; i < _episodes.size(); i++) {
            if (_uuid != null && _uuid.equals(_episodes[i]["uuid"])) {
                _index = i;
                return true;
            }
        }
        if (_index > _episodes.size()) {
            _index = _episodes.size();
        }
        return false;
    }

    hidden function moveTo(i) {
        _index = i;
        _uuid = _episodes[i]["uuid"];
    }

    function canSkip() {
        return true;
    }

    function shuffling() {
        return false;
    }

    function getPlaybackProfile() {
        var profile = new Media.PlaybackProfile();
        profile.playbackControls = [
            Media.PLAYBACK_CONTROL_SKIP_BACKWARD,
            Media.PLAYBACK_CONTROL_PLAYBACK,
            Media.PLAYBACK_CONTROL_SKIP_FORWARD,
            Media.PLAYBACK_CONTROL_PREVIOUS,
            Media.PLAYBACK_CONTROL_NEXT,
            // Opens the app's menu: Sync now, choose an episode.
            new MenuButton()
        ];
        profile.attemptSkipAfterThumbsDown = false;
        profile.requirePlaybackNotification = false;
        profile.playbackNotificationThreshold = 30;
        profile.skipPreviousThreshold = 5;
        // Offer all preset speeds; the device defines the actual multipliers.
        profile.playSpeedMultipliers = [
            Media.PLAYBACK_SPEED_SLOW,
            Media.PLAYBACK_SPEED_NORMAL,
            Media.PLAYBACK_SPEED_FAST,
            Media.PLAYBACK_SPEED_FASTEST
        ];
        // Skip forward/back use the system default of 30 s. Other values would
        // need custom button icons (the built-in ones are labelled "30").
        return profile;
    }

    function get() {
        // The player asked for the episode, so it gets the saved position.
        EpisodeStore.setPlayerStale(false);
        if (!refresh() && _episodes.size() > 0) {
            // The current episode is gone: continue with the one that followed it.
            moveTo(_index < _episodes.size() ? _index : _episodes.size() - 1);
            _movedOn = true;
        }
        var content = contentAt(_index);
        if (content != null) {
            Log.line("iter", "get " + _episodes[_index]["ref"] + " tag title=" + _tagTitle
                + ", showing " + _shownTitle + ", start at " + EpisodeStore.getPosition(_episodes[_index]["uuid"]) + " s");
        } else {
            Log.line("iter", "get: nothing to play (index " + _index + " of " + _episodes.size() + ")");
        }
        return content;
    }

    function next() {
        var found = refresh();
        var i = found && !_movedOn ? _index + 1 : _index;
        Log.line("iter", "next" + (found ? "" : " (current gone)") + (_movedOn ? " (already moved on)" : ""));
        _movedOn = !found;
        if (i >= _episodes.size()) {
            return null;
        }
        moveTo(i);
        return get();
    }

    // Playback of an episode started: a next() from now on is the listener's.
    function started() {
        _movedOn = false;
    }

    function previous() {
        _movedOn = false;
        Log.line("iter", "previous");
        refresh();
        if (_index <= 0) {
            return null;
        }
        moveTo(_index - 1);
        return get();
    }

    function peekNext() {
        return contentAt(refresh() && !_movedOn ? _index + 1 : _index);
    }

    function peekPrevious() {
        refresh();
        return contentAt(_index - 1);
    }

    hidden function contentAt(i) {
        if (i < 0 || i >= _episodes.size()) {
            return null;
        }
        var ep = _episodes[i];
        var ref = new Media.ContentRef(ep["ref"], Media.CONTENT_TYPE_AUDIO);
        var cached = Media.getCachedContentObj(ref);
        if (cached == null) {
            Log.line("iter", "file missing for " + ep["ref"] + " (" + ep["title"] + ")");
            return null;
        }
        // Read position fresh: it may have changed since the iterator was built.
        return new Media.ActiveContent(ref, metadataFor(ep, cached), EpisodeStore.getPosition(ep["uuid"]));
    }

    // Tags read from the file, with the title (and podcast name) from Pocket
    // Casts filled in where they are missing. The tags can come back empty,
    // e.g. when the app is reopened while the episode is playing and the
    // player goes straight to it; the player then showed no title.
    hidden function metadataFor(ep, cached) {
        var md = cached.getMetadata();
        _tagTitle = md == null ? null : md.title;
        if (md == null) {
            md = new Media.ContentMetadata();
        }
        if (isEmpty(md.title) && ep["title"] != null) {
            md.title = ep["title"];
        }
        if (isEmpty(md.artist) && ep["podcastTitle"] != null) {
            md.artist = ep["podcastTitle"];
        }
        _shownTitle = md.title;
        return md;
    }

    hidden function isEmpty(s) {
        return s == null || (s instanceof String && s.length() == 0);
    }
}
