"""Read-only access to one or more .photoslibrary bundles.

Each library is indexed once with osxphotos (slow on a cold HDD) and the index is
cached as JSON under ~/Library/Caches/photos-share/. The cache is invalidated when
Photos.sqlite changes. Nothing is ever written inside a library.
"""

from __future__ import annotations

import hashlib
import json
import logging
import os
import threading
from dataclasses import dataclass, field
from pathlib import Path

CACHE_ROOT = Path.home() / "Library" / "Caches" / "photos-share"
INDEX_VERSION = 7  # 5: albums gathered from each photo; 6: albums in Photos' sidebar order; 7: camera details
log = logging.getLogger("photos_share")

# Opening a library reads a large DB from a spinning disk; do one at a time.
_open_lock = threading.Lock()


@dataclass(frozen=True)
class Asset:
    uuid: str
    date: str  # ISO 8601 with the photo's own UTC offset
    width: int
    height: int
    is_movie: bool
    is_screenshot: bool  # screenshots and screen recordings
    original: str | None  # paths relative to the library root; never sent to clients
    edited: str | None
    live: str | None  # paired video of a Live Photo
    filename: str | None  # original filename, e.g. IMG_1234.HEIC
    favorite: bool = False
    kinds: str = ""  # media-type letters, see KINDS
    lat: float | None = None
    lon: float | None = None
    place: str | None = None  # e.g. "Bucharest, Romania"
    persons: tuple[int, ...] = ()  # indexes into Library.people
    is_hidden: bool = False  # in Photos' Hidden album; only shared with --hidden
    exif: dict | None = None  # camera, lens and settings as Photos recorded them (see _exif)


# One letter per media type, so the per-asset payload stays small.
KINDS = {"s": "selfie", "n": "panorama", "p": "portrait", "o": "slow_mo", "t": "time_lapse"}


@dataclass
class Options:
    show_screenshots: bool = False
    show_hidden: bool = False


