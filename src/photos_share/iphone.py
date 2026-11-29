"""photos-iphone: what's already in the System Photo Library, for the Mac app's iPhone tab.

The tab lists the photos on a connected iPhone and marks those the library already has, so
only the rest get imported and only those can be deleted from the iPhone.

  photos-iphone --json          {"library": path, "items": [[name, size, date], …]}
  photos-iphone --verify F --json
                                for each file listed in F (files copied off the iPhone):
                                {"path", "in_library", "how"}; deleting from the iPhone relies
                                on this. Photos by Photos' own fingerprint; videos (Photos keeps
                                no fingerprint for most) by original filename and exact size.

Matching is by original filename and exact file size, with the date allowed to differ by up
to a day: the iPhone gives the date taken in local time without its time zone, while Photos
stores the instant. (Photos' own fingerprint isn't usable: ImageCaptureCore computes a
different one.)
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from . import dedupe

DATE_SLACK = 26 * 3600    # seconds: any time zone difference, plus daylight saving
VIDEO_EXT = {".mov", ".mp4", ".m4v"}


def library_items(path) -> list[list]:
    """[lower-case original filename, size in bytes, date as seconds] for every photo and
    video, the hidden ones too. (A Live Photo is matched by its photo half: the iPhone lists that as the item.)"""
    import osxphotos
    out = []
    for p in osxphotos.PhotosDB(dbfile=str(path), _skip_searchinfo=True).photos():
        name, size = (p.original_filename or "").lower(), p.original_filesize or 0
        if not name or not size:
            continue
        when = p.date.timestamp() if p.date else None
        out.append([name, size, when])
    return out


def verify(paths: list[str], library_photos) -> list[dict]:
    """Which of these files the library has. A file counts only on an exact match: Photos'
    fingerprint where the library has one for it, else (videos) name and exact size."""
    from osxphotos.fingerprint import fingerprint

    prints = {p.fingerprint for p in library_photos if p.fingerprint}
    names = {((p.original_filename or "").lower(), p.original_filesize or 0) for p in library_photos}
    out = []
    for path in paths:
        f = Path(path)
        entry = {"path": path, "in_library": False, "how": None}
        try:
            fp = fingerprint(f)
        except Exception:  # noqa: BLE001 - an unreadable file just isn't confirmed
            fp = None
        if fp and fp in prints:
            entry.update(in_library=True, how="fingerprint")
        elif f.suffix.lower() in VIDEO_EXT and (f.name.lower(), f.stat().st_size) in names:
            entry.update(in_library=True, how="name and size")
        out.append(entry)
    return out


BLOCKED = ("macOS blocked reading the photo library. Give Photos Share Full Disk Access "
           "(System Settings → Privacy & Security → Full Disk Access), then reopen it.")


def _blocked(e: BaseException) -> bool:
    """osxphotos reports macOS's privacy block as a failed copy; the cause says why."""
    while e is not None:
        if isinstance(e, PermissionError) or "Operation not permitted" in str(e):
            return True
        e = e.__cause__ or e.__context__
    return False


def main(argv: list[str] | None = None) -> None:
    ap = argparse.ArgumentParser(prog="photos-iphone", description=__doc__.split("\n\n")[0])
    ap.add_argument("--json", action="store_true", help="JSON output for the Mac app")
    ap.add_argument("--verify", type=Path, metavar="FILE",
                    help="file listing paths (one per line) to look for in the library")
    args = ap.parse_args(argv)
    lib = dedupe.system_library()
    if lib is None or not lib.exists():
        print(json.dumps({"error": "There's no System Photo Library on this Mac. Open Photos "
                                   "once and choose one (Photos → Settings → General)."}))
        sys.exit(1)
    if args.verify:
        import osxphotos
        paths = [l for l in args.verify.read_text().splitlines() if l.strip()]
        try:
            photos = osxphotos.PhotosDB(dbfile=str(lib), _skip_searchinfo=True).photos()
        except OSError as e:
            if not _blocked(e):
                raise
            print(json.dumps({"error": BLOCKED}))
            sys.exit(1)
        print(json.dumps({"library": str(lib), "files": verify(paths, photos)}))
        return
    try:
        items = library_items(lib)
    except OSError as e:
        if not _blocked(e):
            raise
        print(json.dumps({"error": BLOCKED}))
        sys.exit(1)
    print(json.dumps({"library": str(lib), "items": items}))
