"""Direct ICY listeners do not populate the proxy's station-wide snapshot."""
import asyncio
from contextlib import ExitStack
from pathlib import Path
import socket
import struct
import tempfile
import unittest
from unittest.mock import Mock, patch
import zlib

from PIL import Image
from web import app, singapore_radio
from web.udp_metadata import ART_PACKET, ART_REQUEST, MetadataPublisher, NO_ART


def packet(tag, token, data=b""):
    return struct.pack("!4sI", tag, token) + data


class SongArtwork(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.pool = Mock()
        stack.enter_context(patch.multiple(app, art_dir=self.root, art_pool=self.pool,
                                          art_pending=set(), art_misses={}, udp_artwork_status={}))
        stack.enter_context(patch.object(singapore_radio, "_now", {}))
        self.pub = MetadataPublisher(
            app.udp_now_playing, "127.0.0.0/8", lambda path: path,
            singapore_stations=singapore_radio.MOUNTS,
            cue_art=lambda *args: app.udp_album_artwork(*args, record=False))

    def cache(self, song):
        path = self.root / (app.art_key(*song) + ".jpg")
        Image.new("RGB", (160, 160), (20, 90, 220)).save(path, quality=90)
        return path.read_bytes()

    async def test_two_listeners_pending_then_cached_and_real_chunk_delivery(self):
        loop = asyncio.get_running_loop()
        pub = self.pub
        tr, _ = await loop.create_datagram_endpoint(lambda: pub, local_addr=("127.0.0.1", 0))
        self.addAsyncCleanup(pub.close)
        address = tr.get_extra_info("sockname")
        first = ("一支獨秀", "羅志祥")
        second = ("Another Song", "Other Artist")
        cached = self.cache(second)

        async def receive(sock, magic, token, song=None, available=False):
            async with asyncio.timeout(4):
                while True:
                    data, peer = await loop.sock_recvfrom(sock, 1200)
                    self.assertEqual(peer, address)
                    if not data.startswith(packet(magic, token)):
                        continue
                    if song is None:
                        return data
                    n, m = struct.unpack_from("!HH", data, 12)
                    pair = (data[36:36+n].decode(), data[36+n:].decode())
                    self.assertEqual(len(data), 36+n+m)
                    if pair == song and (data[16:32] != NO_ART) == available:
                        return data[16:32]

        async def subscribe(token, song):
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            self.addCleanup(sock.close)
            sock.setblocking(False)
            sock.sendto(packet(b"AWQ2", token, b"LOVE 972"), address)
            initial = await receive(sock, b"AWM2", token)
            self.assertEqual(initial[16:32], NO_ART)
            for i in (1, 1, 0):
                sock.sendto(packet(b"AWS1", token, bytes([i])+song[i].encode()), address)
            return sock

        a = await subscribe(10, first)
        await receive(a, b"AWM2", 10, first)
        b = await subscribe(20, second)
        id_b = await receive(b, b"AWM2", 20, second, True)
        self.pool.submit.assert_called_once_with(app.fetch_art, *first, app.art_key(*first))
        downloaded = self.cache(first)
        id_a = await receive(a, b"AWM2", 10, first, True)
        self.assertNotEqual(id_a, id_b)
        self.assertFalse(singapore_radio._now)
        self.assertFalse(app.udp_artwork_status)
        for sock, token, ident, expected in ((a, 10, id_a, downloaded), (b, 20, id_b, cached)):
            jpeg = bytearray()
            for index in range((len(expected)+1023)//1024):
                sock.sendto(ART_REQUEST.pack(b"AWR1", token, ident, 99, index), address)
                part = await receive(sock, b"AWA1", token)
                self.assertEqual(ART_PACKET.unpack_from(part),
                                 (b"AWA1", token, ident, 99, len(expected), zlib.crc32(expected), index))
                jpeg.extend(part[ART_PACKET.size:])
            self.assertEqual(jpeg, expected)
        a.sendto(packet(b"AWQ2", 11, b"CAPITAL 958"), address)
        a.sendto(packet(b"AWS1", 10, b"\0stale"), address)
        a.sendto(ART_REQUEST.pack(b"AWR1", 10, id_a, 99, 0), address)
        fallback = await receive(a, b"AWM2", 11)
        self.assertEqual(fallback[16:32], NO_ART)
        self.assertEqual(fallback[36:], b"CAPITAL 958")
        self.pool.submit.assert_called_once()

    async def test_bad_fields_lease_reordering_and_gta(self):
        pub = self.pub
        p = ("127.0.0.1", 4444)
        def send(data, peer=p):
            pub.datagram_received(data, peer)
        send(packet(b"AWQ2", 5, b"LOVE 972"), ("192.0.2.1", 4444))
        self.assertFalse(pub.peers)
        send(packet(b"AWQ2", 5, b"LOVE 972"))
        send(packet(b"AWS1", 5, b"\0other"), ("127.0.0.1", 4445))
        for bad in (b"\0", b"\0\xff", b"\0 ", b"\0a\n", b"\0a\0", b"\2a", b"\0"+b"x"*113):
            send(packet(b"AWS1", 5, bad))
        sub = pub.peers[p]
        self.assertFalse(sub.cue_title)
        send(packet(b"AWS1", 5, b"\0"+b"x"*112))
        self.assertEqual(sub.lookup, "LOVE 972")
        send(packet(b"AWS1", 5, b"\1artist"))
        send(packet(b"AWS1", 5, b"\0different"))
        send(packet(b"AWQ2", 5, b"LOVE 972"))
        self.assertEqual(sub.lookup, ("LOVE 972", "x"*112, "artist"))
        for token, tag, name in ((6, b"AWQ2", b"Non Stop Pop FM"), (7, b"AWQ1", b"LOVE 972")):
            send(packet(tag, token, name))
            send(packet(b"AWS1", token, b"\0song"))
            self.assertFalse(pub.peers[p].cue_title)
        send(packet(b"AWQ2", 8, b"CAPITAL 958"))
        send(packet(b"AWX1", 8))
        send(packet(b"AWS1", 8, b"\0song"))
        self.assertFalse(pub.peers[p].cue_title)

    async def test_bounded_pair_rate(self):
        p = ("127.0.0.1", 1234)
        for token in range(9):
            for tag, data in ((b"AWQ2", b"LOVE 972"), (b"AWS1", b"\0song"), (b"AWS1", b"\1artist")):
                self.pub.datagram_received(packet(tag, token, data), p)
            self.assertEqual(bool(self.pub.peers[p].cue_artist), token < 8)