@dataclass
class Library:
    path: Path
    options: Options
    id: str = ""
    state: str = "closed"  # closed | opening | ready | error
    error: str | None = None
    assets: list[Asset] = field(default_factory=list)  # visible only, newest first
    by_uuid: dict[str, Asset] = field(default_factory=dict)
    albums: list[dict] = field(default_factory=list)
    people: list[dict] = field(default_factory=list)
    rev: int = 0  # bumps each time a new index is applied; lets the page spot updates
    _lock: threading.Lock = field(default_factory=threading.Lock)
    _loaded_fp: list | None = None    # fingerprint of the index currently in memory
    _pending_fp: list | None = None   # a newer fingerprint seen once, waiting to settle
    _refreshing: bool = False
    _derivs: dict[str, list[Path]] | None = None   # uuid → Photos' preview files (listed once)

    def __post_init__(self):
        self.id = hashlib.sha1(str(self.path).encode()).hexdigest()[:10]
        self.cache_dir = CACHE_ROOT / self.id

    @property
    def name(self) -> str:
        return self.path.stem

    @property
    def available(self) -> bool:
        """False when the drive holding the library is unplugged."""
        return (self.path / "database").is_dir()

    # ---- loading -----------------------------------------------------------

    def _fingerprint(self) -> list:
        db = self.path / "database"
        out = []
        for name in ("Photos.sqlite", "Photos.sqlite-wal"):
            try:
                st = (db / name).stat()
                out.append([name, st.st_size, st.st_mtime_ns])
            except FileNotFoundError:
                pass
        return out

    def load_cached(self) -> bool:
        """Load the index from cache if it is still valid. Fast; safe at startup."""
        try:
            data = json.loads((self.cache_dir / "index.json").read_text())
        except (FileNotFoundError, ValueError):
            return False
        if data.get("version") != INDEX_VERSION or data.get("fingerprint") != self._fingerprint():
            return False
        self._apply(data)
        return True

    def ensure_open(self) -> None:
        """Start indexing in the background if needed. Returns immediately."""
        with self._lock:
            if self.state in ("ready", "opening") or not self.available:
                return
            self.state, self.error = "opening", None
        threading.Thread(target=self._open, daemon=True, name=f"open-{self.name}").start()

    def _open(self) -> None:
        try:
            with _open_lock:
                if not self.load_cached():
                    self._apply(self._build_index())
        except Exception as e:  # noqa: BLE001 - surfaced to the UI
            log.exception("failed to open %s", self.path)
            self.state, self.error = "error", str(e)

    def refresh_if_changed(self) -> bool:
        """Re-index in the background if Photos changed the library. Call periodically.

        A change must look the same on two consecutive calls before re-indexing, so a
        library that Photos is still busy writing isn't re-read on every check.
        Returns True if a refresh was started.
        """
        if self.state != "ready" or self._refreshing or not self.available:
            return False
        fp = self._fingerprint()
        if fp == self._loaded_fp:
            self._pending_fp = None
            return False
        if fp != self._pending_fp:
            self._pending_fp = fp  # changed (or still changing): look again next time
            return False
        self._refreshing = True
        threading.Thread(target=self._refresh, daemon=True, name=f"refresh-{self.name}").start()
        return True

    def _refresh(self) -> None:
        try:
            with _open_lock:
                log.info("library changed, re-indexing %s", self.name)
                self._apply(self._build_index())
        except Exception:  # noqa: BLE001 - keep serving the previous index
            log.exception("re-indexing %s failed; keeping the previous index", self.path)
        finally:
            self._pending_fp = None
            self._refreshing = False

    def _build_index(self) -> dict:
        import osxphotos

        log.info("indexing %s", self.path)
        fingerprint = self._fingerprint()  # before reading, so a concurrent change re-indexes
        db = osxphotos.PhotosDB(dbfile=str(self.path), _skip_searchinfo=True)
        rel = self._relative

        # Named people, most photographed first, each with a face to use as their avatar.
        people, person_index = [], {}
        named = [pi for pi in db.person_info
                 if pi.name and not pi.name.startswith("_UNKNOWN") and pi.facecount]
        for pi in sorted(named, key=lambda pi: (not pi.favorite, -pi.facecount)):
            person_index[pi.uuid] = len(people)
            people.append({"name": pi.name, "face": _avatar(pi)})

        assets = []
        album_members: dict[str, dict] = {}
        for p in db.photos():  # excludes Recently Deleted; hidden kept, filtered per share
            _collect_albums(p, album_members)
            lat, lon = p.location if p.location else (None, None)
            persons = sorted({person_index[f.person_info.uuid] for f in p.face_info
                              if f.person_info and f.person_info.uuid in person_index})
            assets.append({
                "favorite": bool(p.favorite),
                "kinds": "".join(k for k, attr in KINDS.items() if getattr(p, attr, False)),
                "lat": lat, "lon": lon,
                "place": _place_name(p.place),
                "persons": persons,
                "is_hidden": bool(p.hidden),
                "uuid": p.uuid,
                "date": p.date.isoformat(),
                "width": p.width or 0,
                "height": p.height or 0,
                "is_movie": bool(p.ismovie),
                "is_screenshot": bool(p.screenshot or p.screen_recording),
                "original": rel(p.path),
                "edited": rel(p.path_edited),
                "live": rel(p.path_live_photo) if p.live_photo else None,
                "filename": p.original_filename,
                "exif": _exif(p),
            })
        albums = albums_from(album_members, {a["uuid"]: a["date"] for a in assets})
        data = {"version": INDEX_VERSION, "fingerprint": fingerprint,
                "assets": assets, "albums": albums, "people": people}
        self.cache_dir.mkdir(parents=True, exist_ok=True)
        tmp = self.cache_dir / "index.json.tmp"
        tmp.write_text(json.dumps(data))
        tmp.replace(self.cache_dir / "index.json")
        return data

    def _relative(self, p: str | None) -> str | None:
        if not p:
            return None
        try:
            return str(Path(p).relative_to(self.path))
        except ValueError:
            return p  # referenced file outside the library

    def _apply(self, data: dict) -> None:
        all_assets = [Asset(**{**a, "persons": tuple(a.get("persons", ()))})
                      for a in data["assets"]]
        visible = [a for a in all_assets
                   if (self.options.show_screenshots or not a.is_screenshot)
                   and (self.options.show_hidden or not a.is_hidden)]
        visible.sort(key=lambda a: a.date, reverse=True)
        by_uuid = {a.uuid: a for a in visible}
        albums = []
        for al in data["albums"]:
            uuids = [u for u in al["uuids"] if u in by_uuid]
            if uuids:
                albums.append({"title": al["title"], "uuids": uuids, "folder": al.get("folder", ""),
                               "order": al.get("order") or []})
        # Keep every person (indexes in assets refer to this list); the UI hides people
        # with no visible photos, and avatars on hidden photos are dropped here.
        people = [dict(p, face=p["face"] if p["face"] and p["face"]["u"] in by_uuid else None)
                  for p in data.get("people", [])]
        self._drop_stale_renditions(by_uuid)
        self.assets, self.by_uuid, self.albums, self.people = visible, by_uuid, albums, people
        self._loaded_fp = data.get("fingerprint")
        self._derivs = None  # previews may have changed with the library
        self.rev += 1
        self.state = "ready"

    def _drop_stale_renditions(self, new: dict[str, Asset]) -> None:
        """Photos edited (or replaced) since the last index get fresh previews."""
        for uuid, old in self.by_uuid.items():
            cur = new.get(uuid)
            if cur and (cur.edited, cur.original) == (old.edited, old.original):
                continue
            for sub, ext in (("thumb", "jpg"), ("full", "jpg"), ("video", "small.mp4")):
                (self.cache_dir / sub / f"{uuid}.{ext}").unlink(missing_ok=True)

    # ---- file lookup (server-side only) ------------------------------------

    def abs(self, rel: str | None) -> Path | None:
        if not rel:
            return None
        p = self.path / rel
        return p if p.exists() else None

    def derivatives(self, uuid: str) -> list[Path]:
        """Preview JPEGs Photos already generated, largest first."""
        found = [p for p in self._derivative_index().get(uuid, []) if p.exists()]
        return sorted(found, key=lambda p: p.stat().st_size, reverse=True)

    def _derivative_index(self) -> dict[str, list[Path]]:
        """Each previews folder is listed once (they hold thousands of files, so listing one
        per photo request was slow on a hard drive), then looked up by uuid."""
        index = self._derivs
        if index is None:
            index = {}
            base = self.path / "resources" / "derivatives"
            folders = []
            for root in (base, base / "masters"):
                try:
                    folders += [root / n for n in os.listdir(root)
                                if n != "masters" and (root / n).is_dir()]
                except FileNotFoundError:
                    continue
            for d in folders:
                for n in os.listdir(d):
                    if n.lower().endswith((".jpg", ".jpeg")) and "_" in n:
                        index.setdefault(n.split("_", 1)[0], []).append(d / n)
            self._derivs = index
        return index


