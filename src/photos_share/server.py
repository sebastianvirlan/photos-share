from __future__ import annotations

import asyncio
import gzip
import json
from pathlib import Path
from urllib.parse import parse_qs

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse, Response
from fastapi.staticfiles import StaticFiles

import logging

from . import media
from .nearby import is_near
from .auth import COOKIE, COOKIE_DAYS, SECURE_COOKIE, Auth, login_page
from .library import Asset, Collection, Library

STATIC = Path(__file__).parent / "static"
log = logging.getLogger("photos_share")


def _missing(what: str, asset: Asset, rel: str | None) -> HTMLResponse:
    """A file the page asked for isn't there: say why in the terminal (paths stay on this
    Mac), and give the browser a readable page instead of an error file to save."""
    log.warning("%s missing for %s (%s): %s", what, asset.filename or "?", asset.uuid,
                rel or "Photos has no file recorded")
    return HTMLResponse(
        "<!doctype html><meta name=viewport content='width=device-width'>"
        "<body style='font:16px -apple-system,sans-serif;padding:24px'>"
        f"<p>This photo’s {what.lower()} isn’t available.</p>"
        "<p><a href='javascript:history.back()'>Back</a></p>", status_code=404)


IMG_CACHE = {"Cache-Control": "private, max-age=604800"}


def viewer_is_near(request: Request) -> bool:
    """On the Mac's own network? (See nearby.py.) A request that came through a proxy
    without saying from where counts as away."""
    host = request.client.host if request.client else None
    proxied = "x-forwarded-host" in request.headers or \
        request.headers.get("host", "").split(":")[0].endswith(".ts.net")
    if proxied and host in ("127.0.0.1", "::1"):
        return False
    return is_near(host)


