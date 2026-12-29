#!/usr/bin/env python3
"""Read-only list of what is in iCloud Photos "Recently Deleted" and "Hidden".

Used by the Photos Sync menu bar app. It runs with the Python of the installed icloudpd and with the
icloudpd sources the app carries (PYTHONPATH), and prints ONE JSON document on stdout:

  {"version": 1, "ok": true, "complete": true, "generated": 1766930000,
   "deleted": [{"id": "...", "id7": "AbCdEfG", "name": "IMG_0001.HEIC", "size": 123, "date": 1766000000}],
   "hidden":  [...]}
  {"version": 1, "ok": false, "error": "sign_in_needed" | "unavailable" | "connection" | "backoff" | "other",
   "message": "..."}

It never changes anything in iCloud and it is careful with Apple's servers:

* It only reuses the session that icloudpd saved (cookie directory, default ~/.pyicloud). It NEVER asks for or
  uses a password: when the session is no longer valid it stops with "sign_in_needed" after one request.
* It makes no retries. Any error (HTTP 503, network, API) ends the run at once; the next run is refused locally
  (no network at all) until a back-off period is over: 1 h after the first failure, doubling up to 24 h.
* Runs closer together than --min-interval seconds are refused locally.
* Pages are read one after the other with a short pause, and the number of photos is capped (--max-items); a list
  that was not read to its end is never reported ("complete" is only true when the end was reached).

Exit codes: 0 ok, 2 sign-in needed, 3 refused locally (back-off or too soon), 4 any other failure.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import sys
import time
from typing import Any, Callable, Dict, Iterable, List

VERSION = 1
EXIT_OK, EXIT_SIGN_IN, EXIT_BACKOFF, EXIT_FAILED = 0, 2, 3, 4

DEFAULT_MIN_INTERVAL = 300  # seconds between two runs
BACKOFF_FIRST = 3600  # after the first failure
BACKOFF_MAX = 24 * 3600
PAGE_SIZE = 100  # photos per request in pyicloud_ipd
PAGE_PAUSE = 0.3  # seconds between two pages
DEFAULT_MAX_ITEMS = 20000
DEFAULT_ACTIVE_MIN_INTERVAL = 7 * 24 * 3600  # the whole library is read at most once a week
DEFAULT_RECENT_ACTIVE = 300
DEFAULT_MAX_ACTIVE = 60000


class HelperError(Exception):
    def __init__(self, kind: str, message: str, exit_code: int = EXIT_FAILED):
        super().__init__(message)
        self.kind = kind
        self.message = message
        self.exit_code = exit_code


def id7(asset_id: str) -> str:
    """The 7 characters icloudpd's file match policy `name-id7` appends to the file name."""
    return base64.b64encode(asset_id.encode("utf-8")).decode("ascii")[0:7]


# ---- local guard against asking Apple too often ----------------------------------------------------------


def load_state(path: str | None) -> Dict[str, Any]:
    if not path:
        return {}
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def save_state(path: str | None, state: Dict[str, Any]) -> None:
    if not path:
        return
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(state, handle)
    os.replace(tmp, path)


def check_guard(state: Dict[str, Any], now: float, min_interval: float, prefix: str = "") -> None:
    """Raises HelperError('backoff') when Apple must not be asked yet. No network is used for this.
    `prefix` ("active_") selects the separate guard of the whole-library read."""
    blocked_until = float(state.get(prefix + "blocked_until", 0) or 0)
    if blocked_until > now:
        wait = int(blocked_until - now)
        raise HelperError(
            "backoff",
            f"Not asking iCloud for {wait // 60} more minutes, after the last problem "
            f"({state.get(prefix + 'last_error', 'unknown')}).",
            EXIT_BACKOFF,
        )
    last_run = float(state.get(prefix + "last_run", 0) or 0)
    if min_interval > 0 and now - last_run < min_interval:
        raise HelperError(
            "backoff",
            f"The last {'whole-library ' if prefix else ''}run was {int(now - last_run)} seconds ago; not asking iCloud again so soon.",
            EXIT_BACKOFF,
        )


