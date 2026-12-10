import asyncio
import socket
import struct
import unittest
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
        return *self.fields[name], self.revision, 30.0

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


if __name__ == "__main__":
    unittest.main()
