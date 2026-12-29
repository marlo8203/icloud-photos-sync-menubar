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


class FakeAll:
    """The active album: iterable, with a count that can lie."""

    def __init__(self, ids, counts=None, fail_after=None, fail=None):
        self.ids = list(ids)
        self.counts = list(counts) if counts else None
        self.calls = 0
        self.fail_after = fail_after
        self.fail = fail

    def __len__(self):
        self.calls += 1
        if self.counts:
            return self.counts[min(self.calls - 1, len(self.counts) - 1)]
        return len(self.ids)

    def __iter__(self):
        for i, asset_id in enumerate(self.ids):
            if self.fail_after is not None and i >= self.fail_after:
                raise self.fail
            yield FakeAsset(asset_id)


class FakePhotosAll(FakePhotos):
    def __init__(self, all_album, **kw):
        super().__init__(**kw)
        self.all = all_album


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


class ActiveTests(unittest.TestCase):
    def test_complete_when_listed_equals_count_before_and_after(self):
        r = h.collect(FakePhotosAll(FakeAll(["A1", "A2", "A3"])), True, True, 100, sleep=lambda _: None, want_active=True)
        self.assertTrue(r["active_complete"])
        self.assertEqual(r["active"], [h.id7(x) for x in ("A1", "A2", "A3")])
        self.assertEqual(r["active_count"], 3)

    def test_count_larger_than_listed_is_refused(self):
        r = h.collect(FakePhotosAll(FakeAll(["A1", "A2"], counts=[3, 3])), True, True, 100, sleep=lambda _: None, want_active=True)
        self.assertFalse(r["active_complete"])
        self.assertNotIn("active", r)
        self.assertIn("not trusting", r["active_note"])

    def test_library_that_changes_while_read_is_refused(self):
        r = h.collect(FakePhotosAll(FakeAll(["A1", "A2"], counts=[2, 3])), True, True, 100, sleep=lambda _: None, want_active=True)
        self.assertFalse(r["active_complete"])
        self.assertNotIn("active", r)

    def test_a_list_that_stops_halfway_is_incomplete(self):
        album = FakeAll(["A1", "A2", "A3"], fail_after=1, fail=ValueError("bad page"))
        r = h.collect(FakePhotosAll(album), True, True, 100, sleep=lambda _: None, want_active=True)
        self.assertFalse(r["active_complete"])
        self.assertNotIn("active", r)

    def test_503_while_reading_stops_the_run(self):
        class PyiCloudServiceUnavailableException(Exception):
            pass

        album = FakeAll(["A1", "A2"], fail_after=1, fail=PyiCloudServiceUnavailableException("x"))
        with self.assertRaises(h.HelperError) as ctx:
            h.collect(FakePhotosAll(album), True, True, 100, sleep=lambda _: None, want_active=True)
        self.assertEqual(ctx.exception.kind, "unavailable")

    def test_too_long_library_is_incomplete(self):
        r = h.collect(FakePhotosAll(FakeAll([f"A{i}" for i in range(10)])), False, False, 100, sleep=lambda _: None,
                      want_active=True, max_active=5)
        self.assertFalse(r["active_complete"])

    def test_not_asked_unless_wanted(self):
        r = h.collect(FakePhotosAll(FakeAll(["A1"])), True, True, 100, sleep=lambda _: None)
        self.assertNotIn("active_complete", r)

    def test_pauses_between_pages(self):
        pauses = []
        h.collect(FakePhotosAll(FakeAll([f"A{i}" for i in range(250)])), False, False, 100, sleep=pauses.append, want_active=True)
        self.assertEqual(len(pauses), 2)


class DatedAsset(FakeAsset):
    pass


class FakeRecent(FakeAll):
    def __init__(self, dates):
        super().__init__([f"R{i}" for i in range(len(dates))])
        self.dates = dates
        self.yielded = 0

    def __iter__(self):
        for asset_id, ts in zip(self.ids, self.dates):
            self.yielded += 1
            yield FakeAsset(asset_id, ts=ts)


