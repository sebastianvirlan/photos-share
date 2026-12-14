"""Web-friendly renditions (cached; never written into the library)."""

from __future__ import annotations

import logging
import os
import shutil
import subprocess
import sys
import threading
from collections import defaultdict
from concurrent.futures import Future, ThreadPoolExecutor
from pathlib import Path

from .library import Asset, Library

log = logging.getLogger("photos_share")

THUMB_PX = 640
FULL_PX = 2048
VIDEO_EXT = {".mov", ".mp4", ".m4v"}

# Limit concurrent sips runs so a fast scroll doesn't thrash the HDD. Background work
# (preparing every thumbnail ahead of time) gets its own single, low-priority slot.
_sips_slots = threading.Semaphore(4)
_background_slots = threading.Semaphore(1)
_out_locks: defaultdict[Path, threading.Lock] = defaultdict(threading.Lock)
_background = ThreadPoolExecutor(max_workers=1, thread_name_prefix="thumbs")
_queued: set[Path] = set()
_queued_lock = threading.Lock()
_warmed: dict[str, int] = {}   # library id → rev whose thumbnails are being prepared


def _thumb_path(lib: Library, asset: Asset) -> Path:
    return lib.cache_dir / "thumb" / f"{asset.uuid}.jpg"


def thumbnail(lib: Library, asset: Asset, background: bool = False) -> Path | None:
    sources = lib.derivatives(asset.uuid)
    if not asset.is_movie:
        sources += [p for p in (lib.abs(asset.edited), lib.abs(asset.original)) if p]
    return _render(sources, _thumb_path(lib, asset), THUMB_PX, background)


def thumbnail_now(lib: Library, asset: Asset) -> tuple[Path | None, bool]:
    """A thumbnail without waiting: (path, final). When the proper one isn't made yet,
    Photos' own smallest preview is sent as is (final=False, so browsers don't keep it)
    and the proper one is made in the background for next time."""
    out = _thumb_path(lib, asset)
    if out.exists():
        return out, True
    previews = lib.derivatives(asset.uuid)
    if previews:
        _queue(out, lambda: thumbnail(lib, asset, background=True))
        return previews[-1], False      # smallest
    return thumbnail(lib, asset), True


def _queue(out: Path, job) -> None:
    with _queued_lock:
        if out in _queued:
            return
        _queued.add(out)

    def run():
        try:
            job()
        finally:
            with _queued_lock:
                _queued.discard(out)
    _background.submit(run)


def prepare_thumbnails(lib: Library) -> None:
    """Make every thumbnail ahead of time (newest first), once per version of the library,
    so later visits load instantly. Low priority; on-demand requests go first."""
    if _warmed.get(lib.id) == lib.rev:
        return
    _warmed[lib.id] = rev = lib.rev
    assets = list(lib.assets)

    def run():
        for a in assets:
            if lib.rev != rev:       # the library changed: a newer pass takes over
                return
            if not _thumb_path(lib, a).exists():
                thumbnail(lib, a, background=True)
    threading.Thread(target=run, daemon=True, name=f"prepare-{lib.name}").start()


def full_image(lib: Library, asset: Asset) -> Path | None:
    sources = [p for p in (lib.abs(asset.edited), lib.abs(asset.original)) if p]
    sources = [p for p in sources if p.suffix.lower() not in VIDEO_EXT]
    sources += lib.derivatives(asset.uuid)  # fallback if the original is missing
    return _render(sources, lib.cache_dir / "full" / f"{asset.uuid}.jpg", FULL_PX)


def _render(sources: list[Path], out: Path, max_px: int, background: bool = False) -> Path | None:
    if out.exists():
        return out
    with _out_locks[out]:
        if out.exists():
            return out
        out.parent.mkdir(parents=True, exist_ok=True)
        for src in sources:
            if src.suffix.lower() in VIDEO_EXT:
                continue
            tmp = out.with_suffix(".tmp.jpg")
            nice = ["nice", "-n", "15"] if background else []
            with _background_slots if background else _sips_slots:
                r = subprocess.run(
                    nice + ["sips", "-s", "format", "jpeg", "-s", "formatOptions", "82",
                            "-Z", str(max_px), str(src), "--out", str(tmp)],
                    capture_output=True,
                )
            if r.returncode == 0 and tmp.exists():
                tmp.replace(out)
                return out
            tmp.unlink(missing_ok=True)
    return None


def video_source(lib: Library, asset: Asset) -> Path | None:
    return lib.abs(asset.edited) or lib.abs(asset.original)


# ---- small video copies ------------------------------------------------------------------
#
# iPhone videos are mostly 4K HEVC at around 50 Mbit/s: more than a home connection can send
# away from home, and Chrome and Firefox off Apple devices can't play HEVC. So a viewer away
# from home (or one that can't play HEVC) gets a 1080p H.264 copy at about 5 Mbit/s, made
# when the video is first played. Viewers on the Mac's own network get the original.

