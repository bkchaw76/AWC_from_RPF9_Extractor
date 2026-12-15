"""Opt-in LAN delivery of Now Playing text, outside the audio stream."""

import asyncio
import ipaddress
import logging
import struct
import zlib
from collections import OrderedDict
from dataclasses import dataclass


LEASE = 24.0
REFRESH = 3.0
MAX_PEERS = 16
TEXT_LIMIT = 511
ART_CHUNK = 1024
ART_LIMIT = 24 * ART_CHUNK
ART_INTERVAL = 0.25
NO_ART = bytes(16)
ART_REQUEST = struct.Struct("!4sI16sIB")
ART_PACKET = struct.Struct("!4sI16sIHIB")
LOG = logging.getLogger(__name__)


def newer(value, previous):
    return 0 < ((value - previous) & 0xFFFFFFFF) < 0x80000000


def text_bytes(value):
    if not isinstance(value, str):
        return b""
    return value.encode("utf-8")[:TEXT_LIMIT].decode("utf-8", errors="ignore").encode("utf-8")


@dataclass
class Subscriber:
    station: str
    token: int
    expires: float
    sequence: int = 0
    next_refresh: float = 0.0
    last: tuple | None = None
    active: bool = True
    artwork: bool = False
    credit: tuple | None = None
    track: int = 0
    # Only the subscriber that sent this playback token sees the override.
    cue_title: str = ""
    cue_artist: str = ""

    @property
    def lookup(self):
        if self.cue_title and self.cue_artist:
            return self.station, self.cue_title, self.cue_artist
        return self.station


