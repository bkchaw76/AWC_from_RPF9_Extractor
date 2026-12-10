"""Now Playing text from the same programme timeline used by the mixer."""

from dataclasses import dataclass

from awc_radio import _is_show, segment_at


UNTITLED_PROGRAMMES = {
    "ad": "Advertisement",
    "news": "News Bulletin",
    "dj": "DJ Commentary",
    "jingle": "Station Jingle",
    "talk": "Talk Show",
    "announcement": "Station Announcement",
}


@dataclass(frozen=True)
class ProgrammeMetadata:
    title: str
    artist: str
    kind: str
    identity: tuple
    delay: float
    start: float
    end: float


def active_programme_items(sched, now):
    """Match the mixer, including the two preceding items that may overlap."""
    current, following = sched.items_from(now, 2)
    active = [current]
    at = current[0]
    for _ in range(2):
        previous = sched.items_from(at - .001, 1)[0]
        if previous[0] >= at:
            break
        if previous[1] > now:
            active.append(previous)
        at = previous[0]
    return following, active


def programme_kind(sched, item):
    _, _, kind, track, _, _ = item
    if kind == "song":
        return "talk" if _is_show(track) or (sched.rules or {}).get("talkradio") else kind
    if kind not in ("talk", "jingle"):
        return kind

    # Recording identities can appear in multiple pools. Refine their label
    # only when the matching categories agree.
    kinds = set()
    for category, pool in sched.pools.items():
        if not any(pool_kind == kind and candidate is track for pool_kind, candidate, _ in pool):
            continue
        if category.startswith(("dj_banter", "showintro", "showoutro")):
            kinds.add("dj")
        elif category.startswith("ident") or category in ("promo", "station_promo", "announcement"):
            kinds.add("announcement")
        else:
            kinds.add(kind)
    return kinds.pop() if len(kinds) == 1 else kind


def programme_metadata(sched, now, dj):
    following, mixed = active_programme_items(sched, now)
    current = mixed[0]
    active = [item for item in mixed if item[0] <= now < item[1]]
    boundaries = [following[0], *(item[1] for item in active)]
    if not active:
        next_start = min(current[0], following[0]) if current[0] > now else following[0]
        start = min(now, current[1])
        return ProgrammeMetadata("", "", "live", (next_start, "gap"), next_start - now, start, next_start)

    programmes = [(item, programme_kind(sched, item)) for item in active]
    item, kind = next(((item, kind) for item, kind in programmes if kind != "song"), programmes[0])
    start, end, _, track, _, _ = item
    boundaries.extend(start + part[0] for part in track.get("m", ()))
    part = segment_at(track, now - start)
    if part and (part[1] or part[2]):
        title, artist = part[1:3]
    else:
        title, artist = track.get("title", ""), track.get("artist", "")
    identity = (start, kind, part[0] if part else None)

    if kind == "song" and dj:
        for entry in active:
            for offset, line in sched.voices(entry):
                begin = entry[0] + offset
                finish = min(entry[1], begin + line[2])
                boundaries.extend((begin, finish))
                if kind == "song" and begin <= now < finish:
                    start, end, kind = begin, finish, "dj"
                    title, artist = UNTITLED_PROGRAMMES[kind], ""
                    identity = (entry[0], kind, offset)

    delay = min((boundary - now for boundary in boundaries if boundary > now), default=1.0)
    title = title or UNTITLED_PROGRAMMES.get(kind, "")
    return ProgrammeMetadata(title, artist, kind, identity, delay, start, end)
