"""Tests for icloud_lists.py with fakes: no network, no iCloud. Run: python3 -m unittest discover -s helper"""

import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from datetime import datetime, timezone

sys.path.insert(0, os.path.dirname(__file__))
import icloud_lists as h  # noqa: E402


class FakeAsset:
    has_asset_date = True

    def __init__(self, asset_id, name="IMG_0001.HEIC", size=100, ts=1_700_000_000):
        self.id = asset_id
        self._name = name
        self.size = size
        self.asset_date = datetime.fromtimestamp(ts, tz=timezone.utc)

    def calculate_filename(self):
        return self._name


class FakePhotos:
    def __init__(self, deleted=(), hidden=(), fail=None):
        self.recently_deleted = list(deleted)
        self.hidden = list(hidden)
        self.fail = fail
        self.reads = 0

    def __getattribute__(self, key):
        if key in ("recently_deleted", "hidden"):
            fail = object.__getattribute__(self, "fail")
            if fail:
                raise fail
        return object.__getattribute__(self, key)


class Id7Tests(unittest.TestCase):
    def test_id7_is_first_seven_characters_of_base64_of_the_id(self):
        self.assertEqual(h.id7("AbCd"), "QWJDZA=")  # same as icloudpd: base64 of the id text, cut at 7
        self.assertEqual(len(h.id7("A" * 40)), 7)


class CollectTests(unittest.TestCase):
    def test_lists_both(self):
        photos = FakePhotos([FakeAsset("A1", "IMG_1.HEIC", 5)], [FakeAsset("B1", "IMG_2.JPG", 6)])
        r = h.collect(photos, True, True, 100, sleep=lambda _: None)
        self.assertTrue(r["ok"] and r["complete"])
        self.assertEqual(r["deleted"][0]["name"], "IMG_1.HEIC")
        self.assertEqual(r["deleted"][0]["id7"], h.id7("A1"))
        self.assertEqual(r["hidden"][0]["size"], 6)
        self.assertEqual(r["hidden"][0]["date"], 1_700_000_000)

    def test_only_what_is_asked(self):
        r = h.collect(FakePhotos([FakeAsset("A1")], [FakeAsset("B1")]), False, True, 100, sleep=lambda _: None)
        self.assertNotIn("deleted", r)
        self.assertIn("hidden", r)

    def test_too_long_list_is_an_error_not_a_partial_list(self):
        photos = FakePhotos([FakeAsset(f"A{i}") for i in range(5)])
        with self.assertRaises(h.HelperError):
            h.collect(photos, True, False, 3, sleep=lambda _: None)

    def test_pauses_between_pages(self):
        pauses = []
        photos = FakePhotos([FakeAsset(f"A{i}") for i in range(250)])
        h.collect(photos, True, False, 1000, sleep=pauses.append)
        self.assertEqual(len(pauses), 2)

    def test_503_is_classified(self):
        class PyiCloudServiceUnavailableException(Exception):
            pass

        with self.assertRaises(h.HelperError) as ctx:
            h.collect(FakePhotos(fail=PyiCloudServiceUnavailableException("x")), True, True, 10)
        self.assertEqual(ctx.exception.kind, "unavailable")


class GuardTests(unittest.TestCase):
    def test_backoff_doubles_and_is_capped(self):
        state = {}
        err = h.HelperError("unavailable", "x")
        h.record_failure(state, 1000, err)
        self.assertEqual(state["blocked_until"], 1000 + 3600)
        h.record_failure(state, 1000, err)
        self.assertEqual(state["blocked_until"], 1000 + 7200)
        for _ in range(10):
            h.record_failure(state, 1000, err)
        self.assertEqual(state["blocked_until"], 1000 + 24 * 3600)

    def test_sign_in_needed_does_not_back_off(self):
        state = {}
        h.record_failure(state, 1000, h.HelperError("sign_in_needed", "x", h.EXIT_SIGN_IN))
        self.assertNotIn("blocked_until", state)

    def test_too_soon_and_blocked_are_refused(self):
        with self.assertRaises(h.HelperError):
            h.check_guard({"last_run": 1000}, 1100, 300)
        h.check_guard({"last_run": 1000}, 1400, 300)
        with self.assertRaises(h.HelperError):
            h.check_guard({"blocked_until": 5000}, 1400, 0)


class RunTests(unittest.TestCase):
    def args(self, state_file, **kw):
        base = dict(username="a@b.c", cookie_directory="~/x", state_file=state_file, min_interval=300,
                    max_items=100, no_deleted=False, no_hidden=False)
        base.update(kw)
        return type("A", (), base)()

    def run_helper(self, state_file, opener, now, **kw):
        out = io.StringIO()
        with redirect_stdout(out):
            code = h.run(self.args(state_file, **kw), now=now, photos_opener=opener)
        return code, json.loads(out.getvalue())

    def test_success_then_too_soon_does_not_open_a_session(self):
        with tempfile.TemporaryDirectory() as d:
            sf = os.path.join(d, "state.json")
            opened = []

            def opener(*a):
                opened.append(1)
                return FakePhotos([FakeAsset("A1")], [])

            code, out = self.run_helper(sf, opener, 10_000)
            self.assertEqual((code, out["ok"]), (0, True))
            code, out = self.run_helper(sf, opener, 10_100)
            self.assertEqual((code, out["error"]), (3, "backoff"))
            self.assertEqual(len(opened), 1)

    def test_failure_blocks_for_an_hour_without_network(self):
        with tempfile.TemporaryDirectory() as d:
            sf = os.path.join(d, "state.json")
            opened = []

            def failing(*a):
                opened.append(1)
                raise h.HelperError("unavailable", "503")

            code, out = self.run_helper(sf, failing, 10_000)
            self.assertEqual((code, out["error"]), (4, "unavailable"))
            code, out = self.run_helper(sf, failing, 10_000 + 3000)
            self.assertEqual((code, out["error"]), (3, "backoff"))
            self.assertEqual(len(opened), 1)
            code, out = self.run_helper(sf, failing, 10_000 + 3700)
            self.assertEqual(code, 4)
            self.assertEqual(len(opened), 2)

    def test_sign_in_needed_exit_code(self):
        with tempfile.TemporaryDirectory() as d:
            def needs(*a):
                raise h.HelperError("sign_in_needed", "no", h.EXIT_SIGN_IN)

            code, out = self.run_helper(os.path.join(d, "s.json"), needs, 10_000)
            self.assertEqual((code, out["error"]), (2, "sign_in_needed"))


class NoPasswordTests(unittest.TestCase):
    def test_source_never_reads_a_password(self):
        src = open(h.__file__, encoding="utf-8").read()
        self.assertIn("lambda: None", src)
        for word in ("keyring", "getpass", "input("):
            self.assertNotIn(word, src.replace("never asks", ""))


if __name__ == "__main__":
    unittest.main()
