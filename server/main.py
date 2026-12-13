"""Podcast speed service for the Podcast Sync watch app.

The watch asks for an episode at a given speed; this service downloads the
original audio, speeds it up with ffmpeg (pitch preserved), re-encodes it as
mono MP3 for speech, and returns it.

    GET /audio?url=<original audio URL>&speed=1.5[&kbps=64][&next=<URL>]
    Header: X-Api-Key: <API_KEY>   (or &key=<API_KEY> in the query)

`next` is the episode the watch will ask for after this one. It is converted
in the background (same speed and bitrate) while the watch downloads this one,
so the next request is answered from the cache. Background work needs CPU
outside requests: deploy with --no-cpu-throttling.

    GET /prepare?url=<original audio URL>&speed=1.5[&kbps=64][&next=<URL>]
    Header: X-Api-Key: <API_KEY>

Starts the conversion (and that of `next`) without waiting for it to finish:
answers {"ready": true} once the file is in the cache, or {"ready": false}
after PREPARE_WAIT_S, and the watch asks again. The watch then requests
/audio, which is a cache hit. A long episode can take over a minute to
convert, longer than the phone waits for an answer (about 37 s): it then sends
the request again, which can fail while the instance is busy converting.

    GET /up_next?offset=0&limit=25
    Header: X-Api-Key: <API_KEY>
    Header: X-Pocket-Casts-Token: <Pocket Casts access token>

Returns part of the Pocket Casts Up Next queue, which as a whole can be too
large for the watch (error -402). The token is only passed on to Pocket Casts;
it is never logged or stored.

    POST /up_next/remove   body {"uuids": [episode uuid, ...]}
    Header: X-Api-Key, X-Pocket-Casts-Token

Removes episodes finished on the watch from Up Next: marking an episode played
doesn't remove it. Pocket Casts answers with the whole queue, too large for
the watch; this returns {"removed": n}.

With CACHE_BUCKET set (recommended on Cloud Run), the result is stored in
Cloud Storage and the response is a 302 redirect to a short-lived signed URL.
That avoids Cloud Run's 32 MiB response limit, gives the watch a
Content-Length for its progress bar, and makes repeat requests instant.
Without CACHE_BUCKET (local testing) files are cached in CACHE_DIR and
returned directly.

Requests for a file that is already being converted wait for that conversion
instead of starting another one. The watch retries a request it has waited on
for about 45 s, and a `next` conversion can still be running when the watch
asks for that episode.

Environment:
    API_KEY        required; shared secret, also set in the watch app settings
    CACHE_BUCKET   optional; Cloud Storage bucket name for converted files
    CACHE_DIR      local cache without CACHE_BUCKET (default /tmp/podcast-speed)
    PORT           set by Cloud Run (default 8080)
"""

import hashlib
import hmac
import logging
import os
import shutil
import subprocess
import tempfile
import threading
import time
from datetime import timedelta
from urllib.parse import urlparse

import requests
from flask import Flask, abort, jsonify, redirect, request, send_file

API_KEY = os.environ.get("API_KEY", "")
CACHE_BUCKET = os.environ.get("CACHE_BUCKET", "")
CACHE_DIR = os.environ.get("CACHE_DIR", "/tmp/podcast-speed")
LOCAL_CACHE_MAX_AGE_S = 24 * 3600

MIN_SPEED, MAX_SPEED = 0.5, 3.0
MIN_KBPS, MAX_KBPS, DEFAULT_KBPS = 32, 128, 64
FFMPEG_TIMEOUT_S = 840          # keep under the Cloud Run request timeout (900 s)
PREPARE_WAIT_S = 20             # /prepare answers well before the phone gives up (~37 s)
FAILURE_MEMORY_S = 300          # /prepare reports a failed conversion this long
SIGNED_URL_TTL = timedelta(hours=1)
UP_NEXT_URL = "https://api.pocketcasts.com/up_next/list"
UP_NEXT_REMOVE_URL = "https://api.pocketcasts.com/up_next/remove"
MAX_REMOVE = 50
UP_NEXT_TIMEOUT_S = 20          # the watch gives up after about 45 s
MAX_UP_NEXT, DEFAULT_UP_NEXT = 50, 25
USER_AGENT = "PodcastSpeed/1.0"  # some podcast hosts reject ffmpeg's default UA