def create_app(col: Collection, video_mode: str, downloads: bool = False,
               auth: Auth | None = None, inbox=None, video_cache_gb: float = 20) -> FastAPI:
    """`inbox`: an Inbox to receive photos from the iPhone app (private link only), or None.
    `video_mode`: "original" sends videos as they are; "convert" sends a small copy to viewers
    away from home or that can't play HEVC (media.needs_copy)."""
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
    converter = media.VideoConverter(video_cache_gb) if video_mode == "convert" else None
    listings: dict[str, tuple[int, bytes, bytes]] = {}   # library id → (rev, json, gzipped)

    def lookup(lib_id: str, uuid: str) -> tuple[Library, Asset]:
        lib = col.get(lib_id)
        if lib is None or lib.state != "ready":
            raise HTTPException(404)
        asset = lib.by_uuid.get(uuid)  # only visible assets; never a client-supplied path
        if asset is None:
            raise HTTPException(404)
        return lib, asset

    @app.get("/")
    def index():
        return FileResponse(STATIC / "index.html", headers={"Cache-Control": "no-cache"})

    app.mount("/static", StaticFiles(directory=STATIC), name="static")

    @app.middleware("http")
    async def revalidate_static(request, call_next):
        response = await call_next(request)
        if request.url.path.startswith("/static/"):
            response.headers["Cache-Control"] = "no-cache"  # pick up app updates on reload
        return response

    if auth is not None:
        @app.middleware("http")
        async def require_login(request: Request, call_next):
            # Registered last, so it runs first: nothing is served without a valid session.
            # Browsers send the cookie; the iPhone app sends the token as a Bearer header.
            bearer = request.headers.get("authorization", "")
            token = bearer[7:] if bearer.lower().startswith("bearer ") else None
            if request.url.path in ("/login", "/logout", "/api/login") or auth.is_authed(
                    request.cookies.get(auth.cookie_name)) or auth.is_authed(token) \
                    or auth.is_authed(request.cookies.get(COOKIE)):   # the iPhone app's video player
                return await call_next(request)
            if request.url.path == "/":
                return RedirectResponse("/login", status_code=303)
            return JSONResponse({"error": "login required"}, status_code=401)

        @app.get("/login")
        def login_form():
            return HTMLResponse(login_page())

        @app.post("/login")
        async def login(request: Request):
            if auth.locked_out():
                return HTMLResponse(login_page("Too many attempts. Try again in a few minutes."),
                                    status_code=429)
            form = parse_qs((await request.body()).decode(errors="replace"))
            if not auth.check(form.get("password", [""])[0]):
                await asyncio.sleep(1)  # slow down guessing
                return HTMLResponse(login_page("Wrong password."), status_code=401)
            resp = RedirectResponse("/", status_code=303)
            resp.set_cookie(auth.cookie_name, auth.token, max_age=COOKIE_DAYS * 86400, httponly=True,
                            samesite="lax", secure=auth.secure_cookie)
            return resp

        @app.post("/api/login")
        async def api_login(request: Request):
            """For the iPhone app: {"password": …} → {"token": …}. Same lockout as the page;
            the token stops working when the password changes, like the cookie."""
            if auth.locked_out():
                return JSONResponse({"error": "Too many attempts. Try again in a few minutes."},
                                    status_code=429)
            try:
                password = (await request.json()).get("password", "")
            except (ValueError, AttributeError):
                password = ""
            if not isinstance(password, str):
                password = ""   # still counts as a failed attempt
            if not auth.check(password):
                await asyncio.sleep(1)
                return JSONResponse({"error": "Wrong password."}, status_code=401)
            return {"token": auth.token}

        @app.get("/logout")
        def logout():
            resp = RedirectResponse("/login", status_code=303)
            resp.delete_cookie(COOKIE)
            resp.delete_cookie(SECURE_COOKIE, secure=True)
            return resp

    @app.get("/api/info")
    def info():
        """What the iPhone app checks after connecting (behind the login, so it also tells
        the app whether its token still works)."""
        out = {"app": "photos-share", "api": 1, "downloads": downloads, "video": video_mode,
               "inbox": inbox is not None}
        if inbox is not None:
            lib, is_system = inbox.library()
            out["inbox_library"] = lib.stem if lib else None
            out["inbox_library_is_system"] = is_system
        return out

    if inbox is not None:
        from .inbox import InboxError

        def refused(e: InboxError) -> JSONResponse:
            return JSONResponse({"error": str(e)}, status_code=400)

        @app.post("/api/inbox/check")
        async def inbox_check(request: Request):
            """Which of these iPhone photos ({id, name, size, date}) the library already has."""
            body = await request.json()
            items = body.get("items") if isinstance(body, dict) else None
            if not isinstance(items, list):
                return JSONResponse({"error": "Expected {items: [...]}."}, status_code=400)
            try:
                have = await asyncio.to_thread(inbox.have, items)
            except Exception as e:  # noqa: BLE001 - e.g. macOS blocking the library: sending still works
                log.warning("Couldn't check the library for the iPhone app: %s", e)
                return {"have": [], "error": "The Mac couldn’t read its photo library to see what "
                                             "it already has (Full Disk Access?). Sending still works."}
            return {"have": have}

        @app.put("/api/inbox/{item_id}/{filename}")
        async def inbox_put(item_id: str, filename: str, request: Request):
            try:
                f = inbox.writer(item_id, filename)
            except InboxError as e:
                return refused(e)
            ok = False
            try:
                async for chunk in request.stream():
                    f.write(chunk)
                ok = True
            finally:
                f.close(ok)
            return {"ok": True}

        @app.post("/api/inbox/{item_id}/done")
        async def inbox_done(item_id: str, request: Request):
            try:
                inbox.complete(item_id, await request.json())
            except InboxError as e:
                return refused(e)
            except ValueError:
                return JSONResponse({"error": "Expected a JSON manifest."}, status_code=400)
            return {"ok": True}

        @app.post("/api/inbox/status")
        async def inbox_status(request: Request):
            body = await request.json()
            ids = body.get("ids") if isinstance(body, dict) else None
            if not isinstance(ids, list):
                return JSONResponse({"error": "Expected {ids: [...]}."}, status_code=400)
            return inbox.status([str(i) for i in ids])

    @app.get("/api/libraries")
    def libraries():
        out = []
        for lib in col.libraries.values():
            item = {"id": lib.id, "name": lib.name, "state": lib.state,
                    "available": lib.available, "rev": lib.rev}
            if lib.state == "ready" and lib.assets:
                item.update(count=len(lib.assets), cover=next((a.uuid for a in lib.assets if a.original or a.edited),
                                           lib.assets[0].uuid),
                            first=lib.assets[-1].date, last=lib.assets[0].date)
            out.append(item)
        return out

    @app.get("/api/libraries/{lib_id}")
    def library(lib_id: str, request: Request):
        lib = col.get(lib_id)
        if lib is None:
            raise HTTPException(404)
        if lib.state != "ready" and not lib.available:
            return JSONResponse({"state": "unavailable", "name": lib.name}, status_code=503)
        if lib.state != "ready":
            lib.ensure_open()
            code = 500 if lib.state == "error" else 202
            return JSONResponse({"state": lib.state, "error": lib.error, "name": lib.name},
                                status_code=code)
        media.prepare_thumbnails(lib)   # once per version: later visits load instantly
        # Made once per version of the library (thousands of photos: about 3 MB, 0.7 MB
        # compressed), and sent compressed to everything that accepts it (browsers, iPhone).
        cached = listings.get(lib.id)
        if cached is None or cached[0] != lib.rev:
            body = json.dumps({
                "id": lib.id, "name": lib.name, "state": "ready", "rev": lib.rev,
                "available": lib.available, "downloads": downloads,
                "assets": [_asset_json(a) for a in lib.assets],
                "albums": [_album_json(lib, al) for al in lib.albums],
                "people": _people_json(lib),
            }, separators=(",", ":")).encode()
            cached = listings[lib.id] = (lib.rev, body, gzip.compress(body, 6))
        if "gzip" in request.headers.get("accept-encoding", ""):
            return Response(cached[2], media_type="application/json",
                            headers={"Content-Encoding": "gzip", "Vary": "Accept-Encoding"})
        return Response(cached[1], media_type="application/json", headers={"Vary": "Accept-Encoding"})

    @app.get("/api/libraries/{lib_id}/info/{uuid}")
    def photo_info(lib_id: str, uuid: str):
        """What the iPhone app's Info panel shows: file name and size, camera and settings."""
        lib, asset = lookup(lib_id, uuid)
        return _info_json(lib, asset)

    @app.get("/thumb/{lib_id}/{uuid}")
    def thumb(lib_id: str, uuid: str, size: str = ""):
        lib, asset = lookup(lib_id, uuid)
        if size == "small":   # sidebar icons: Photos' own smallest preview is plenty
            previews = lib.derivatives(asset.uuid)
            if previews:
                return FileResponse(previews[-1], media_type="image/jpeg", headers=IMG_CACHE)
        path, final = media.thumbnail_now(lib, asset)
        if path is None:
            _missing("Thumbnail", asset, asset.original)
            raise HTTPException(404)
        # A stand-in preview mustn't be kept by the browser: the proper one comes next time.
        return FileResponse(path, media_type="image/jpeg",
                            headers=IMG_CACHE if final else {"Cache-Control": "no-store"})

    @app.get("/photo/{lib_id}/{uuid}")
    def photo(lib_id: str, uuid: str):
        lib, asset = lookup(lib_id, uuid)
        path = media.full_image(lib, asset)
        if path is None:
            _missing("Full-size image", asset, asset.edited or asset.original)
            raise HTTPException(404)
        return FileResponse(path, media_type="image/jpeg", headers=IMG_CACHE)

    def pick_video(lib: Library, asset: Asset, request: Request) -> tuple[str, Path | None, bool]:
        """(state, file, is the small copy). The query can say the viewer can't play HEVC
        (hevc=0) or wants the original whatever the connection (original=1)."""
        src = media.video_source(lib, asset)
        if src is None:
            return "error", None, False
        q = request.query_params
        if converter is None or q.get("original") == "1" or not media.needs_copy(
                asset, src, viewer_is_near(request), q.get("hevc") != "0"):
            return "ready", src, False
        state, path = converter.status(lib, asset)
        return state, path, path is not None and path != src

    @app.get("/video-status/{lib_id}/{uuid}")
    def video_status(lib_id: str, uuid: str, request: Request):
        lib, asset = lookup(lib_id, uuid)
        if not asset.is_movie:
            raise HTTPException(404)
        state, _, copy = pick_video(lib, asset, request)
        return {"state": state, "copy": copy}

    @app.get("/video/{lib_id}/{uuid}")
    def video(lib_id: str, uuid: str, request: Request):
        lib, asset = lookup(lib_id, uuid)
        if not asset.is_movie:
            raise HTTPException(404)
        state, path, _ = pick_video(lib, asset, request)
        if state == "preparing":
            return JSONResponse({"state": state}, status_code=202)
        if path is None:
            raise HTTPException(404)
        # Served as video/mp4 even for .mov: Safari and Chrome then play HEVC/H.264 alike.
        return FileResponse(path, media_type="video/mp4")

    @app.get("/live/{lib_id}/{uuid}")
    def live(lib_id: str, uuid: str):
        lib, asset = lookup(lib_id, uuid)
        path = lib.abs(asset.live)
        if path is None:
            raise HTTPException(404)
        return FileResponse(path, media_type="video/mp4", headers=IMG_CACHE)

    @app.get("/original/{lib_id}/{uuid}")
    def original(lib_id: str, uuid: str):
        if not downloads:
            raise HTTPException(404)
        lib, asset = lookup(lib_id, uuid)
        path = lib.abs(asset.original)
        if path is None:
            return _missing("Original file", asset, asset.original)
        return FileResponse(path, filename=asset.filename or path.name)

    @app.get("/download/{lib_id}/{uuid}")
    def download(lib_id: str, uuid: str):
        """The photo as it looks: with its edits if it has any (Photos' own rendered copy),
        otherwise the original."""
        if not downloads:
            raise HTTPException(404)
        lib, asset = lookup(lib_id, uuid)
        path = lib.abs(asset.edited) or lib.abs(asset.original)
        if path is None:
            return _missing("File", asset, asset.edited or asset.original)
        stem = Path(asset.filename).stem if asset.filename else path.stem
        if asset.edited and lib.abs(asset.edited):
            name = f"{stem} (edited){path.suffix.lower()}"
        else:
            name = asset.filename or path.name
        return FileResponse(path, filename=name)

    return app