class RecentTests(unittest.TestCase):
    def test_window_of_n_newest_in_descending_order_is_usable(self):
        album = FakeRecent([1000 - i for i in range(10)])
        r = h.collect(FakePhotosAll(album), False, False, 100, sleep=lambda _: None, recent_active=4)
        self.assertTrue(r["recent_active_complete"])
        self.assertEqual([x["id"] for x in r["recent_active"]], ["R0", "R1", "R2", "R3"])
        self.assertLessEqual(album.yielded, 5)  # it stops: no pages for the rest of the library
        self.assertEqual(r["recent_active"][0]["id7"], h.id7("R0"))

    def test_unordered_window_is_rejected(self):
        r = h.collect(FakePhotosAll(FakeRecent([1000, 900, 950, 800])), False, False, 100, sleep=lambda _: None, recent_active=4)
        self.assertFalse(r["recent_active_complete"])
        self.assertNotIn("recent_active", r)

    def test_a_window_without_dates_is_rejected(self):
        r = h.collect(FakePhotosAll(FakeRecent([0, 0])), False, False, 100, sleep=lambda _: None, recent_active=2)
        self.assertFalse(r["recent_active_complete"])

    def test_library_smaller_than_the_window_is_complete(self):
        r = h.collect(FakePhotosAll(FakeRecent([30, 20, 10])), False, False, 100, sleep=lambda _: None, recent_active=300)
        self.assertTrue(r["recent_active_complete"])
        self.assertEqual(len(r["recent_active"]), 3)

    def test_503_stops_the_run(self):
        class PyiCloudServiceUnavailableException(Exception):
            pass

        album = FakeAll(["A1", "A2"], fail_after=1, fail=PyiCloudServiceUnavailableException("x"))
        with self.assertRaises(h.HelperError):
            h.collect(FakePhotosAll(album), False, False, 100, sleep=lambda _: None, recent_active=5)

    def test_not_asked_unless_wanted(self):
        r = h.collect(FakePhotosAll(FakeRecent([3, 2, 1])), True, True, 100, sleep=lambda _: None)
        self.assertNotIn("recent_active_complete", r)


class ActiveRunTests(unittest.TestCase):
    def args(self, state_file, **kw):
        base = dict(username="a@b.c", cookie_directory="~/x", state_file=state_file, min_interval=300, max_items=100,
                    no_deleted=False, no_hidden=False, active=True, active_min_interval=72000, max_active=1000)
        base.update(kw)
        return type("A", (), base)()

    def go(self, state_file, now, album=None):
        out = io.StringIO()
        with redirect_stdout(out):
            code = h.run(self.args(state_file), now=now,
                         photos_opener=lambda *a: FakePhotosAll(album or FakeAll(["A1"]), deleted=[FakeAsset("D1")]))
        return code, json.loads(out.getvalue())

    def test_whole_library_is_read_once_in_20_hours_but_the_other_lists_still_run(self):
        with tempfile.TemporaryDirectory() as d:
            sf = os.path.join(d, "s.json")
            code, first = self.go(sf, 100_000)
            self.assertTrue(first["active_complete"])
            code, second = self.go(sf, 100_000 + 400)  # past the 5 minutes, far from 20 hours
            self.assertEqual(code, 0)
            self.assertIn("deleted", second)
            self.assertNotIn("active_complete", second)
            self.assertIn("whole-library", second["active_skipped"])
            code, third = self.go(sf, 100_000 + 72_100)
            self.assertTrue(third["active_complete"])

    def test_a_failure_while_reading_blocks_the_whole_library_read_for_an_hour(self):
        with tempfile.TemporaryDirectory() as d:
            sf = os.path.join(d, "s.json")

            def failing(*a):
                raise h.HelperError("unavailable", "503")

            out = io.StringIO()
            with redirect_stdout(out):
                h.run(self.args(sf), now=200_000, photos_opener=failing)
            state = json.load(open(sf))
            self.assertEqual(state["active_blocked_until"], 200_000 + 3600)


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