class MetadataPublisher(asyncio.DatagramProtocol):
    def __init__(self, snapshot, allowed_networks, thumbnail=None, *,
                 singapore_stations=(), cue_art=None):
        self.singapore_stations = frozenset(singapore_stations)
        self.cue_art = cue_art
        self.cue_times = OrderedDict()
        self.snapshot = snapshot
        self.networks = tuple(ipaddress.IPv4Network(net.strip()) for net in allowed_networks.split(","))
        self.loop = asyncio.get_running_loop()
        self.changed = asyncio.Event()
        self.dirty = set()
        self.peers = {}
        self.transport = None
        self.task = None
        self.thumbnail = thumbnail
        self.images = OrderedDict()
        self.preparing = None
        self.next_chunk = 0.0

    def connection_made(self, transport):
        self.transport = transport
        self.task = self.loop.create_task(self.publish())

    def notify(self, station):
        # ICY metadata arrives on the stream generator's worker thread.
        try:
            self.loop.call_soon_threadsafe(self.invalidate, station)
        except RuntimeError:
            if not self.loop.is_closed():
                raise

    def invalidate(self, station):
        self.dirty.add(station)
        self.changed.set()

    def playback_field(self, data, peer, sub, token, now):
        # AWS1, current subscription token, field (0 title / 1 artist), UTF-8.
        # Fit both .56 fields without raising the existing 135-byte UDP limit.
        if (not self.cue_art or not sub or not sub.active or not sub.artwork
                or sub.token != token or sub.station not in self.singapore_stations
                or not 10 <= len(data) <= 121 or data[8] > 1):
            return
        field = "cue_artist" if data[8] else "cue_title"
        if getattr(sub, field):
            return  # immutable per token, including delayed duplicates
        try:
            value = data[9:].decode("utf-8")
        except UnicodeDecodeError:
            return
        if not value.strip() or any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in value):
            return
        if sub.cue_artist or sub.cue_title:
            # Limit client-triggered searches independently of the eight-job
            # shared lookup pool. Renewal and retransmit never consume a slot.
            ip = peer[0]
            times = [t for t in self.cue_times.get(ip, ()) if now - t < 10]
            if len(times) >= 8:
                return
            self.cue_times[ip] = times + [now]
            self.cue_times.move_to_end(ip)
            if len(self.cue_times) > MAX_PEERS:
                self.cue_times.popitem(last=False)
            sub.last = sub.credit = None
            sub.next_refresh = 0.0
            self.changed.set()
        setattr(sub, field, value)

    def datagram_received(self, data, peer):
        if not 8 <= len(data) <= 135 or data[:4] not in (b"AWQ1", b"AWQ2", b"AWX1", b"AWR1", b"AWS1"):
            return
        address = ipaddress.IPv4Address(peer[0])
        if address.is_multicast or not any(address in net for net in self.networks):
            return
        token, = struct.unpack_from("!I", data, 4)
        now = self.loop.time()
        subscriber = self.peers.get(peer)
        if subscriber and subscriber.expires <= now:
            del self.peers[peer]
            subscriber = None
        if data[:4] == b"AWS1":
            self.playback_field(data, peer, subscriber, token, now)
            return
        if data[:4] == b"AWR1":
            if len(data) == ART_REQUEST.size and subscriber and subscriber.active and subscriber.artwork:
                _, _, identifier, nonce, index = ART_REQUEST.unpack(data)
                if (token == subscriber.token and index < ART_LIMIT // ART_CHUNK and
                        subscriber.last and subscriber.last[3] and identifier == subscriber.last[3][0]):
                    subscriber.credit = (identifier, nonce, index)
                    self.changed.set()
            return
        if data[:4] == b"AWX1":
            if len(data) == 8 and subscriber and subscriber.token == token:
                subscriber.active = False
                subscriber.expires = now + LEASE
                self.changed.set()
            return
        try:
            station = data[8:].decode("utf-8")
        except UnicodeDecodeError:
            return
        if not station or "\0" in station:
            return
        if subscriber and token == subscriber.token:
            if subscriber.active and station == subscriber.station:
                subscriber.expires = now + LEASE
                if data[:4] == b"AWQ2" and not subscriber.artwork:
                    subscriber.artwork = True
                    subscriber.next_refresh = 0.0
                    self.changed.set()
            return
        if subscriber and not newer(token, subscriber.token):
            return
        if subscriber is None and len(self.peers) >= MAX_PEERS:
            return
        self.peers[peer] = Subscriber(station, token, now + LEASE, artwork=data[:4] == b"AWQ2")
        self.changed.set()

    async def publish(self):
        cache = {}
        while True:
            self.changed.clear()
            now = self.loop.time()
            self.peers = {peer: sub for peer, sub in self.peers.copy().items() if sub.expires > now}
            dirty, self.dirty = self.dirty, set()
            stations = {sub.lookup for sub in self.peers.values() if sub.active}
            cache = {name: entry for name, entry in cache.items() if name in stations and name not in dirty}
            missing = tuple(name for name in stations if name not in cache or cache[name][1] <= now)
            if missing:
                updates = await asyncio.to_thread(self.read_snapshots, missing)
                now = self.loop.time()
                for name, fields, checked, delay in updates:
                    cache[name] = (fields, checked + max(0.05, delay))

            deadlines = [sub.expires for sub in self.peers.values()]
            for peer, sub in self.peers.copy().items():
                if not sub.active or sub.expires <= now or sub.lookup not in cache:
                    continue
                fields, deadline = cache[sub.lookup]
                deadlines.append(deadline)
                if fields is None:
                    continue
                changed = sub.last is None or (fields != sub.last if sub.artwork else fields[:3] != sub.last[:3])
                if changed or sub.next_refresh <= now:
                    title, artist, _content, art = fields
                    if changed:
                        sub.credit = None
                        sub.track = (sub.track + 1) & 0xFFFFFFFF
                    sub.sequence = (sub.sequence + 1) & 0xFFFFFFFF
                    header = struct.pack("!4sIIHH", b"AWM2" if sub.artwork else b"AWM1",
                                         sub.token, sub.sequence, len(title), len(artist))
                    if sub.artwork:
                        header += (art[0] if art else NO_ART) + struct.pack("!I", sub.track)
                    self.transport.sendto(header + title + artist, peer)
                    if sub.artwork and art and (sub.last is None or art != sub.last[3]):
                        print(f"[ART UDP] published station={sub.station!r} id={art[0].hex()} peer={peer}", flush=True)
                    sub.last = fields
                    sub.next_refresh = now + REFRESH
                deadlines.append(sub.next_refresh)
            self.service_artwork(now, deadlines)
            try:
                if deadlines:
                    await asyncio.wait_for(self.changed.wait(), max(0.01, min(deadlines) - self.loop.time()))
                else:
                    await self.changed.wait()
            except asyncio.TimeoutError:
                pass

    def read_snapshots(self, stations):
        result = []
        for name in stations:
            checked = self.loop.time()
            try:
                if isinstance(name, tuple):
                    # Never change singapore_radio._now or the station-wide
                    # snapshot. This work runs on the existing snapshot worker.
                    station, title, artist = name
                    content, delay = None, 1.0
                    art = [self.cue_art(station, title, artist)]
                else:
                    title, artist, content, delay, *art = self.snapshot(name)
                fields = text_bytes(title), text_bytes(artist), content, art[0] if art else None
            except (LookupError, OSError, ValueError):
                fields, delay = None, 1.0
            result.append((name, fields, checked, delay))
        return result

    def prepare_artwork(self, source):
        try:
            path = self.thumbnail(source)
            with path.open("rb") as file:
                data = file.read(ART_LIMIT + 1)
            if 4 <= len(data) <= ART_LIMIT and data.startswith(b"\xff\xd8") and data.endswith(b"\xff\xd9"):
                return data, zlib.crc32(data)
        except Exception:
            LOG.exception("Unable to prepare Core2 artwork thumbnail")
        return None

    def service_artwork(self, now, deadlines):
        if self.preparing and self.preparing[1].done():
            identifier, task = self.preparing
            self.preparing = None
            self.images[identifier] = task.result()
            if len(self.images) > 8:
                self.images.popitem(last=False)
        if not self.thumbnail:
            return
        for peer, sub in self.peers.copy().items():
            if not sub.credit or not sub.active or sub.expires <= now:
                continue
            identifier, nonce, index = sub.credit
            if identifier not in self.images:
                if self.preparing is None:
                    task = self.loop.create_task(asyncio.to_thread(self.prepare_artwork, sub.last[3][1]))
                    task.add_done_callback(lambda _: self.changed.set())
                    self.preparing = identifier, task
                continue
            if now < self.next_chunk:
                deadlines.append(self.next_chunk)
                continue
            sub.credit = None
            image = self.images[identifier]
            if image is None:
                continue
            self.images.move_to_end(identifier)
            data, crc = image
            chunk = data[index * ART_CHUNK:(index + 1) * ART_CHUNK]
            if chunk:
                packet = ART_PACKET.pack(b"AWA1", sub.token, identifier, nonce, len(data), crc, index)
                self.transport.sendto(packet + chunk, peer)
                self.next_chunk = now + ART_INTERVAL

    async def close(self):
        if self.task:
            self.task.cancel()
            try:
                await self.task
            except asyncio.CancelledError:
                pass
        if self.preparing:
            await self.preparing[1]
        if self.transport:
            self.transport.close()
