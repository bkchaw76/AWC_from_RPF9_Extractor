"""Opt-in LAN delivery of Now Playing text, outside the audio stream."""

import asyncio
import ipaddress
import struct
from dataclasses import dataclass


LEASE = 24.0
REFRESH = 3.0
MAX_PEERS = 16
TEXT_LIMIT = 511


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


class MetadataPublisher(asyncio.DatagramProtocol):
    def __init__(self, snapshot, allowed_networks):
        self.snapshot = snapshot
        self.networks = tuple(ipaddress.IPv4Network(net.strip()) for net in allowed_networks.split(","))
        self.loop = asyncio.get_running_loop()
        self.changed = asyncio.Event()
        self.dirty = set()
        self.peers = {}
        self.transport = None
        self.task = None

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

    def datagram_received(self, data, peer):
        if not 8 <= len(data) <= 135 or data[:4] not in (b"AWQ1", b"AWX1"):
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
            return
        if subscriber and not newer(token, subscriber.token):
            return
        if subscriber is None and len(self.peers) >= MAX_PEERS:
            return
        self.peers[peer] = Subscriber(station, token, now + LEASE)
        self.changed.set()

    async def publish(self):
        cache = {}
        while True:
            self.changed.clear()
            now = self.loop.time()
            self.peers = {peer: sub for peer, sub in self.peers.copy().items() if sub.expires > now}
            dirty, self.dirty = self.dirty, set()
            stations = {sub.station for sub in self.peers.values() if sub.active}
            cache = {name: entry for name, entry in cache.items() if name in stations and name not in dirty}
            missing = tuple(name for name in stations if name not in cache or cache[name][1] <= now)
            if missing:
                updates = await asyncio.to_thread(self.read_snapshots, missing)
                now = self.loop.time()
                for name, fields, checked, delay in updates:
                    cache[name] = (fields, checked + max(0.05, delay))

            deadlines = [sub.expires for sub in self.peers.values()]
            for peer, sub in self.peers.copy().items():
                if not sub.active or sub.expires <= now or sub.station not in cache:
                    continue
                fields, deadline = cache[sub.station]
                deadlines.append(deadline)
                if fields is None:
                    continue
                if fields != sub.last or sub.next_refresh <= now:
                    title, artist, _content = fields
                    sub.sequence = (sub.sequence + 1) & 0xFFFFFFFF
                    header = struct.pack("!4sIIHH", b"AWM1", sub.token, sub.sequence, len(title), len(artist))
                    self.transport.sendto(header + title + artist, peer)
                    sub.last = fields
                    sub.next_refresh = now + REFRESH
                deadlines.append(sub.next_refresh)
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
                title, artist, content, delay = self.snapshot(name)
                fields = text_bytes(title), text_bytes(artist), content
            except (LookupError, OSError, ValueError):
                fields, delay = None, 1.0
            result.append((name, fields, checked, delay))
        return result

    async def close(self):
        if self.task:
            self.task.cancel()
            try:
                await self.task
            except asyncio.CancelledError:
                pass
        if self.transport:
            self.transport.close()