def record_attempt(state: Dict[str, Any], now: float, prefix: str = "") -> None:
    state[prefix + "last_run"] = now


def record_success(state: Dict[str, Any], prefix: str = "") -> None:
    state[prefix + "failures"] = 0
    state[prefix + "blocked_until"] = 0
    state.pop(prefix + "last_error", None)


def record_failure(state: Dict[str, Any], now: float, error: HelperError, prefix: str = "") -> None:
    # a session that needs a new sign-in is not a sign that Apple is unhappy: the app asks the user to sign in
    # and the helper costs one request. Everything else backs off.
    if error.kind == "sign_in_needed":
        state[prefix + "last_error"] = error.kind
        return
    failures = int(state.get(prefix + "failures", 0) or 0) + 1
    state[prefix + "failures"] = failures
    state[prefix + "last_error"] = error.kind
    state[prefix + "blocked_until"] = now + min(BACKOFF_FIRST * (2 ** (failures - 1)), BACKOFF_MAX)


# ---- talking to iCloud -----------------------------------------------------------------------------------


def open_photos(username: str, cookie_directory: str, domain: str = "com") -> Any:
    """The Photos service of the saved session. Never gets a password."""
    try:
        from pyicloud_ipd.base import PyiCloudService
        from pyicloud_ipd.exceptions import (
            PyiCloudConnectionErrorException,
            PyiCloudConnectionException,
            PyiCloudFailedLoginException,
            PyiCloudServiceUnavailableException,
        )
    except ImportError as error:
        raise HelperError("other", f"icloudpd's library is not available: {error}")

    try:
        # the password provider gives nothing: a missing or expired session ends in PyiCloudFailedLoginException
        # after one validation request, before any sign-in request is made
        service = PyiCloudService(domain, username, lambda: None, None, cookie_directory=cookie_directory)
    except PyiCloudFailedLoginException as error:
        raise HelperError("sign_in_needed", f"The saved iCloud session is not valid any more ({error}).", EXIT_SIGN_IN)
    except PyiCloudServiceUnavailableException as error:
        raise HelperError("unavailable", f"iCloud refused the request (503): {error}")
    except (PyiCloudConnectionErrorException, PyiCloudConnectionException) as error:
        raise HelperError("connection", f"Cannot reach iCloud: {error}")
    try:
        if getattr(service, "requires_2fa", False) or getattr(service, "requires_2sa", False):
            raise HelperError("sign_in_needed", "iCloud asks for a new verification code.", EXIT_SIGN_IN)
        return service.photos
    except HelperError:
        raise
    except PyiCloudServiceUnavailableException as error:
        raise HelperError("unavailable", f"iCloud refused the request (503): {error}")
    except (PyiCloudConnectionErrorException, PyiCloudConnectionException) as error:
        raise HelperError("connection", f"Cannot reach iCloud: {error}")


def describe(asset: Any) -> Dict[str, Any]:
    """The facts the app needs to find the local file and the photo in Photos."""
    asset_id = asset.id
    try:
        name = asset.calculate_filename()
    except Exception:  # an unreadable name must not stop the whole list
        name = None
    try:
        size = int(asset.size)
    except Exception:
        size = 0
    try:
        date = int(asset.asset_date.timestamp()) if getattr(asset, "has_asset_date", True) else 0
    except Exception:
        date = 0
    return {"id": asset_id, "id7": id7(asset_id), "name": name or "", "size": size, "date": date}


def read_album(album: Iterable[Any], max_items: int, sleep: Callable[[float], None] = time.sleep) -> List[Dict[str, Any]]:
    """Reads a whole album, page after page. Raises HelperError('other') when it is longer than max_items."""
    items: List[Dict[str, Any]] = []
    for asset in album:
        if len(items) >= max_items:
            raise HelperError("other", f"More than {max_items} photos in a list; not reading further.")
        items.append(describe(asset))
        if len(items) % PAGE_SIZE == 0:
            sleep(PAGE_PAUSE)
    return items