app = Flask(__name__)
logging.basicConfig(level=logging.INFO)
log = logging.getLogger("speed")

_bucket = None

# Conversions in progress in this process: cache name -> threading.Event,
# set when the conversion has finished (successfully or not).
_inflight = {}
# Failed conversions: cache name -> time.monotonic() of the failure, so that
# /prepare polls report the failure instead of starting the conversion again.
_failed = {}
_inflight_lock = threading.Lock()


def bucket():
    """Cloud Storage bucket, created lazily so local runs don't need the library."""
    global _bucket
    if _bucket is None:
        from google.cloud import storage
        _bucket = storage.Client().bucket(CACHE_BUCKET)
    return _bucket


def signed_url(blob):
    """V4 signed URL. On Cloud Run there is no private key file, so signing goes
    through the IAM signBlob API using the service account's access token
    (the account needs roles/iam.serviceAccountTokenCreator on itself)."""
    import google.auth
    import google.auth.transport.requests

    creds, _ = google.auth.default()
    creds.refresh(google.auth.transport.requests.Request())
    return blob.generate_signed_url(
        version="v4",
        expiration=SIGNED_URL_TTL,
        method="GET",
        service_account_email=creds.service_account_email,
        access_token=creds.token,
    )


def check_key(failure_status=401):
    if not API_KEY:
        abort(500, "API_KEY is not configured")
    given = request.headers.get("X-Api-Key") or request.args.get("key", "")
    if not hmac.compare_digest(given.encode(), API_KEY.encode()):
        abort(failure_status)


def parse_args():
    url = request.args.get("url", "")
    parsed = urlparse(url)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        abort(400, "url must be an http(s) URL")
    try:
        speed = round(float(request.args.get("speed", "1.0")), 2)
        kbps = int(request.args.get("kbps", DEFAULT_KBPS))
    except ValueError:
        abort(400, "speed and kbps must be numbers")
    if not MIN_SPEED <= speed <= MAX_SPEED:
        abort(400, f"speed must be between {MIN_SPEED} and {MAX_SPEED}")
    kbps = max(MIN_KBPS, min(MAX_KBPS, kbps))
    return url, speed, kbps


def parse_next():
    """Optional `next` URL; ignored if it isn't a valid http(s) URL."""
    url = request.args.get("next", "")
    parsed = urlparse(url)
    return url if parsed.scheme in ("http", "https") and parsed.netloc else None


def convert(url, speed, kbps, out_path):
    """Stream the original straight into ffmpeg, so conversion overlaps the
    download. Only the first audio stream is kept (drops cover art); tags such
    as title are kept, because the watch reads them for its display."""
    cmd = [
        "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error",
        "-protocol_whitelist", "http,https,tcp,tls,crypto",
        "-user_agent", USER_AGENT,
        "-i", url,
        "-map", "0:a:0", "-map_metadata", "0",
        # Mono 22.05 kHz before atempo: plenty for speech, and halves the work
        # of both atempo and the encoder (about 2x faster overall). Higher
        # bitrates keep 44.1 kHz, otherwise the extra bits buy no quality.
        "-af", f"aformat=channel_layouts=mono:sample_rates={22050 if kbps < 96 else 44100},atempo={speed}",
        # LAME quality 7: noticeably faster, little audible difference for voice.
        "-c:a", "libmp3lame", "-b:a", f"{kbps}k", "-compression_level", "7",
        "-id3v2_version", "3",
        "-y", out_path,
    ]
    started = time.monotonic()
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=FFMPEG_TIMEOUT_S)
    if result.returncode != 0:
        log.error("ffmpeg failed for %s: %s", url, result.stderr[-2000:])
        abort(502, "could not convert the episode")
    log.info("converted %s at %sx in %.1f s (%d bytes)", url, speed, time.monotonic() - started,
             os.path.getsize(out_path))


