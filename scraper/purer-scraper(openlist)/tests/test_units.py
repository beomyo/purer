"""不联网的单元测试：URL 归一化、时长前缀、MP4 尾部长 moov 与 GOP 阈值、失败记录键。

运行：python3 -m unittest discover -s tests -t .
"""
from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from src.failures import FailureStore
from src.mp4sprite import _SampleTables, _find_tail_moov, SpriteIndex
from src.urls import _url_key, duration_from_name, same_location


class UrlKeyTest(unittest.TestCase):
    def test_host_case_and_default_port_are_the_same_location(self) -> None:
        self.assertTrue(same_location("http://Host:80/dav/a.mp4", "HTTP://host/dav/a.mp4"))
        self.assertEqual(_url_key("https://host/dav/a.mp4"), ("https", "host:443", "/dav/a.mp4"))

    def test_percent_encoding_is_decoded(self) -> None:
        self.assertEqual(
            _url_key("http://host/dav/a%20b.mp4"),
            _url_key("http://host/dav/a b.mp4"),
        )


class DurationPrefixTest(unittest.TestCase):
    def test_duration_prefixed_names(self) -> None:
        self.assertEqual(duration_from_name("00.10.00_clip.mp4"), 600.0)
        self.assertEqual(duration_from_name("01.02.03_clip.mp4"), 3723.0)

    def test_other_names_have_no_duration(self) -> None:
        self.assertIsNone(duration_from_name("clip.mp4"))
        self.assertIsNone(duration_from_name("2023.01.15_clip.mp4"))


class TailMoovTest(unittest.TestCase):
    def _moov(self, payload: bytes) -> bytes:
        import struct

        return struct.pack(">I", 8 + len(payload)) + b"moov" + payload

    def test_moov_ending_at_the_tail_is_found(self) -> None:
        tail = b"\x00" * 256 + self._moov(b"\x00" * 128)
        found = _find_tail_moov(tail)
        self.assertIsNotNone(found)
        start, size = found
        self.assertEqual(start, 256)
        self.assertEqual(size, 136)

    def test_moov_followed_by_a_long_free_box_is_rejected(self) -> None:
        # the finder only accepts a moov that ends at the file end (free/udta
        # after it may only be a few KB)
        tail = self._moov(b"\x00" * 64) + b"\x00" * (200 * 1024)
        self.assertIsNone(_find_tail_moov(tail))


class FrameSkipLimitTest(unittest.TestCase):
    @staticmethod
    def _index(syncs, stts, track_scale=90000.0) -> SpriteIndex:
        tables = _SampleTables(
            duration=100.0,
            track_duration=float(sum(count * delta for count, delta in stts)),
            track_scale=track_scale,
            sample_sizes=[1] * 10000,
            chunk_offsets=[],
            chunk_starts=[],
            first_samples=[],
            stts=stts,
            syncs=syncs,
        )
        return SpriteIndex(
            duration=100.0,
            file_size=1,
            buffer=b"",
            buffer_offset=0,
            sample_tables=tables,
        )

    def test_short_gop_keeps_the_conservative_threshold(self) -> None:
        index = self._index(list(range(0, 3000, 150)), [(3000, 900)])
        self.assertEqual(index.frame_skip_limit(), 5.0)

    def test_long_gop_widens_the_threshold(self) -> None:
        # a keyframe every 1000 samples of 900 ticks at 90 kHz: 10 s GOPs
        index = self._index(list(range(0, 10000, 1000)), [(10000, 900)])
        self.assertAlmostEqual(index.frame_skip_limit(), 15.0)

    def test_no_stss_keeps_the_default(self) -> None:
        index = self._index([], [(3000, 900)])
        self.assertEqual(index.frame_skip_limit(), 5.0)


class FailureStoreKeyTest(unittest.TestCase):
    def test_records_are_keyed_by_normalized_url(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "failed.json"
            store = FailureStore(path)
            store.record(
                "http://Host:80/dav/a%20b.mp4",
                name="a b.mp4",
                folder="http://host/dav/",
                mirror_dir="http://host/cache/dav/",
                reason="server",
                detail="",
                permanent=False,
            )
            # same location written differently (host case, encoding, port)
            self.assertTrue(store.has("http://host/dav/a b.mp4"))
            item = store.get("http://host/dav/a b.mp4")
            self.assertEqual(item["reason"], "server")
            self.assertEqual(item["url"], "http://Host:80/dav/a%20b.mp4")

            # the marker list hands back the original address for retries
            markers = store.to_markers()
            self.assertEqual(markers[0].video_url, "http://Host:80/dav/a%20b.mp4")

            store.remove("http://host/dav/a b.mp4")
            self.assertFalse(store.has("http://Host:80/dav/a%20b.mp4"))

            # the file on disk is valid JSON and no longer holds the entry
            data = json.loads(path.read_text(encoding="utf-8"))
            self.assertEqual(data["items"], {})


if __name__ == "__main__":
    unittest.main()
