import asyncio
from contextlib import ExitStack
from io import BytesIO
from pathlib import Path
import socket
import struct
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

from web import app, singapore_radio
from web.udp_metadata import MetadataPublisher, NO_ART


GTA = "Non Stop Pop FM"
SG = "LOVE 972"
TITLE = "一支獨秀"
ARTIST = "羅志祥"


class UdpArtworkLookupTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        self.directory = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.submit = Mock()
        self.schedule = Mock()
        for obj, replacements in (
            (app, dict(art_dir=self.directory, art_pending=set(), art_misses={}, art_errors=set(),
                       art_pool=Mock(submit=self.submit), udp_artwork_status={}, station=Mock(return_value=(None, self.schedule)),
                       segment_at=Mock(return_value=None))),
            (singapore_radio, dict(_now={SG: (TITLE, ARTIST, time.monotonic())})),
        ):
            for name, value in replacements.items():
                stack.enter_context(patch.object(obj, name, value))
        self.programme("song")

    def programme(self, kind, title=TITLE, artist=ARTIST):
        now = time.time()
        self.schedule.items_from.return_value = (
            (now - 1, now + 60, kind, {"title": title, "artist": artist}, None, None),
            (now + 60,),
        )

    async def test_both_station_groups_publish_when_shared_search_finishes(self):
        loop = asyncio.get_running_loop()
        publisher = MetadataPublisher(app.udp_now_playing, "127.0.0.0/8")
        _, protocol = await loop.create_datagram_endpoint(lambda: publisher, local_addr=("127.0.0.1", 0))
        self.addAsyncCleanup(publisher.close)
        address = protocol.transport.get_extra_info("sockname")
        clients = {}
        for token in (1, 2):
            client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            self.addCleanup(client.close)
            client.setblocking(False)
            clients[token] = client

        async def subscribe(token, station):
            await loop.sock_sendto(clients[token], struct.pack("!4sI", b"AWQ2", token) + station.encode(), address)

        async def receive(token, with_art=False):
            async def read_until_match():
                while True:
                    data, _ = await loop.sock_recvfrom(clients[token], 1200)
                    marker, received, _, title_size, _ = struct.unpack_from("!4sIIHH", data)
                    self.assertEqual(marker, b"AWM2")
                    identifier = data[16:32]
                    if received == token and bool(identifier != NO_ART) == with_art:
                        self.assertEqual(data[36:36 + title_size].decode(), TITLE)
                        self.assertEqual(data[36 + title_size:].decode(), ARTIST)
                        return identifier
            return await asyncio.wait_for(read_until_match(), 5)

        await subscribe(1, GTA)
        self.assertEqual(await receive(1), NO_ART)
        self.submit.assert_called_once()
        await subscribe(2, SG)
        self.assertEqual(await receive(2), NO_ART)
        self.submit.assert_called_once()

        key = app.art_key(TITLE, ARTIST)
        worker, *args = self.submit.call_args.args
        self.assertEqual(args, [TITLE, ARTIST, key])
        item = {"trackName": TITLE, "artistName": ARTIST,
                "artworkUrl100": "https://is1-ssl.mzstatic.com/example/100x100bb.jpg"}
        with patch.object(app, "search_art", return_value=[item]) as search, \
                patch.object(app, "urlopen", return_value=BytesIO(b"\xff\xd8\xff\xd9")):
            worker(*args)
        self.assertEqual(search.call_args.args[1], "TW")
        self.assertFalse(app.art_pending)
        self.assertTrue((self.directory / (key + ".jpg")).is_file())

        # No additional subscription or HTTP request triggers this publication.
        singapore_id = await receive(2, with_art=True)
        self.assertEqual(await receive(1, with_art=True), singapore_id)
        self.submit.assert_called_once()

    def test_negative_cache_and_non_music(self):
        key = app.art_key(TITLE, ARTIST)
        app.udp_now_playing(GTA)
        worker, *args = self.submit.call_args.args
        with patch.object(app, "search_art", return_value=[]), \
                patch.object(app, "lookup_override_art", return_value=False), \
                patch.object(app, "fallback_art", return_value=False):
            worker(*args)
        self.assertGreater(app.art_misses[key], time.monotonic())
        self.assertIsNone(app.udp_now_playing(SG)[4])
        self.assertIsNone(app.udp_now_playing(GTA)[4])
        self.submit.assert_called_once()

        # Typed GTA programmes must use the logo even if their text has a cache entry.
        (self.directory / (key + ".jpg")).write_bytes(b"\xff\xd8\xff\xd9")
        for kind in ("ad", "news", "talk", "jingle"):
            with self.subTest(kind=kind):
                self.programme(kind)
                self.assertIsNone(app.udp_now_playing(GTA)[4])
        singapore_radio._now[SG] = ("News Bulletin", "", time.monotonic())
        self.assertIsNone(app.udp_now_playing(SG)[4])
        self.submit.assert_called_once()

    def test_untitled_programmes_use_existing_display_label(self):
        for kind in ("talk", "ad", "news", "jingle"):
            with self.subTest(kind=kind):
                self.programme(kind, title="", artist="")
                title, artist, _, _, art = app.udp_now_playing(GTA)
                self.assertEqual((title, artist, art), (kind, "", None))
        self.programme("talk", title="Ask Dr. Nita", artist="")
        self.assertEqual(app.udp_now_playing(GTA)[:2], ("Ask Dr. Nita", ""))
        self.programme("song", title="", artist="")
        self.assertEqual(app.udp_now_playing(GTA)[:2], ("", ""))
        self.submit.assert_not_called()
