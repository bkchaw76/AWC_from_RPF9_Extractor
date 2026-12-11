import io
import socket
import threading
import time
import unittest
from email.message import Message
from unittest.mock import patch
from urllib.request import urlopen

import uvicorn
from web import app, singapore_radio


def marker(value):
    if value is None:
        return b"\0"
    text = f"StreamTitle='{value}';StreamUrl='https://example.invalid/art.jpg';".encode()
    return bytes([(len(text) + 15) // 16]) + text + b"\0" * (-len(text) % 16)


class Upstream(io.BytesIO):
    def __init__(self, interval, content, gate=None):
        super().__init__(content)
        self.headers = Message()
        self.headers["Content-Type"] = "audio/aacp"
        if interval:
            self.headers["icy-metaint"] = str(interval)
        self.gate = gate
        self.interval = interval

    def read(self, count):
        if self.gate and self.tell() >= self.interval:
            if not self.gate.wait(4):
                raise RuntimeError("concurrent listener did not connect")
        return super().read(min(count, 737))


class PositionedTextTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sock = socket.socket()
        cls.sock.bind(("127.0.0.1", 0))
        cls.url = f"http://127.0.0.1:{cls.sock.getsockname()[1]}/api/stations/"
        cls.server = uvicorn.Server(uvicorn.Config(app.app, lifespan="off", log_level="error"))
        cls.thread = threading.Thread(target=cls.server.run, kwargs={"sockets": [cls.sock]}, daemon=True)
        cls.thread.start()
        deadline = time.monotonic() + 5
        while not cls.server.started:
            if time.monotonic() > deadline:
                raise RuntimeError("test HTTP server did not start")
            time.sleep(0.01)

    @classmethod
    def tearDownClass(cls):
        cls.server.should_exit = True
        cls.thread.join(5)
        cls.sock.close()

    def open_station(self, opt_in=True):
        return urlopen(self.url + "CAPITAL%20958/stream?codec=aac" + ("&awc_icy=1" if opt_in else ""), timeout=6)

    def test_independent_audio_offsets_and_fallback_with_simultaneous_listeners(self):
        gate = threading.Event()
        # Each upstream chooses its own ICY interval and cue sequence even for
        # the same station. The second listener publishes while the first waits.
        first = Upstream(8, b"a"*8 + marker("Artist A - Song A") + b"b"*8 + marker(None)
                         + b"c"*8 + marker("") + b"d"*8 + marker("Artist A - Next Song"), gate)
        second = Upstream(11, b"z"*11 + marker("Artist B - Song B") + b"y"*11)
        with patch.object(singapore_radio, "urlopen", side_effect=[first, second]):
            with self.open_station() as a:
                try:
                    self.assertEqual(a.headers["X-AWC-ICY-Interval"], "8")
                    self.assertEqual(a.read(8), b"a"*8)
                    with self.open_station() as b:
                        self.assertEqual(b.headers["X-AWC-ICY-Interval"], "11")
                        self.assertEqual(b.read(), b"z"*11 + b"\x10\x06\x08Song BArtist B" + b"y"*11)
                finally:
                    gate.set()
                self.assertEqual(a.read(), b"\x10\x06\x08Song AArtist A" + b"b"*8 + b"\0"
                                 + b"c"*8 + b"\x02\0\0" + b"d"*8 + b"\x13\x09\x08Next SongArtist A")
        self.assertTrue(first.closed and second.closed)

    def test_legacy_raw_aac_and_reconnection_without_metadata(self):
        first = Upstream(5, b"a"*5 + marker("Someone - Old Song") + b"b"*5)
        second = Upstream(0, b"new HTTP session")
        with patch.object(singapore_radio, "urlopen", side_effect=[first, second]):
            with self.open_station(opt_in=False) as response:
                self.assertIsNone(response.headers["X-AWC-ICY-Interval"])
                self.assertEqual(response.read(), b"aaaaabbbbb")
            with self.open_station() as response:
                self.assertEqual(response.headers["X-AWC-ICY-Interval"], "0")
                self.assertEqual(response.read(), b"new HTTP session")

    def test_gta_ignores_opt_in(self):
        async def audio(name, codec, bitrate):
            self.assertEqual((name, codec, bitrate), ("Emotion 98.3", "aac", "128"))
            yield b"GTA audio"
        with patch.object(app, "station"), patch.object(app, "shared_stream", audio), \
                patch.object(singapore_radio, "urlopen") as upstream:
            with urlopen(self.url + "Emotion%2098.3/stream?codec=aac&bitrate=128&awc_icy=1", timeout=6) as response:
                self.assertIsNone(response.headers["X-AWC-ICY-Interval"])
                self.assertEqual(response.read(), b"GTA audio")
            upstream.assert_not_called()

    def test_bounded_utf8_and_no_artwork(self):
        result = singapore_radio._text_marker(("好" * 100, "界" * 100))
        self.assertEqual(result[:3], bytes((224, 111, 111)))
        self.assertEqual(result[3:].decode(), "好" * 37 + "界" * 37)