def read_active(album: Any, max_items: int, sleep: Callable[[float], None] = time.sleep) -> Dict[str, Any]:
    """Reads the whole active library (no Hidden, no Recently Deleted) and keeps only the id7 of every photo.

    `active_complete` is true only when the listing reached its end AND the number of photos listed equals the
    number iCloud reports before and after reading. iCloud sometimes counts more than it lists (icloudpd issues
    #1523, #1562, #1572): then the list is NOT given, because a photo missing from it would look deleted."""
    result: Dict[str, Any] = {"active_complete": False}
    try:
        before = int(len(album))
    except Exception as error:
        raise classify(error)
    ids: List[str] = []
    try:
        for asset in album:
            if len(ids) >= max_items:
                result["active_note"] = f"More than {max_items} photos; not reading further."
                result["active_count"] = before
                return result
            ids.append(id7(asset.id))
            if len(ids) % PAGE_SIZE == 0:
                sleep(PAGE_PAUSE)
        after = int(len(album))
    except Exception as error:
        err = classify(error)
        if err.kind in ("unavailable", "connection", "sign_in_needed"):
            raise err
        result["active_note"] = err.message
        result["active_count"] = before
        return result
    result["active_count"] = before
    result["active_listed"] = len(ids)
    if before != after:
        result["active_note"] = f"The library changed while it was read ({before} then {after} photos)."
    elif len(ids) != before:
        result["active_note"] = f"iCloud counts {before} photos but listed {len(ids)}; not trusting the list."
    else:
        result["active"] = ids
        result["active_complete"] = True
    return result


def read_recent_active(album: Any, n: int, sleep: Callable[[float], None] = time.sleep) -> Dict[str, Any]:
    """The newest `n` photos of the active library (id, id7, date), newest first, in the same run as the other lists.

    The window is reported usable (`recent_active_complete`) only when its dates are in descending order and it is
    complete: either `n` photos were read, or the library ended earlier. It reads ceil(n / 100) pages and stops."""
    result: Dict[str, Any] = {"recent_active_complete": False, "recent_active_n": n}
    items: List[Dict[str, Any]] = []
    exhausted = True
    try:
        for asset in album:
            if len(items) >= n:
                exhausted = False
                break
            try:
                date = int(asset.asset_date.timestamp()) if getattr(asset, "has_asset_date", True) else 0
            except Exception:
                date = 0
            items.append({"id": asset.id, "id7": id7(asset.id), "date": date})
            if len(items) % PAGE_SIZE == 0:
                sleep(PAGE_PAUSE)
    except Exception as error:
        err = classify(error)
        if err.kind in ("unavailable", "connection", "sign_in_needed"):
            raise err
        result["recent_active_note"] = err.message
        return result
    dates = [item["date"] for item in items]
    if not items:
        result["recent_active_note"] = "The active library is empty."
    elif any(d <= 0 for d in dates) or any(a < b for a, b in zip(dates, dates[1:])):
        result["recent_active_note"] = "The newest photos are not in descending date order; the window is not used."
    else:
        result["recent_active"] = items
        result["recent_active_complete"] = True
    return result


def classify(error: Exception) -> HelperError:
    """Turns any exception raised while reading into a HelperError."""
    if isinstance(error, HelperError):
        return error
    name = type(error).__name__
    text = str(error)
    if name == "PyiCloudServiceUnavailableException":
        return HelperError("unavailable", f"iCloud refused the request (503): {text}")
    if name in ("PyiCloudConnectionErrorException", "PyiCloudConnectionException"):
        return HelperError("connection", f"Cannot reach iCloud: {text}")
    if name in ("PyiCloudFailedLoginException", "PyiCloud2SARequiredException", "PyiCloud2SARequiredError"):
        return HelperError("sign_in_needed", f"iCloud wants a new sign-in: {text}", EXIT_SIGN_IN)
    return HelperError("other", f"{name}: {text}")


