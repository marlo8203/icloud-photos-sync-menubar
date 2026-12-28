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


def check_guard(state: Dict[str, Any], now: float, min_interval: float) -> None:
    """Raises HelperError('backoff') when Apple must not be asked yet. No network is used for this."""
    blocked_until = float(state.get("blocked_until", 0) or 0)
    if blocked_until > now:
        wait = int(blocked_until - now)
        raise HelperError(
            "backoff",
            f"Not asking iCloud for {wait // 60} more minutes, after the last problem "
            f"({state.get('last_error', 'unknown')}).",
            EXIT_BACKOFF,
        )
    last_run = float(state.get("last_run", 0) or 0)
    if min_interval > 0 and now - last_run < min_interval:
        raise HelperError(
            "backoff",
            f"The last run was {int(now - last_run)} seconds ago; not asking iCloud again so soon.",
            EXIT_BACKOFF,
        )


def record_attempt(state: Dict[str, Any], now: float) -> None:
    state["last_run"] = now


def record_success(state: Dict[str, Any]) -> None:
    state["failures"] = 0
    state["blocked_until"] = 0
    state.pop("last_error", None)


def record_failure(state: Dict[str, Any], now: float, error: HelperError) -> None:
    # a session that needs a new sign-in is not a sign that Apple is unhappy: the app asks the user to sign in
    # and the helper costs one request. Everything else backs off.
    if error.kind == "sign_in_needed":
        state["last_error"] = error.kind
        return
    failures = int(state.get("failures", 0) or 0) + 1
    state["failures"] = failures
    state["last_error"] = error.kind
    state["blocked_until"] = now + min(BACKOFF_FIRST * (2 ** (failures - 1)), BACKOFF_MAX)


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
    photos: Any, want_deleted: bool, want_hidden: bool, max_items: int, sleep: Callable[[float], None] = time.sleep
) -> Dict[str, Any]:
    result: Dict[str, Any] = {"version": VERSION, "ok": True, "complete": True, "generated": int(time.time())}
    try:
        if want_deleted:
            result["deleted"] = read_album(photos.recently_deleted, max_items, sleep)
        if want_hidden:
            result["hidden"] = read_album(photos.hidden, max_items, sleep)
    except Exception as error:  # nothing is reported from a list that was not read to its end
        raise classify(error)
    return result


def run(args: argparse.Namespace, now: float | None = None, photos_opener: Callable[..., Any] = open_photos) -> int:
    now = time.time() if now is None else now
    state = load_state(args.state_file)
    try:
        check_guard(state, now, args.min_interval)
        record_attempt(state, now)
        save_state(args.state_file, state)  # counted before asking, so a crash does not allow a rapid retry
        photos = photos_opener(args.username, os.path.expanduser(args.cookie_directory))
        result = collect(photos, not args.no_deleted, not args.no_hidden, args.max_items)
        record_success(state)
        save_state(args.state_file, state)
        print(json.dumps(result))
        return EXIT_OK
    except Exception as raw:
        error = classify(raw)
        if error.kind != "backoff":  # a local refusal is not a new problem
            record_failure(state, now, error)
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
    parser.add_argument("--no-deleted", action="store_true")
    parser.add_argument("--no-hidden", action="store_true")
    return parser.parse_args(argv)


if __name__ == "__main__":
    sys.exit(run(parse_args()))
