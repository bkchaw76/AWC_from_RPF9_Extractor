import asyncio
import base64
import struct
import unittest
import zlib
from unittest.mock import AsyncMock, Mock, patch

from fastapi import Request, Response

from web import app, udp_metadata


PEERS = [("192.168.8.23", 41000), ("192.168.30.23", 41000),
         ("192.168.40.23", 41000), ("192.168.40.23", 51000)]
OUTSIDE = ["192.168.9.23", "192.168.31.23", "192.168.41.23", "10.0.0.23", "203.0.113.9"]


class LanAccess(unittest.IsolatedAsyncioTestCase):
    async def status(self, ip, path="/api/stations", headers=None):
        fields = {"host": "192.168.8.8:8088", **(headers or {})}
        request = Request({"type": "http", "method": "GET", "path": path,
                           "client": (ip, 41000), "scheme": "http",
                           "headers": [(k.encode(), v.encode()) for k, v in fields.items()]})
        response = await app.remote_auth(request, AsyncMock(return_value=Response(status_code=204)))
        return response.status_code

    async def test_radio_lan_and_remote_auth(self):
        for password in ("", "test-only"):
            with patch.object(app, "AUTH_PASSWORD", password):
                denied = 401 if password else 403
                for ip, _ in PEERS:
                    for path in ("/api/stations", "/api/stations/LOVE 972/now",
                                 "/api/stations/Emotion 98.3/stream", "/api/stations/CAPITAL 958/stream"):
                        self.assertEqual(await self.status(ip, path), 204)
                for ip in OUTSIDE + ["::ffff:192.168.8.23"]:
                    self.assertEqual(await self.status(ip), denied)
                for header in ("forwarded", "x-forwarded-for", "x-awc-remote"):
                    self.assertEqual(await self.status(PEERS[0][0], headers={header: "192.168.8.1"}), denied)
                if password:
                    self.assertEqual(await self.status(PEERS[0][0], headers={"host": "public.invalid"}), 401)
                    auth = base64.b64encode(f"{app.AUTH_USER}:{password}".encode()).decode()
                    self.assertEqual(await self.status(OUTSIDE[0], headers={"authorization": "Basic " + auth}), 204)

    async def test_udp_source_tuple_and_artwork(self):
        image_id = bytes(range(16))
        jpeg = b"\xff\xd8test\xff\xd9"
        publisher = udp_metadata.MetadataPublisher(
            lambda _: ("Title", "Artist", 1, 30, (image_id, None)),
            app.DEFAULT_LAN_CIDRS, lambda path: path)
        publisher.images[image_id] = (jpeg, zlib.crc32(jpeg))
        packets = asyncio.Queue()
        transport = Mock()
        transport.sendto.side_effect = lambda data, peer: packets.put_nowait((data, peer))
        publisher.connection_made(transport)
        self.addAsyncCleanup(publisher.close)
        for ip in OUTSIDE:
            publisher.datagram_received(struct.pack("!4sI", b"AWQ2", 1) + b"LOVE 972", (ip, 41000))
        self.assertFalse(publisher.peers)
        for token, peer in enumerate(PEERS, 1):
            for command, reply in ((b"AWQ1", b"AWM1"), (b"AWQ2", b"AWM2")):
                publisher.datagram_received(struct.pack("!4sI", command, token) + b"LOVE 972", peer)
                data, target = await asyncio.wait_for(packets.get(), 1)
                self.assertEqual((data[:4], target), (reply, peer))
            request = udp_metadata.ART_REQUEST.pack(b"AWR1", token, image_id, 42, 0)
            publisher.datagram_received(request, (peer[0], 55000))
            self.assertIsNone(publisher.peers[peer].credit)
            publisher.datagram_received(request, peer)
            data, target = await asyncio.wait_for(packets.get(), 2)
            self.assertEqual((data[:4], target, data[udp_metadata.ART_PACKET.size:]), (b"AWA1", peer, jpeg))
        self.assertEqual(set(publisher.peers), set(PEERS))
