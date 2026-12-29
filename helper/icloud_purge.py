#!/usr/bin/env python3
"""Removes photos from iCloud's "Recently Deleted" for good. THIS WRITES TO ICLOUD AND CANNOT BE UNDONE.

It is a separate tool next to the read-only `icloud_lists.py`, which stays read-only. The app starts it only
after the user confirmed the list in a window (reason: "deleted permanently on the Mac: remove from iCloud for good"),
behind its own switch, which is off by default.

UNVERIFIED: no public source documents how iCloud purges a photo. The request below follows the shape of the
request icloudpd uses to delete a photo (`delete_photo` in icloudpd/base.py: `records/modify`, one `update` of the
`CPLAsset` with its `recordChangeTag`), with the field `isExpunged` that the iCloud web client lists among the
fields of a CPLAsset (next to `isDeleted` and `dateExpunged`). Whether the server accepts it, and whether that
purges the photo, has NOT been tested against iCloud. Use `--print-shape` to see the exact request.

Safety:
* Without `--apply` nothing is sent: the tool only reads Recently Deleted (like icloud_lists.py) and prints the
  requests it WOULD send. With `--print-shape` it does not even use the network.
* Only photos that are in Recently Deleted (`isDeleted` is 1) and whose id7 matches exactly one of them.
* One request per photo, no retries, a pause between them, the first error stops everything.
* The saved session only (never a password), its own back-off after an error.

Prints one JSON document. Exit codes: 0 ok, 2 sign-in needed, 3 refused locally, 4 failure.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from typing import Any, Callable, Dict, List

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import icloud_lists as lists  # noqa: E402

MAX_PHOTOS = 50
PAUSE = 1.0
PREFIX = "purge_"
MIN_INTERVAL = 60


def build_modify(asset_record: Dict[str, Any], zone_id: Dict[str, Any]) -> Dict[str, Any]:
    """The body of the one request for one photo."""
    return {
        "atomic": True,
        "desiredKeys": ["isDeleted", "isExpunged"],
        "operations": [
            {
                "operationType": "update",
                "record": {
                    "fields": {"isExpunged": {"value": 1}},
                    "recordChangeTag": asset_record["recordChangeTag"],
                    "recordName": asset_record["recordName"],
                    "recordType": "CPLAsset",
                },
            }
        ],
        "zoneID": zone_id,
    }


def find_targets(album: Any, wanted: List[str]) -> Dict[str, Any]:
    """Reads Recently Deleted and picks, for every wanted id7, exactly one photo that really is deleted."""
    by_id7: Dict[str, List[Any]] = {}
    for asset in album:
        by_id7.setdefault(lists.id7(asset.id), []).append(asset)
    found: Dict[str, Any] = {}
    problems: Dict[str, str] = {}
    for want in wanted:
        candidates = by_id7.get(want, [])
        if len(candidates) != 1:
            problems[want] = "not in Recently Deleted" if not candidates else "id7 is not unique"
            continue
        fields = candidates[0]._asset_record.get("fields", {})
        if int(fields.get("isDeleted", {}).get("value", 0) or 0) != 1:
            problems[want] = "is not marked deleted"
        elif int(fields.get("isExpunged", {}).get("value", 0) or 0) == 1:
            problems[want] = "already purged"
        else:
            found[want] = candidates[0]
    return {"found": found, "problems": problems}


def purge(photos: Any, wanted: List[str], apply: bool, sleep: Callable[[float], None] = time.sleep) -> Dict[str, Any]:
    if len(wanted) > MAX_PHOTOS:
        raise lists.HelperError("other", f"More than {MAX_PHOTOS} photos at once; refusing.")
    picked = find_targets(photos.recently_deleted, wanted)
    result: Dict[str, Any] = {"version": 1, "ok": True, "applied": apply, "purged": [], "skipped": picked["problems"], "planned": []}
    url = f"{photos.service_endpoint}/records/modify?" + __import__("urllib.parse", fromlist=["urlencode"]).urlencode(photos.params)
    for want, asset in picked["found"].items():
        body = build_modify(asset._asset_record, photos.zone_id)
        result["planned"].append({"id7": want, "url_path": "/records/modify", "body": body})
        if not apply:
            continue
        try:
            response = photos.session.post(url, data=json.dumps(body), headers={"Content-type": "application/json"})
            records = response.json().get("records", [])
            errors = [r.get("serverErrorCode") for r in records if r.get("serverErrorCode")]
            if errors:
                raise lists.HelperError("other", f"iCloud refused: {errors[0]}")
        except Exception as error:  # first error stops everything, no retry
            err = lists.classify(error)
            result.update(ok=False, error=err.kind, message=err.message, failed=want)
            return result
        result["purged"].append(want)
        sleep(PAUSE)
    return result


def shape_example() -> Dict[str, Any]:
    record = {"recordName": "<CPLAsset record name>", "recordChangeTag": "<its recordChangeTag>"}
    return {"POST": "<ckdatabasews photos endpoint>/records/modify?<session params>", "body": build_modify(record, {"zoneName": "PrimarySync"})}


def run(args: argparse.Namespace, now: float | None = None, photos_opener: Callable[..., Any] = lists.open_photos) -> int:
    if args.print_shape:
        print(json.dumps(shape_example(), indent=2))
        return 0
    now = time.time() if now is None else now
    state = lists.load_state(args.state_file)
    try:
        ids = [line.strip() for line in open(args.ids_file, encoding="utf-8").read().split() if line.strip()]
        lists.check_guard(state, now, MIN_INTERVAL, PREFIX)
        lists.record_attempt(state, now, PREFIX)
        lists.save_state(args.state_file, state)
        photos = photos_opener(args.username, os.path.expanduser(args.cookie_directory))
        result = purge(photos, ids, args.apply)
        if result["ok"]:
            lists.record_success(state, PREFIX)
        else:
            lists.record_failure(state, now, lists.HelperError(result.get("error", "other"), result.get("message", "")), PREFIX)
        lists.save_state(args.state_file, state)
        print(json.dumps(result))
        return lists.EXIT_OK if result["ok"] else lists.EXIT_FAILED
    except Exception as raw:
        error = lists.classify(raw)
        if error.kind != "backoff":
            lists.record_failure(state, now, error, PREFIX)
            lists.save_state(args.state_file, state)
        print(json.dumps({"version": 1, "ok": False, "error": error.kind, "message": error.message}))
        return error.exit_code


def parse_args(argv: List[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Purge photos from iCloud's Recently Deleted (WRITES, irreversible).")
    parser.add_argument("--username")
    parser.add_argument("--cookie-directory", default="~/.pyicloud")
    parser.add_argument("--state-file")
    parser.add_argument("--ids-file", help="a file with the id7 of the photos, one per line")
    parser.add_argument("--apply", action="store_true", help="really send the requests (without it only a plan is printed)")
    parser.add_argument("--print-shape", action="store_true", help="print the request and exit, no network")
    args = parser.parse_args(argv)
    if not args.print_shape and not (args.username and args.ids_file):
        parser.error("--username and --ids-file are needed")
    return args


if __name__ == "__main__":
    sys.exit(run(parse_args()))
