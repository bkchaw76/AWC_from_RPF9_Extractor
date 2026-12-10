from concurrent.futures import ThreadPoolExecutor
from io import BytesIO
from pathlib import Path
from tempfile import TemporaryDirectory
import threading
import unittest
from unittest.mock import patch

from fastapi.testclient import TestClient
from PIL import Image

from web import app as radio


class ArtworkTests(unittest.TestCase):
    key = "a" * 64
    route = f"/api/artwork/{key}"

    def setUp(self):
        self.directory = Path(self.enterContext(TemporaryDirectory()))
        self.enterContext(patch.object(radio, "art_dir", self.directory))
        self.enterContext(patch.object(radio, "AUTH_PASSWORD", ""))
        self.source = self.directory / f"{self.key}.jpg"
        Image.new("RGB", (600, 400), "navy").save(self.source, "JPEG")
        self.original = self.source.read_bytes()
        # Skip the application lifespan, which loads game assets.
        self.client = TestClient(radio.app)
        self.addCleanup(self.client.close)

    def test_original_bytes_and_cache_headers(self):
        response = self.client.get(self.route)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.content, self.original)
        self.assertEqual(response.headers["content-type"], "image/jpeg")
        self.assertEqual(response.headers["cache-control"], "private, max-age=86400")
        self.assertNotIn("x-awc-artwork-size", response.headers)
        self.assertFalse((self.directory / "variants").exists())

    def test_thumbnail_dimensions_and_cache_hit(self):
        url = self.route + "?size=240"
        response = self.client.get(url)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.headers["x-awc-artwork-size"], "240")
        self.assertEqual(response.headers["cache-control"], "private, max-age=86400")
        with Image.open(BytesIO(response.content)) as image:
            self.assertEqual(image.format, "JPEG")
            self.assertEqual(image.size, (240, 160))
            image.load()
        with patch.object(radio.Image, "open", side_effect=AssertionError("cache miss")):
            cached = self.client.get(url)
        self.assertEqual(cached.content, response.content)
        self.assertEqual(cached.headers["etag"], response.headers["etag"])
        self.assertEqual(self.source.read_bytes(), self.original)
        self.assertEqual(self.client.get(self.route).content, self.original)

    def test_invalid_keys_and_sizes(self):
        for key in ("bad", "A" * 64, "b" * 64):
            for query in ("", "?size=240"):
                with self.subTest(key=key, query=query):
                    self.assertEqual(self.client.get(f"/api/artwork/{key}{query}").status_code, 404)
        for query in ("size=", "size=0", "size=160", "size=-240", "size=abc",
                      "size=0240", "size=240&size=240"):
            with self.subTest(query=query):
                self.assertEqual(self.client.get(f"{self.route}?{query}").status_code, 422)
        self.assertFalse((self.directory / "variants").exists())

    def test_authentication_applies_to_both_urls(self):
        with patch.object(radio, "AUTH_PASSWORD", "test-password"):
            for query in ("", "?size=240"):
                response = self.client.get(self.route + query)
                self.assertEqual(response.status_code, 401)
                self.assertEqual(response.headers["cache-control"], "no-store")
                authorized = self.client.get(self.route + query,
                                             auth=(radio.AUTH_USER, "test-password"))
                self.assertEqual(authorized.status_code, 200)

    def test_concurrent_requests_share_complete_variant(self):
        barrier = threading.Barrier(8, timeout=10)

        def request():
            barrier.wait()
            return self.client.get(self.route + "?size=240")

        with patch.object(radio.Image, "open", wraps=Image.open) as open_image:
            with ThreadPoolExecutor(max_workers=8) as pool:
                responses = list(pool.map(lambda _: request(), range(8)))
            self.assertEqual(open_image.call_count, 1)

        for response in responses:
            self.assertEqual(response.status_code, 200)
            self.assertEqual(response.content, responses[0].content)
        with Image.open(BytesIO(responses[0].content)) as image:
            image.load()
            self.assertEqual(image.size, (240, 160))
        self.assertEqual(len(list((self.directory / "variants" / "240").iterdir())), 1)
        self.assertEqual(self.source.read_bytes(), self.original)
