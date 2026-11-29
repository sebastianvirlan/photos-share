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

Every command works on the System Photo Library, or on --library PATH. The Mac app imports
into the System Photo Library itself (PhotoKit); for any other library it hands the files here:

  photos-iphone --library PATH --import-files F --json
                                F: [{"id", "files": [paths]}, …] copied off the iPhone, one
                                entry per photo (a Live Photo's picture and video together).
                                Photos switches to the library and imports them, as the Import
                                tool does. {"imported": [ids], "failed": [{"id", "reason"}]}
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


def import_files(dst: Path, entries: list[dict]) -> dict:
    """Imports each entry's files into DST through Photos (DST isn't the System Photo Library,
    so PhotoKit can't). Photos pairs a Live Photo's picture and video imported together."""
    from datetime import datetime

    import photoscript

    from . import importer

    files = [f for e in entries for f in e["files"]]
    importer.check_space(dst, files)
    lib = photoscript.PhotosLibrary()
    lib.open(str(dst))
    importer._wait_for_library(dst)
    imported: list[str] = []
    failed: list[dict] = []
    for start in range(0, len(entries), importer.BATCH):
        group = entries[start:start + importer.BATCH]
        owner = {Path(f).name.lower(): e["id"] for e in group for f in e["files"]}
        since = datetime.now().astimezone()
        try:
            result = lib.import_photos([f for e in group for f in e["files"]], skip_duplicate_check=True)
            arrived = {owner.get((item.filename or "").lower()) for item in result}
        except Exception as e:  # noqa: BLE001 - reported per photo below
            arrived, error = set(), str(e)
        else:
            error = None
        # Photos' reply can leave out photos it did import: look in the library before
        # calling them failed (as the Import tool does).
        missing = {n: i for n, i in owner.items() if i not in arrived}
        if missing:
            arrived |= {missing[n] for n in importer.find_arrived(dst, missing, since)}
        for e in group:
            if e["id"] in arrived:
                imported.append(e["id"])
            else:
                failed.append({"id": e["id"], "reason": error or importer.NOT_IMPORTED})
    return {"imported": imported, "failed": failed}


def main(argv: list[str] | None = None) -> None:
    ap = argparse.ArgumentParser(prog="photos-iphone", description=__doc__.split("\n\n")[0])
    ap.add_argument("--json", action="store_true", help="JSON output for the Mac app")
    ap.add_argument("--verify", type=Path, metavar="FILE",
                    help="file listing paths (one per line) to look for in the library")
    ap.add_argument("--library", type=Path, help="this library instead of the System Photo Library")
    ap.add_argument("--import-files", type=Path, metavar="FILE",
                    help="JSON list of {id, files} to import into --library through Photos")
    args = ap.parse_args(argv)
    system = dedupe.system_library()
    lib = args.library.resolve() if args.library else system
    if lib is None or not lib.exists():
        print(json.dumps({"error": f"“{args.library}” isn't there (is its drive connected?)." if args.library
                          else "There's no System Photo Library on this Mac. Open Photos "
                               "once and choose one (Photos → Settings → General)."}))
        sys.exit(1)
    is_system = system is not None and lib == system.resolve()
    if args.import_files:
        entries = json.loads(args.import_files.read_text())
        try:
            print(json.dumps(import_files(lib, entries)))
        except Exception as e:  # noqa: BLE001 - shown to the user as is
            print(json.dumps({"error": str(e)}))
            sys.exit(1)
        return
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
        print(json.dumps({"library": str(lib), "is_system": is_system, "files": verify(paths, photos)}))
        return
    try:
        items = library_items(lib)
    except OSError as e:
        if not _blocked(e):
            raise
        print(json.dumps({"error": BLOCKED}))
        sys.exit(1)
    print(json.dumps({"library": str(lib), "is_system": is_system, "items": items}))
