import asyncio
import socket
import struct
import tempfile
import unittest
import zlib
from pathlib import Path
from unittest.mock import patch

from web import udp_metadata


class UdpMetadataTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.loop = asyncio.get_running_loop()
        self.fields = {"LOVE 972": ("一支独秀", "Show Luo 罗志祥"), "YES 933": ("News Bulletin", "")}
        self.revision = 0
        self.publisher = udp_metadata.MetadataPublisher(self.snapshot, "127.0.0.0/8")
        transport, _ = await self.loop.create_datagram_endpoint(
            lambda: self.publisher, local_addr=("127.0.0.1", 0))
        self.address = transport.get_extra_info("sockname")
        self.client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.client.setblocking(False)
        self.client.bind(("127.0.0.1", 0))

    async def asyncTearDown(self):
        self.client.close()
        await self.publisher.close()

    def snapshot(self, name):
        return *self.fields[name], self.revision, 30.0, getattr(self, "art", None)

    async def send(self, command, token, text=b""):
        await self.loop.sock_sendto(self.client, struct.pack("!4sI", command, token) + text, self.address)

    async def receive(self, timeout=1):
        data, address = await asyncio.wait_for(self.loop.sock_recvfrom(self.client, 1200), timeout)
        self.assertEqual(address, self.address)
        marker, token, seq, title_len, artist_len = struct.unpack_from("!4sIIHH", data)
        self.assertEqual(marker, b"AWM1")
        self.assertEqual(len(data), 16 + title_len + artist_len)
        title = data[16:16 + title_len].decode()
        artist = data[16 + title_len:].decode()
        return token, seq, title, artist

    async def test_changes_refresh_and_station_switch(self):
        with patch.object(udp_metadata, "REFRESH", 0.2):
            await self.send(b"AWQ1", 0xffffffff, b"LOVE 972")
            token, seq, title, artist = await self.receive()
            self.assertEqual((token, seq, title, artist), (0xffffffff, 1, *self.fields["LOVE 972"]))

            self.fields["LOVE 972"] = ("Station Jingle", "")
            self.publisher.notify("LOVE 972")
            token, seq, title, artist = await self.receive(0.15)
            self.assertEqual((token, seq, title, artist), (0xffffffff, 2, "Station Jingle", ""))

            # A periodic refresh carries the same text and a new sequence.
            refresh = await self.receive()
            self.assertEqual(refresh, (0xffffffff, 3, "Station Jingle", ""))

            self.revision += 1
            self.publisher.notify("LOVE 972")
            self.assertEqual(await self.receive(0.15), (0xffffffff, 4, "Station Jingle", ""))

            await self.send(b"AWQ1", 0, b"YES 933")
            self.assertEqual(await self.receive(), (0, 1, "News Bulletin", ""))
            await self.send(b"AWQ1", 0xffffffff, b"LOVE 972")  # Delayed old subscription.
            self.assertEqual(await self.receive(), (0, 2, "News Bulletin", ""))

            await self.send(b"AWX1", 0)
            await self.send(b"AWQ1", 0, b"YES 933")  # A delayed renew cannot reopen it.
            with self.assertRaises(asyncio.TimeoutError):
                await self.receive(0.3)

    def test_utf8_field_bound(self):
        self.assertEqual(udp_metadata.text_bytes("台" * 200).decode(), "台" * 170)

    async def receive_raw(self, timeout=1):
        data, address = await asyncio.wait_for(self.loop.sock_recvfrom(self.client, 1200), timeout)
        self.assertEqual(address, self.address)
        return data

    async def test_artwork_retries_pacing_and_metadata_priority(self):
        jpeg = b"\xff\xd8" + bytes(range(256)) * 20 + b"\xff\xd9"
        identifier = bytes(range(1, 17))
        nonce = 0x91AABBCC
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "existing.jpg"
            source.write_bytes(jpeg)
            self.art = identifier, source
            self.publisher.thumbnail = lambda path: path
            await self.send(b"AWQ2", 20, b"LOVE 972")
            data = await self.receive_raw()
            self.assertEqual(data[:4], b"AWM2")
            self.assertEqual(data[16:32], identifier)
            self.assertEqual(data[36:].decode(), "".join(self.fields["LOVE 972"]))
            # With no credits a device with an SD cache hit gets metadata only.
            with self.assertRaises(asyncio.TimeoutError):
                await self.receive_raw(0.08)

            async def request(index, token=20, image=identifier):
                await self.send(b"AWR1", token, struct.pack("!16sIB", image, nonce, index))

            async def receive_chunk(index):
                data = await self.receive_raw()
                first = udp_metadata.ART_PACKET.size
                self.assertEqual(udp_metadata.ART_PACKET.unpack(data[:first]),
                                 (b"AWA1", 20, identifier, nonce, len(jpeg), zlib.crc32(jpeg), index))
                self.assertEqual(data[first:], jpeg[index * 1024:(index + 1) * 1024])
                return self.loop.time()

            await request(0, token=19)
            await request(0, image=bytes(16))
            with self.assertRaises(asyncio.TimeoutError):
                await self.receive_raw(0.08)
            await request(5)
            first = await receive_chunk(5)  # Short final chunk requested out of order.
            await request(0)
            self.assertGreaterEqual(await receive_chunk(0) - first, 0.23)
            await request(0)  # First copy ignored, ask for the same chunk again.
            await receive_chunk(0)

            await request(1)
            self.fields["LOVE 972"] = ("News", "")
            self.art = None
            self.publisher.notify("LOVE 972")
            data = await self.receive_raw()
            self.assertEqual(data[:4], b"AWM2")
            self.assertEqual(data[16:32], bytes(16))
            self.assertEqual(data[36:], b"News")
            await self.send(b"AWQ2", 21, b"YES 933")
            await self.send(b"AWQ2", 22, b"LOVE 972")
            while True:
                data = await self.receive_raw()
                self.assertEqual(data[:4], b"AWM2")
                if struct.unpack_from("!I", data, 4)[0] == 22:
                    break
            await request(1)
            with self.assertRaises(asyncio.TimeoutError):
                await self.receive_raw(0.3)

    async def test_thumbnail_hard_limit(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "large.jpg"
            source.write_bytes(b"\xff\xd8" + bytes(udp_metadata.ART_LIMIT - 3) + b"\xff\xd9")
            self.publisher.thumbnail = lambda path: path
            self.assertIsNone(self.publisher.prepare_artwork(source))


if __name__ == "__main__":
    unittest.main()