def cache_name(url, speed, kbps):
    return "audio/" + hashlib.sha256(f"{url}|{speed}|{kbps}".encode()).hexdigest() + ".mp3"


def local_path(name):
    return os.path.join(CACHE_DIR, os.path.basename(name))


def is_cached(name):
    if CACHE_BUCKET:
        return bucket().blob(name).exists()
    return os.path.exists(local_path(name))


def store(name, path):
    if CACHE_BUCKET:
        bucket().blob(name).upload_from_filename(path, content_type="audio/mpeg")
        return
    os.makedirs(CACHE_DIR, exist_ok=True)
    # Local cache: drop files older than a day so it doesn't grow forever.
    for f in os.listdir(CACHE_DIR):
        p = os.path.join(CACHE_DIR, f)
        if time.time() - os.path.getmtime(p) > LOCAL_CACHE_MAX_AGE_S:
            os.remove(p)
    shutil.move(path, local_path(name))


def start_conversion(url, speed, kbps, name):
    """Event of the conversion of `name`, started in a background thread
    unless one is already running. Callers check is_cached() first. The
    conversion runs outside the request, so it finishes even when the request
    that started it is gone (a /prepare poll, or the phone giving up)."""
    with _inflight_lock:
        done = _inflight.get(name)
        if done is not None:
            return done
        done = threading.Event()
        _inflight[name] = done
        _failed.pop(name, None)

    def run():
        failed = False
        try:
            if not is_cached(name):   # may have finished just before the lock
                with tempfile.TemporaryDirectory() as tmp:  # /tmp on Cloud Run is in memory
                    out_path = os.path.join(tmp, "out.mp3")
                    convert(url, speed, kbps, out_path)
                    store(name, out_path)
        except Exception as e:  # abort() in convert() raises too
            failed = True
            log.warning("conversion of %s failed: %s", url, e)
        finally:
            with _inflight_lock:
                del _inflight[name]
                if failed:
                    _failed[name] = time.monotonic()
            done.set()

    threading.Thread(target=run, daemon=True).start()
    return done


def recently_failed(name):
    with _inflight_lock:
        t = _failed.get(name)
        if t is not None and time.monotonic() - t > FAILURE_MEMORY_S:
            del _failed[name]
            t = None
        return t is not None


def ensure_converted(url, speed, kbps, name):
    """Make sure the converted file is in the cache, waiting for its
    conversion (one already running is shared, not started twice)."""
    if is_cached(name):
        log.info("cache hit %s", name)
        return
    start_conversion(url, speed, kbps, name).wait(FFMPEG_TIMEOUT_S + 60)
    if not is_cached(name):
        abort(502, "could not convert the episode")


def convert_next(url, nxt, speed, kbps):
    """Convert `next` ahead in the background, if it isn't cached yet."""
    if not nxt or nxt == url:
        return
    name = cache_name(nxt, speed, kbps)
    if not is_cached(name) and not recently_failed(name):
        start_conversion(nxt, speed, kbps, name)


@app.get("/")
def health():
    return "ok"


@app.get("/audio")
def audio():
    check_key()
    url, speed, kbps = parse_args()
    convert_next(url, parse_next(), speed, kbps)
    name = cache_name(url, speed, kbps)
    ensure_converted(url, speed, kbps, name)
    if CACHE_BUCKET:
        return redirect(signed_url(bucket().blob(name)), code=302)
    return send_file(local_path(name), mimetype="audio/mpeg", download_name="episode.mp3")


@app.get("/prepare")
def prepare():
    check_key()
    url, speed, kbps = parse_args()
    convert_next(url, parse_next(), speed, kbps)
    name = cache_name(url, speed, kbps)
    ready = is_cached(name)
    if not ready:
        # A failure reported to a poll that wasn't waiting at the time, rather
        # than converting again on every poll.
        if recently_failed(name):
            abort(502, "could not convert the episode")
        done = start_conversion(url, speed, kbps, name)
        if done.wait(PREPARE_WAIT_S):
            ready = is_cached(name)
            if not ready:
                abort(502, "could not convert the episode")
    log.info("prepare %s -> %s", name, "ready" if ready else "converting")
    response = jsonify(ready=ready)
    response.headers["Cache-Control"] = "no-store"
    return response