COPY_ABOVE_MBPS = 10                 # away from home, videos above this get the small copy
COPY_UNKNOWN_LENGTH_BYTES = 30e6     # ...or, with no length recorded, files above this size
VIDEO_TOOL = "photos-share-video"    # mac/Sources/VideoCopy: hardware H.264 at a set bitrate
HEVC = {"hvc1", "hev1"}


def _copy_path(lib: Library, asset: Asset) -> Path:
    return lib.cache_dir / "video" / f"{asset.uuid}.small.mp4"


def video_tool() -> str | None:
    """The copy maker: PS_VIDEO_TOOL, the one inside the Mac app, or a `swift build` of mac/."""
    env = os.environ.get("PS_VIDEO_TOOL")
    if env:
        return env if os.access(env, os.X_OK) else None
    exe = Path(sys.executable).resolve()      # …/Contents/Resources/python/bin/python3.x
    candidates = [exe.parents[3] / "MacOS" / VIDEO_TOOL] if len(exe.parents) > 3 else []
    mac = Path(__file__).resolve().parents[2] / "mac" / ".build"
    candidates += [mac / "release" / VIDEO_TOOL, mac / "debug" / VIDEO_TOOL]
    found = next((str(c) for c in candidates if os.access(c, os.X_OK)), None)
    return found or shutil.which(VIDEO_TOOL)


def video_mbps(asset: Asset, src: Path) -> float | None:
    """The file's average bitrate, from its size and the length Photos recorded."""
    duration = (asset.exif or {}).get("duration")
    try:
        size = src.stat().st_size
    except OSError:
        return None
    if not duration or duration <= 0:
        return None
    return size * 8 / duration / 1e6


def needs_copy(asset: Asset, src: Path, near: bool, hevc_ok: bool) -> bool:
    """Whether this viewer should get the small copy instead of the original."""
    if not hevc_ok and (asset.exif or {}).get("codec") in HEVC:
        return True
    if near:
        return False
    rate = video_mbps(asset, src)
    if rate is None:
        try:
            return src.stat().st_size > COPY_UNKNOWN_LENGTH_BYTES
        except OSError:
            return False
    return rate > COPY_ABOVE_MBPS


def trim_copies(limit_bytes: float, root: Path | None = None) -> None:
    """Keep the copies of every library within the limit, removing the least recently
    watched first. Older full-size conversions ({uuid}.mp4, from avconvert) go too."""
    from .library import CACHE_ROOT
    files = []
    for f in (root or CACHE_ROOT).glob("*/video/*.mp4"):
        if not f.name.endswith(".small.mp4"):
            if ".tmp" not in f.name:
                f.unlink(missing_ok=True)
            continue
        try:
            st = f.stat()
        except OSError:
            continue
        files.append((st.st_mtime, st.st_size, f))
    total = sum(size for _, size, _ in files)
    for _, size, f in sorted(files):
        if total <= limit_bytes:
            break
        f.unlink(missing_ok=True)
        total -= size


class VideoConverter:
    """Makes the small copies, one at a time, and keeps them within a size limit."""

    def __init__(self, limit_gb: float = 20, tool: str | None = None):
        self.limit = limit_gb * 1e9
        self.tool = tool if tool is not None else video_tool()
        self._pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="video-copy")
        self._jobs: dict[Path, Future] = {}
        self._lock = threading.Lock()
        if self.tool is None:
            log.warning("No %s tool found: videos are sent as they are.", VIDEO_TOOL)

    def status(self, lib: Library, asset: Asset) -> tuple[str, Path | None]:
        """("ready", copy) | ("preparing", None) | ("error", None), or ("ready", original)
        when copies can't be made here."""
        src = video_source(lib, asset)
        if src is None:
            return "error", None
        if self.tool is None:
            return "ready", src
        out = _copy_path(lib, asset)
        if out.exists():
            try:
                os.utime(out)       # recently watched: kept longest
            except OSError:
                pass
            return "ready", out
        with self._lock:
            job = self._jobs.get(out)
            if job is None:  # a failed job stays failed until restart; no retry loop
                job = self._pool.submit(self._convert, src, out)
                self._jobs[out] = job
        if job.done():
            return ("ready", out) if out.exists() else ("error", None)
        return "preparing", None

    def _convert(self, src: Path, out: Path) -> None:
        out.parent.mkdir(parents=True, exist_ok=True)
        tmp = out.with_name(out.name.replace(".small.mp4", ".tmp.mp4"))
        r = subprocess.run([self.tool, str(src), str(tmp)], capture_output=True, text=True)
        if r.returncode != 0 or not tmp.exists():
            tmp.unlink(missing_ok=True)
            log.warning("Couldn't make a small copy of %s: %s", src.name, r.stderr.strip())
            raise RuntimeError(r.stderr.strip() or "conversion failed")
        tmp.replace(out)
        trim_copies(self.limit)
