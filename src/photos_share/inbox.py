"""Photos sent from the iPhone app to this Mac (while sharing on the private link).

The iPhone app uploads each photo's parts (original, Live video, edit recipe and edited
versions, as PhotoKit has them) into a folder here, then a manifest. The Mac app watches this
folder, adds each complete photo to the library its iPhone tab is set to, and writes a result
the iPhone app reads back.

  Inbox/<id>/<files>            the parts, as uploaded
  Inbox/<id>/manifest.json      written last: the photo is complete (details + which file is what)
  Inbox/<id>/result.json        written by the Mac app: {"state": "imported"|"failed", "reason"}
  Inbox/config.json             written by the Mac app: {"library": path or null (System)}
"""

from __future__ import annotations

import json
import os
import re
import threading
from pathlib import Path

from . import iphone

INBOX_ROOT = Path.home() / "Library" / "Application Support" / "Photos Share" / "Inbox"
PART_TYPES = {"photo", "video", "pairedVideo", "alternatePhoto", "adjustmentData",
              "fullSizePhoto", "fullSizeVideo", "fullSizePairedVideo"}
_ID = re.compile(r"^[A-Za-z0-9_-]{1,80}$")
_NAME = re.compile(r"^[^/\\\x00]{1,200}$")


class InboxError(ValueError):
    """A request the inbox refuses; the message is sent back as is."""


class Inbox:
    def __init__(self, root: Path | None = None):
        self.root = Path(root or INBOX_ROOT)
        self._index: tuple[tuple, dict] | None = None
        self._lock = threading.Lock()

    # ---- receiving ----------------------------------------------------------------------

    def _item_dir(self, item_id: str) -> Path:
        if not _ID.match(item_id or ""):
            raise InboxError("Bad photo id.")
        return self.root / item_id

    def _part_path(self, item_id: str, filename: str) -> Path:
        if not _NAME.match(filename or "") or filename in (".", "..") or filename.endswith(".json"):
            raise InboxError("Bad file name.")
        return self._item_dir(item_id) / filename

    def writer(self, item_id: str, filename: str):
        """An open file for one part; on close it takes its real name (never half a file)."""
        path = self._part_path(item_id, filename)
        if (path.parent / "manifest.json").exists():
            raise InboxError("This photo was already sent.")
        path.parent.mkdir(parents=True, exist_ok=True)
        return _AtomicFile(path)

    def complete(self, item_id: str, manifest: dict) -> None:
        """Marks a photo complete once every part it lists has arrived."""
        folder = self._item_dir(item_id)
        parts = manifest.get("parts") or []
        if not parts or not isinstance(parts, list):
            raise InboxError("No parts listed.")
        for part in parts:
            if part.get("type") not in PART_TYPES:
                raise InboxError(f"Unknown part type: {part.get('type')!r}.")
            if not self._part_path(item_id, part.get("file", "")).is_file():
                raise InboxError(f"{part.get('file')} hasn't arrived.")
        data = {k: manifest.get(k) for k in ("name", "date", "lat", "lon", "favorite", "hidden", "albums")}
        data.update(id=item_id, parts=[{"type": p["type"], "file": p["file"]} for p in parts])
        tmp = folder / "manifest.json.tmp"
        tmp.write_text(json.dumps(data))
        tmp.replace(folder / "manifest.json")

    def status(self, ids: list[str]) -> dict[str, dict]:
        out = {}
        for item_id in ids:
            try:
                folder = self._item_dir(item_id)
            except InboxError:
                continue
            result = folder / "result.json"
            if result.is_file():
                try:
                    out[item_id] = json.loads(result.read_text())
                    continue
                except ValueError:
                    pass
            state = "waiting" if (folder / "manifest.json").is_file() else \
                "receiving" if folder.is_dir() else "missing"
            out[item_id] = {"state": state}
        return out

    # ---- what the library already has ------------------------------------------------------

    def library(self) -> tuple[Path | None, bool]:
        """(The library photos go into, whether it's the System Photo Library)."""
        from . import dedupe
        system = dedupe.system_library()
        try:
            chosen = json.loads((self.root / "config.json").read_text()).get("library")
        except (OSError, ValueError):
            chosen = None
        lib = Path(chosen).resolve() if chosen else system
        return lib, lib is not None and system is not None and lib == system.resolve()

    def have(self, entries: list[dict]) -> list[str]:
        """Ids of the entries ({id, name, size, date}) the library already has: same name and
        exact size, date within a day (as the Mac app's iPhone tab checks)."""
        lib, _ = self.library()
        if lib is None:
            return []
        by_name = self._library_index(lib)
        found = []
        for e in entries:
            for size, when in by_name.get(str(e.get("name", "")).lower(), []):
                if size != e.get("size"):
                    continue
                if when is None or e.get("date") is None or abs(when - e["date"]) <= iphone.DATE_SLACK:
                    found.append(e["id"])
                    break
        return found

    def _library_index(self, lib: Path) -> dict[str, list]:
        """{name: [(size, date)]}, rebuilt only when the library's database changes."""
        db = lib / "database" / "Photos.sqlite"
        try:
            key = (str(lib), db.stat().st_mtime, (db.parent / "Photos.sqlite-wal").stat().st_mtime
                   if (db.parent / "Photos.sqlite-wal").exists() else 0)
        except OSError:
            key = (str(lib), 0, 0)
        with self._lock:
            if self._index and self._index[0] == key:
                return self._index[1]
            index: dict[str, list] = {}
            for name, size, when in iphone.library_items(lib):
                index.setdefault(name, []).append((size, when))
            self._index = (key, index)
            return index


class _AtomicFile:
    def __init__(self, path: Path):
        self.path = path
        self.tmp = path.with_name(path.name + ".part")
        self.f = open(self.tmp, "wb")

    def write(self, data: bytes) -> None:
        self.f.write(data)

    def close(self, ok: bool = True) -> None:
        self.f.close()
        if ok:
            os.replace(self.tmp, self.path)
        else:
            self.tmp.unlink(missing_ok=True)