@app.get("/up_next")
def up_next():
    # 401 is kept for a rejected Pocket Casts token, so the watch knows when to
    # log in again; a wrong API key is 403.
    check_key(403)
    token = request.headers.get("X-Pocket-Casts-Token", "")
    if not token:
        abort(400, "X-Pocket-Casts-Token is missing")
    try:
        offset = int(request.args.get("offset", 0))
        limit = int(request.args.get("limit", DEFAULT_UP_NEXT))
    except ValueError:
        abort(400, "offset and limit must be integers")
    if offset < 0 or limit < 1:
        abort(400, "offset must be >= 0 and limit >= 1")
    limit = min(limit, MAX_UP_NEXT)

    try:
        # No redirects: the token must not go to any other host.
        r = requests.post(UP_NEXT_URL, json={}, headers={"Authorization": "Bearer " + token},
                          timeout=UP_NEXT_TIMEOUT_S, allow_redirects=False)
    except (requests.RequestException, UnicodeError, ValueError) as e:
        log.warning("up_next: request failed: %s", type(e).__name__)
        abort(502, "could not reach Pocket Casts")
    if r.status_code == 401:
        abort(401)
    if r.status_code != 200:
        log.warning("up_next: Pocket Casts returned %d", r.status_code)
        abort(502, "Pocket Casts returned an error")
    try:
        data = r.json()
    except ValueError:
        data = None
    data = data if isinstance(data, dict) else {"order": None}
    order, episodes = data.get("order", []), data.get("episodes", {})
    # An unknown format must not look like an empty queue: the watch would
    # delete its episodes.
    if not isinstance(order, list) or not isinstance(episodes, dict) or (episodes and not order) \
            or not ("order" in data or "serverModified" in data):
        log.warning("up_next: unexpected response format")
        abort(502, "unexpected response from Pocket Casts")

    page = order[offset:offset + limit]
    response = jsonify(
        total=len(order),
        order=page,
        episodes={u: {k: episodes[u].get(k) for k in ("title", "url", "podcast")}
                  for u in page if u in episodes},
    )
    response.headers["Cache-Control"] = "no-store"
    return response


@app.post("/up_next/remove")
def up_next_remove():
    check_key(403)
    token = request.headers.get("X-Pocket-Casts-Token", "")
    if not token:
        abort(400, "X-Pocket-Casts-Token is missing")
    body = request.get_json(silent=True)
    uuids = body.get("uuids") if isinstance(body, dict) else None
    if not isinstance(uuids, list) or not 1 <= len(uuids) <= MAX_REMOVE \
            or not all(isinstance(u, str) and 0 < len(u) <= 64 for u in uuids):
        abort(400, f"uuids must be a list of 1 to {MAX_REMOVE} episode uuids")
    try:
        # No redirects: the token must not go to any other host.
        r = requests.post(UP_NEXT_REMOVE_URL, json={"version": 2, "uuids": uuids},
                          headers={"Authorization": "Bearer " + token},
                          timeout=UP_NEXT_TIMEOUT_S, allow_redirects=False)
    except (requests.RequestException, UnicodeError, ValueError) as e:
        log.warning("up_next/remove: request failed: %s", type(e).__name__)
        abort(502, "could not reach Pocket Casts")
    if r.status_code == 401:
        abort(401)
    if r.status_code != 200:
        log.warning("up_next/remove: Pocket Casts returned %d", r.status_code)
        abort(502, "Pocket Casts returned an error")
    log.info("up_next/remove: %d episode(s)", len(uuids))
    response = jsonify(removed=len(uuids))
    response.headers["Cache-Control"] = "no-store"
    return response


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", "8080")))