def collect(
    photos: Any,
    want_deleted: bool,
    want_hidden: bool,
    max_items: int,
    sleep: Callable[[float], None] = time.sleep,
    want_active: bool = False,
    max_active: int = DEFAULT_MAX_ACTIVE,
    recent_active: int = 0,
) -> Dict[str, Any]:
    result: Dict[str, Any] = {"version": VERSION, "ok": True, "complete": True, "generated": int(time.time())}
    try:
        if want_deleted:
            result["deleted"] = read_album(photos.recently_deleted, max_items, sleep)
        if want_hidden:
            result["hidden"] = read_album(photos.hidden, max_items, sleep)
        if recent_active > 0:
            result.update(read_recent_active(photos.all, recent_active, sleep))
        if want_active:
            result.update(read_active(photos.all, max_active, sleep))
    except Exception as error:  # nothing is reported from a list that was not read to its end
        raise classify(error)
    return result


def run(args: argparse.Namespace, now: float | None = None, photos_opener: Callable[..., Any] = open_photos) -> int:
    now = time.time() if now is None else now
    state = load_state(args.state_file)
    try:
        check_guard(state, now, args.min_interval)
        record_attempt(state, now)
        # the whole-library read has its own, much slower guard; when it is not due, the other lists still run
        want_active = False
        active_skipped = ""
        if getattr(args, "active", False):
            try:
                check_guard(state, now, getattr(args, "active_min_interval", DEFAULT_ACTIVE_MIN_INTERVAL), "active_")
                record_attempt(state, now, "active_")
                want_active = True
            except HelperError as refused:
                active_skipped = refused.message
        save_state(args.state_file, state)  # counted before asking, so a crash does not allow a rapid retry
        photos = photos_opener(args.username, os.path.expanduser(args.cookie_directory))
        result = collect(photos, not args.no_deleted, not args.no_hidden, args.max_items,
                         want_active=want_active, max_active=getattr(args, "max_active", DEFAULT_MAX_ACTIVE),
                         recent_active=getattr(args, "recent_active", 0))
        if active_skipped:
            result["active_skipped"] = active_skipped
        record_success(state)
        if want_active:
            record_success(state, "active_")
        save_state(args.state_file, state)
        print(json.dumps(result))
        return EXIT_OK
    except Exception as raw:
        error = classify(raw)
        if error.kind != "backoff":  # a local refusal is not a new problem
            record_failure(state, now, error)
            if state.get("active_last_run") == now:
                record_failure(state, now, error, "active_")
            save_state(args.state_file, state)
        print(json.dumps({"version": VERSION, "ok": False, "error": error.kind, "message": error.message}))
        return error.exit_code


def parse_args(argv: List[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="List iCloud Photos 'Recently Deleted' and 'Hidden' (read-only).")
    parser.add_argument("--username", required=True, help="the Apple ID of the saved session")
    parser.add_argument("--cookie-directory", default="~/.pyicloud", help="where icloudpd keeps the session")
    parser.add_argument("--state-file", help="remembers the last run and back-off, so Apple is not asked too often")
    parser.add_argument("--min-interval", type=float, default=DEFAULT_MIN_INTERVAL)
    parser.add_argument("--max-items", type=int, default=DEFAULT_MAX_ITEMS)
    parser.add_argument("--active", action="store_true",
                        help="also read the whole active library (id7 of every photo), at most once per --active-min-interval")
    parser.add_argument("--recent-active", type=int, nargs="?", const=DEFAULT_RECENT_ACTIVE, default=0, metavar="N",
                        help="also list the newest N active photos (default 300): a cheap window to tell what is gone")
    parser.add_argument("--active-min-interval", type=float, default=DEFAULT_ACTIVE_MIN_INTERVAL)
    parser.add_argument("--max-active", type=int, default=DEFAULT_MAX_ACTIVE)
    parser.add_argument("--no-deleted", action="store_true")
    parser.add_argument("--no-hidden", action="store_true")
    return parser.parse_args(argv)


if __name__ == "__main__":
    sys.exit(run(parse_args()))