def _exif(p) -> dict | None:
    """The camera details Photos keeps for a photo (read from its database, not the file):
    only the ones it has."""
    try:
        e = p.exif_info
    except Exception:  # noqa: BLE001 - one odd photo shouldn't stop the index
        return None
    if e is None:
        return None
    out = {"make": e.camera_make, "model": e.camera_model, "lens": e.lens_model,
           "focal": e.focal_length, "aperture": e.aperture, "iso": e.iso,
           "shutter": e.shutter_speed, "fps": e.fps, "duration": e.duration, "codec": e.codec}
    out = {k: v for k, v in out.items() if v not in (None, "", 0)}
    return out or None


def _collect_albums(p, into: dict[str, dict]) -> None:
    """Note which albums photo `p` is in. Albums are gathered photo by photo: asking the
    library for its album list came back empty for some libraries (newer Photos versions),
    while each photo still knows its albums (the Import window reads them the same way)."""
    try:
        infos = p.album_info
    except Exception:  # noqa: BLE001 - one odd photo shouldn't lose every album
        return
    for a in infos or []:
        if not a.title:
            continue
        entry = into.setdefault(a.uuid, {"title": a.title, "uuids": []})
        try:
            entry["folder"] = " / ".join(a.folder_names or [])
        except Exception:  # noqa: BLE001
            entry.setdefault("folder", "")
        if "order" not in entry:
            try:   # where it sits in Photos' sidebar: one number per folder level, then its own
                entry["order"] = [int(n) for n in a.library_list_order]
            except Exception:  # noqa: BLE001
                entry["order"] = []
        entry["uuids"].append(p.uuid)


