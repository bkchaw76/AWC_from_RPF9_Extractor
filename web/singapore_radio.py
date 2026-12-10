"""Native external radio proxy; no transcoding."""
import time
import threading
from urllib.request import Request, urlopen
from fastapi import HTTPException
from fastapi.responses import StreamingResponse

# StreamTheWorld mount candidates; validate live availability before deployment.
MOUNTS = {
    "CLASS 95": "CLASS95AAC",
    "GOLD 905": "GOLD905AAC",
    "987": "987FMAAC",
    "Symphony 924": "SYMPHONY924AAC",
    "YES 933": "YES933AAC",
    "CAPITAL 958": "CAPITAL958FMAAC",
    "LOVE 972": "LOVE972FMAAC",
}
_lock = threading.Lock()
_now = {}
_metadata_listener = None


def set_metadata_listener(listener):
    global _metadata_listener
    _metadata_listener = listener

def catalog():
    return [{"name": name, "tracks": 0, "category": "Singapore Radio",
             "native_stream": True} for name in MOUNTS]

def now_playing(name, album_art):
    with _lock:
        title, artist, updated = _now.get(name, ("", "", 0))
    if time.monotonic() - updated > 180:
        title = artist = ""
    return {"station": name, "kind": "song" if title and artist else "live",
            "title": title or name, "artist": artist, "start": None,
            "end": None, "next_song": None,
            "artwork": album_art(title, artist) if title and artist else None}

def _metadata(name, data):
    raw = data.rstrip(b"\0").decode("utf-8", errors="replace")
    marker = "StreamTitle='"
    if marker not in raw:
        return
    value = raw.split(marker, 1)[1].split("';", 1)[0].strip()
    artist, sep, title = value.partition(" - ")
    pair = (title.strip() if sep else "", artist.strip() if sep else "")
    with _lock:
        previous = _now.get(name, ("", "", 0))
        now = time.monotonic()
        _now[name] = (*pair, now)
    listener = _metadata_listener
    if listener and (previous[:2] != pair or now - previous[2] > 180):
        listener(name)

def stream(name):
    url = "https://playerservices.streamtheworld.com/api/livestream-redirect/" + MOUNTS[name] + ".aac"
    try:
        upstream = urlopen(Request(url, headers={"Icy-MetaData": "1", "User-Agent": "AWC-Radio/1.0"}), timeout=10)
        mime = upstream.headers.get_content_type()
        interval = int(upstream.headers.get("icy-metaint", "0"))
        if mime not in ("audio/aac", "audio/aacp", "audio/mpeg", "audio/mp3") or not 0 <= interval <= 1048576:
            upstream.close()
            raise ValueError("Unsupported upstream format")
    except Exception as exc:
        raise HTTPException(502, "External radio unavailable") from exc

    def chunks():
        try:
            if not interval:
                while True:
                    data = upstream.read(4096)
                    if not data:
                        return
                    yield data
            else:
                while True:
                    remaining = interval
                    while remaining:
                        data = upstream.read(min(4096, remaining))
                        if not data:
                            return
                        remaining -= len(data)
                        yield data
                    size = upstream.read(1)
                    if not size:
                        return
                    if size[0]:
                        data = upstream.read(size[0] * 16)
                        if len(data) != size[0] * 16:
                            return
                        _metadata(name, data)
        finally:
            upstream.close()
    return StreamingResponse(chunks(), media_type=mime,
        headers={"Cache-Control": "no-store", "X-Accel-Buffering": "no"})
