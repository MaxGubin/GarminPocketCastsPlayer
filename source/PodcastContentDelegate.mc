import Toybox.Lang;
import Toybox.Media;
import Toybox.System;
import Toybox.WatchUi;

// Receives playback events from the native media player.
class PodcastContentDelegate extends Media.ContentDelegate {

    hidden var _iterator;

    function initialize(startRef) {
        ContentDelegate.initialize();
        _iterator = new PodcastContentIterator(startRef);
    }

    function getContentIterator() {
        return _iterator;
    }

    function resetContentIterator() {
        _iterator = new PodcastContentIterator(null);
        return _iterator;
    }

    // Save resume position whenever playback leaves an episode or pauses.
    function onSong(contentRefId, songEvent, playbackPosition) {
        Log.line("play", "ref=" + contentRefId + " event=" + songEvent + " pos=" + playbackPosition);
        if ((songEvent == Media.SONG_EVENT_START || songEvent == Media.SONG_EVENT_RESUME)
                && restartIfReset(contentRefId, playbackPosition)) {
            return;
        }
        if (songEvent == Media.SONG_EVENT_START || songEvent == Media.SONG_EVENT_RESUME) {
            _iterator.started();
            EpisodeStore.setNowPlaying(contentRefId, true);
        } else if (songEvent == Media.SONG_EVENT_PAUSE
                || songEvent == Media.SONG_EVENT_STOP
                || songEvent == Media.SONG_EVENT_COMPLETE) {
            EpisodeStore.setNowPlaying(null, false);
        }

        if (songEvent == Media.SONG_EVENT_COMPLETE) {
            EpisodeStore.recordProgress(contentRefId, playbackPosition, true);
        } else if (songEvent == Media.SONG_EVENT_PAUSE
                || songEvent == Media.SONG_EVENT_STOP
                || songEvent == Media.SONG_EVENT_SKIP_NEXT
                || songEvent == Media.SONG_EVENT_SKIP_PREVIOUS
                || songEvent == Media.SONG_EVENT_PLAYBACK_NOTIFY) {
            EpisodeStore.recordProgress(contentRefId, playbackPosition, false);
        }
    }

    // After a sync the player restarts its current episode from 0 on its own,
    // without asking the app for it and its saved position; there is no call
    // to seek. Start playback of that episode again through the app, as the
    // Episodes menu does, which gives the player the saved position. At most
    // once per sync: get() clears the flag, so this can't loop.
    hidden function restartIfReset(contentRefId, playbackPosition) {
        if (!EpisodeStore.isPlayerStale()) {
            return false;
        }
        EpisodeStore.setPlayerStale(false);
        var ep = EpisodeStore.findByRef(contentRefId);
        if (ep == null || ep["done"] == true) {
            return false;
        }
        var saved = EpisodeStore.getPosition(ep["uuid"]);
        var pos = playbackPosition instanceof Number ? playbackPosition : 0;
        if (saved < 30 || pos + 30 >= saved) {
            return false;   // nothing lost, or the player is already there
        }
        Log.line("play", "player restarted at " + pos + " s after a sync, saved " + saved
            + " s: starting playback again");
        Media.startPlayback(contentRefId);
        return true;
    }

    // The player's "Podcasts" button (MenuButton): open the app's menu.
    function onCustomButton(button) {
        WatchUi.pushView(new PlayerMenu(), new PlayerMenuDelegate(), WatchUi.SLIDE_UP);
    }

    function onThumbsUp(contentRefId) {}
    function onThumbsDown(contentRefId) {}
    function onShuffle() {}
    function onRepeat() {}
    function onAdAction(adContext) {}
}