def albums_from(members: dict[str, dict], dates: dict[str, str]) -> list[dict]:
    """Albums in the order Photos' sidebar shows them (then by folder and title, for albums
    without one), each album's photos oldest first (as in Photos)."""
    out = []
    for entry in members.values():
        uuids = sorted(set(entry["uuids"]), key=lambda u: dates.get(u, ""))
        out.append({"title": entry["title"], "folder": entry.get("folder", ""),
                    "order": entry.get("order") or [], "uuids": uuids})
    return sorted(out, key=lambda a: (not a["order"], a["order"], a["folder"].lower(), a["title"].lower()))


def _avatar(person) -> dict | None:
    """The person's key face as {u: photo uuid, x, y: centre, s: size}, normalised to 0–1.

    x/y are fractions of the photo's displayed width/height; s is the face diameter as a
    fraction of the photo's longer side. The browser crops with CSS, so no image work here.
    """
    candidates = []
    if person.keyphoto:
        candidates += [f for f in person.keyphoto.face_info
                       if f.person_info and f.person_info.uuid == person.uuid]
    candidates += person.face_info[:20]
    for face in candidates:
        photo = face.photo
        w, h = photo.width, photo.height
        if not (w and h) or photo.hidden or photo.intrash:
            continue
        (x0, y0), (x1, y1) = face.face_rect
        return {"u": photo.uuid, "x": round((x0 + x1) / 2 / w, 4),
                "y": round((y0 + y1) / 2 / h, 4), "s": round(face.size, 4)}
    return None


def _place_name(place) -> str | None:
    """Short, human place name: 'City, Country' when available."""
    if not place:
        return None
    try:
        names = place.names
        city = (names.city or names.sub_administrative_area or names.additional_city_info
                or names.state_province or [None])[0]
        country = (names.country or [None])[0]
        parts = [p for p in (city, country) if p]
        if parts:
            return ", ".join(dict.fromkeys(parts))
    except AttributeError:
        pass
    return place.name


class Collection:
    """The libraries shared: each root is a .photoslibrary, or a folder whose libraries are all
    shared. A root that isn't there (its drive not connected) is skipped, as long as another
    one is."""

    def __init__(self, root: Path | list[Path], options: Options, include: list[str] | None = None):
        roots = [Path(r).expanduser().resolve() for r in (root if isinstance(root, list) else [root])]
        paths: list[Path] = []
        missing_roots = []
        for r in roots:
            if r.suffix == ".photoslibrary" and r.is_dir():
                paths.append(r)
            elif r.is_dir():
                paths += sorted(r.glob("*.photoslibrary"), key=lambda p: p.name.lower())
            else:
                missing_roots.append(r)
        if missing_roots and len(missing_roots) == len(roots):
            raise ValueError(f"Not found: {', '.join(str(r) for r in missing_roots)}")
        for r in missing_roots:
            log.warning("Not found, not shared: %s", r)
        seen: set[Path] = set()
        paths = [p for p in paths if not (p in seen or seen.add(p))]
        if include:
            wanted = {n.lower().removesuffix(".photoslibrary") for n in include}
            paths = [p for p in paths if p.stem.lower() in wanted]
            missing = wanted - {p.stem.lower() for p in paths}
            if missing:
                raise ValueError(f"Libraries not found: {', '.join(sorted(missing))}")
        paths = [p for p in paths if (p / "database" / "Photos.sqlite").exists()]
        if not paths:
            raise ValueError(f"No Photos libraries found at {', '.join(str(r) for r in roots)}")
        self.libraries = {lib.id: lib for lib in (Library(p, options) for p in paths)}
        for lib in self.libraries.values():
            lib.load_cached()

    def get(self, lib_id: str) -> Library | None:
        return self.libraries.get(lib_id)

    def watch(self, interval: float) -> threading.Event:
        """Check opened libraries for changes every `interval` seconds. Set the returned
        event to stop."""
        stop = threading.Event()

        def loop():
            while not stop.wait(interval):
                for lib in self.libraries.values():
                    try:
                        lib.refresh_if_changed()
                    except OSError:
                        pass  # drive went away mid-check; try again next time

        threading.Thread(target=loop, daemon=True, name="watch").start()
        return stop