def _album_json(lib: Library, album: dict) -> dict:
    out = {"title": album["title"], "uuids": album["uuids"], "cover": _album_cover(lib, album)}
    if album.get("folder"):
        out["folder"] = album["folder"]     # the folders it's in, in Photos: "Trips / 2024"
    if album.get("order"):
        out["order"] = album["order"]       # its place in Photos' sidebar, per folder level
    return out


def _album_cover(lib: Library, album: dict) -> str | None:
    """The album's newest photo that has a file (albums list oldest first)."""
    for uuid in reversed(album["uuids"]):
        a = lib.by_uuid.get(uuid)
        if a and (a.original or a.edited):
            return uuid
    return album["uuids"][-1] if album["uuids"] else None


def _asset_json(a: Asset) -> dict:
    """Compact per-asset payload; optional keys are omitted when empty."""
    out = {"u": a.uuid, "d": a.date, "w": a.width, "h": a.height,
           "m": a.is_movie, "l": bool(a.live), "e": bool(a.edited)}
    if not a.original and not a.edited:
        out["nf"] = True          # no file to download (only Photos' previews)
    elif not a.original:
        out["no"] = True          # edited version only: no original to offer
    if a.favorite:
        out["f"] = True
    if a.kinds:
        out["k"] = a.kinds
    if a.is_screenshot:
        out["ss"] = True
    if a.lat is not None and a.lon is not None and (a.lat or a.lon):
        out["g"] = [round(a.lat, 5), round(a.lon, 5)]
    if a.place:
        out["pl"] = a.place
    if a.persons:
        out["p"] = list(a.persons)
    if a.is_hidden:
        out["hd"] = True  # the page shows these only under "Hidden", like Photos
    return out


def _info_json(lib: Library, a: Asset) -> dict:
    out = {"name": a.filename, "width": a.width, "height": a.height, "edited": bool(a.edited)}
    rel = a.original or a.edited
    if rel:
        try:
            out["bytes"] = (lib.path / rel).stat().st_size
        except OSError:
            pass
    e = a.exif or {}
    make, model = (e.get("make") or "").strip(), (e.get("model") or "").strip()
    # "Apple iPhone 15 Pro", but not "Canon Canon EOS R6"
    camera = model if make and model.lower().startswith(make.lower()) else " ".join(x for x in (make, model) if x)
    if camera:
        out["camera"] = camera
    for key in ("lens", "focal", "aperture", "iso", "shutter", "fps", "duration", "codec"):
        if e.get(key) is not None:
            out[key] = e[key]
    return out


def _people_json(lib: Library) -> list[dict]:
    counts = [0] * len(lib.people)
    for a in lib.assets:
        if a.is_hidden:
            continue
        for i in a.persons:
            if i < len(counts):
                counts[i] += 1
    return [{"name": p["name"], "face": p["face"], "count": c}
            for p, c in zip(lib.people, counts)]
