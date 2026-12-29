"""Tests for icloud_purge.py with fakes: no network. Run: python3 -m unittest discover -s helper"""

import io
import json
import os
import sys
import tempfile
import unittest
from contextlib import redirect_stdout

sys.path.insert(0, os.path.dirname(__file__))
import icloud_lists as lists  # noqa: E402
import icloud_purge as purge  # noqa: E402


class FakeAsset:
    def __init__(self, asset_id, deleted=1, expunged=0):
        self.id = asset_id
        self._asset_record = {
            "recordName": f"asset-{asset_id}",
            "recordChangeTag": f"tag-{asset_id}",
            "fields": {"isDeleted": {"value": deleted}, "isExpunged": {"value": expunged}},
        }


class FakeResponse:
    def __init__(self, payload):
        self.payload = payload

    def json(self):
        return self.payload


class FakeSession:
    def __init__(self, fail_on=None, error_code=None):
        self.posts = []
        self.fail_on = fail_on
        self.error_code = error_code

    def post(self, url, data=None, headers=None):
        self.posts.append((url, json.loads(data)))
        if self.fail_on is not None and len(self.posts) == self.fail_on:
            if self.error_code:
                return FakeResponse({"records": [{"serverErrorCode": self.error_code}]})
            raise RuntimeError("boom")
        return FakeResponse({"records": [{"recordName": "x"}]})


class FakePhotos:
    service_endpoint = "https://ckdatabasews.example/database/1/com.apple.photos.cloud/production/private"
    params = {"dsid": "1"}
    zone_id = {"zoneName": "PrimarySync"}

    def __init__(self, assets, session):
        self.recently_deleted = assets
        self.session = session


class PurgeTests(unittest.TestCase):
    def make(self, ids=("A1", "A2", "A3"), **kw):
        session = FakeSession(**kw)
        return FakePhotos([FakeAsset(i) for i in ids], session), session

    def test_the_request_has_the_shape_of_icloudpds_delete_with_isExpunged(self):
        photos, session = self.make(("A1",))
        r = purge.purge(photos, [lists.id7("A1")], apply=True, sleep=lambda _: None)
        self.assertTrue(r["ok"])
        url, body = session.posts[0]
        self.assertTrue(url.endswith("/records/modify?dsid=1"))
        self.assertEqual(body["operations"][0]["operationType"], "update")
        record = body["operations"][0]["record"]
        self.assertEqual(record, {"fields": {"isExpunged": {"value": 1}}, "recordChangeTag": "tag-A1",
                                  "recordName": "asset-A1", "recordType": "CPLAsset"})
        self.assertTrue(body["atomic"])
        self.assertEqual(body["zoneID"], {"zoneName": "PrimarySync"})

    def test_without_apply_nothing_is_sent(self):
        photos, session = self.make()
        r = purge.purge(photos, [lists.id7("A1"), lists.id7("A2")], apply=False, sleep=lambda _: None)
        self.assertEqual(session.posts, [])
        self.assertEqual(len(r["planned"]), 2)
        self.assertEqual(r["purged"], [])

    def test_one_request_per_photo(self):
        photos, session = self.make()
        r = purge.purge(photos, [lists.id7(i) for i in ("A1", "A2", "A3")], apply=True, sleep=lambda _: None)
        self.assertEqual(len(session.posts), 3)
        self.assertEqual(len(r["purged"]), 3)

    def test_the_first_error_stops_everything_and_nothing_is_retried(self):
        photos, session = self.make(fail_on=2, error_code="ACCESS_DENIED")
        r = purge.purge(photos, [lists.id7(i) for i in ("A1", "A2", "A3")], apply=True, sleep=lambda _: None)
        self.assertFalse(r["ok"])
        self.assertEqual(len(session.posts), 2)  # the third was never tried, the second not repeated
        self.assertEqual(r["purged"], [lists.id7("A1")])
        self.assertEqual(r["failed"], lists.id7("A2"))

    def test_an_exception_stops_too(self):
        photos, session = self.make(fail_on=1)
        r = purge.purge(photos, [lists.id7("A1"), lists.id7("A2")], apply=True, sleep=lambda _: None)
        self.assertFalse(r["ok"])
        self.assertEqual(len(session.posts), 1)

    def test_only_photos_that_are_deleted_and_unique(self):
        session = FakeSession()
        photos = FakePhotos([FakeAsset("A1"), FakeAsset("A2", deleted=0), FakeAsset("A3", expunged=1)], session)
        r = purge.purge(photos, [lists.id7(i) for i in ("A1", "A2", "A3", "ZZ")], apply=True, sleep=lambda _: None)
        self.assertEqual(r["purged"], [lists.id7("A1")])
        self.assertEqual(len(r["skipped"]), 3)

    def test_ambiguous_id7_is_never_purged(self):
        a, b = FakeAsset("A1"), FakeAsset("A1")  # the same id7 twice
        session = FakeSession()
        r = purge.purge(FakePhotos([a, b], session), [lists.id7("A1")], apply=True, sleep=lambda _: None)
        self.assertEqual(session.posts, [])
        self.assertIn("not unique", list(r["skipped"].values())[0])

    def test_too_many_at_once_is_refused(self):
        photos, session = self.make()
        with self.assertRaises(lists.HelperError):
            purge.purge(photos, [f"id{i}" for i in range(purge.MAX_PHOTOS + 1)], apply=True, sleep=lambda _: None)

    def test_print_shape_needs_no_network(self):
        out = io.StringIO()
        args = purge.parse_args(["--print-shape"])
        with redirect_stdout(out):
            code = purge.run(args, photos_opener=lambda *a: self.fail("no session may be opened"))
        self.assertEqual(code, 0)
        self.assertIn("isExpunged", out.getvalue())

    def test_failure_backs_off_and_a_second_call_does_not_open_a_session(self):
        with tempfile.TemporaryDirectory() as d:
            ids = os.path.join(d, "ids.txt")
            open(ids, "w").write(lists.id7("A1"))
            state = os.path.join(d, "s.json")
            opened = []

            def opener(*a):
                opened.append(1)
                return FakePhotos([FakeAsset("A1")], FakeSession(fail_on=1))

            args = purge.parse_args(["--username", "u", "--ids-file", ids, "--state-file", state, "--apply"])
            out = io.StringIO()
            with redirect_stdout(out):
                self.assertEqual(purge.run(args, now=10_000, photos_opener=opener), 4)
                self.assertEqual(purge.run(args, now=10_100, photos_opener=opener), 3)
            self.assertEqual(len(opened), 1)


if __name__ == "__main__":
    unittest.main()
