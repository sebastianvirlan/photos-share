import os

import pytest


def test_index_and_static(client):
    assert client.get("/").status_code == 200
    r = client.get("/static/app.js")
    assert r.status_code == 200
    assert r.headers["cache-control"] == "no-cache"


def test_libraries_list(client):
    libs = {lib["name"]: lib for lib in client.get("/api/libraries").json()}
    assert libs["Fake"]["state"] == "ready" and libs["Fake"]["count"] == 4
    assert libs["Fake"]["cover"] == "P1" and libs["Fake"]["available"] is True
    assert libs["Fake"]["rev"] == 1
    assert libs["Second"]["state"] == "closed"


def test_library_payload(client, fake_id):
    data = client.get(f"/api/libraries/{fake_id}").json()
    assets = {a["u"]: a for a in data["assets"]}
    assert list(assets) == ["P1", "P2", "MV", "LV"]
    p1 = assets["P1"]
    assert p1["f"] is True and p1["k"] == "s" and p1["g"] == [44.43, 26.1]
    assert p1["pl"] == "Bucharest, Romania" and p1["p"] == [0]
    assert assets["P2"]["e"] is True and "f" not in assets["P2"]   # empty keys omitted
    assert assets["MV"]["m"] is True and assets["LV"]["l"] is True
    assert data["people"][0] == {"name": "Ana", "face": {"u": "P1", "x": 0.5, "y": 0.4, "s": 0.2},
                                 "count": 1}
    assert data["people"][1]["count"] == 0  # only appears on a hidden screenshot
    assert data["albums"] == [{"title": "Trip", "uuids": ["P1"], "cover": "P1"}]
    assert data["downloads"] is False and data["rev"] == 1


def test_unknown_library(client):
    assert client.get("/api/libraries/nope").status_code == 404


@pytest.mark.parametrize("kind", ["thumb", "photo"])
def test_images_are_jpeg(client, fake_id, kind):
    r = client.get(f"/{kind}/{fake_id}/P1")
    assert r.status_code == 200
    assert r.headers["content-type"] == "image/jpeg"
    assert r.content[:2] == b"\xff\xd8"


def test_edited_version_is_used_for_full_photo(client, fake_id, libs_dir):
    client.get(f"/photo/{fake_id}/P2")
    # The rendition came from the edited file: removing the original changes nothing.
    os.remove(libs_dir / "Fake.photoslibrary" / "originals" / "P" / "P2.jpeg")
    assert client.get(f"/photo/{fake_id}/P2").status_code == 200


@pytest.mark.parametrize("path", [
    "/thumb/{id}/nope", "/photo/{id}/SS",                 # unknown, hidden screenshot
    "/thumb/{id}/..%2F..%2Fdatabase%2FPhotos.sqlite",     # traversal attempts
    "/static/..%2Flibrary.py", "/static/../library.py",
    "/video/{id}/P1",                                     # not a video
    "/live/{id}/P1",                                      # not a Live Photo
])
def test_not_found(client, fake_id, path):
    assert client.get(path.format(id=fake_id)).status_code == 404


def test_video_original_supports_range_requests(client, fake_id):
    assert client.get(f"/video-status/{fake_id}/MV").json() == {"state": "ready", "copy": False}
    r = client.get(f"/video/{fake_id}/MV", headers={"Range": "bytes=0-99"})
    assert r.status_code == 206 and len(r.content) == 100


def test_live_photo_motion(client, fake_id):
    r = client.get(f"/live/{fake_id}/LV")
    assert r.status_code == 200 and r.content[4:8] == b"ftyp"


def test_downloads_off_by_default(client, fake_id):
    assert client.get(f"/original/{fake_id}/P1").status_code == 404


def test_downloads_use_original_filename(make_client, fake_id):
    client, _ = make_client(downloads=True)
    r = client.get(f"/original/{fake_id}/P1")
    assert r.status_code == 200
    assert 'filename="IMG_0001.JPG"' in r.headers["content-disposition"]


def test_download_gives_the_edited_version_when_there_is_one(make_client, fake_id):
    client, _ = make_client(downloads=True)
    r = client.get(f"/download/{fake_id}/P2")           # edited
    assert r.status_code == 200
    from urllib.parse import unquote
    assert unquote(r.headers["content-disposition"]).endswith("P2_edited (edited).jpeg")
    r = client.get(f"/download/{fake_id}/P1")           # not edited: the original
    assert 'filename="IMG_0001.JPG"' in r.headers["content-disposition"]
    off, _ = make_client()
    assert off.get(f"/download/{fake_id}/P1").status_code == 404


def test_screenshots_option(make_client, fake_id):
    client, _ = make_client(screenshots=True)
    assert client.get(f"/thumb/{fake_id}/SS").status_code == 200


def test_unplugged_drive(client, fake_id, libs_dir):
    assert client.get(f"/thumb/{fake_id}/P1").status_code == 200   # now cached
    os.rename(libs_dir / "Fake.photoslibrary", libs_dir / "away")
    os.rename(libs_dir / "Second.photoslibrary", libs_dir / "away2")
    libs = {lib["name"]: lib for lib in client.get("/api/libraries").json()}
    assert libs["Fake"]["available"] is False
    assert client.get(f"/api/libraries/{fake_id}").json()["available"] is False
    assert client.get(f"/thumb/{fake_id}/P1").status_code == 200   # served from cache
    assert client.get(f"/photo/{fake_id}/P2").status_code == 404   # never cached
    second = libs["Second"]["id"]
    r = client.get(f"/api/libraries/{second}")
    assert r.status_code == 503 and r.json()["state"] == "unavailable"
    os.rename(libs_dir / "away", libs_dir / "Fake.photoslibrary")
    assert client.get(f"/photo/{fake_id}/P2").status_code == 200   # back once plugged in


def test_hidden_photos_flagged_and_kept_out_of_people_counts(make_client, fake_id):
    client, _ = make_client(hidden=True)
    data = client.get(f"/api/libraries/{fake_id}").json()
    hd = next(a for a in data["assets"] if a["u"] == "HD")
    assert hd["hd"] is True
    assert all("hd" not in a for a in data["assets"] if a["u"] != "HD")
    assert data["people"][0]["count"] == 1      # Ana: P1 only, not the hidden HD
    assert client.get(f"/thumb/{fake_id}/HD").status_code == 200


def test_hidden_photos_unreachable_without_option(client, fake_id):
    assert client.get(f"/thumb/{fake_id}/HD").status_code == 404


# ---- first visits: Photos' own preview at once, the proper thumbnail made behind it ----------

def _add_preview(libs_dir, uuid, name="_1_102_o.jpeg"):
    from conftest import _jpeg
    d = libs_dir / "Fake.photoslibrary" / "resources" / "derivatives" / "masters" / uuid[0]
    d.mkdir(parents=True, exist_ok=True)
    _jpeg(d / f"{uuid}{name}")


def test_first_thumbnail_is_photos_preview_not_kept_by_browser(make_client, fake_id, libs_dir):
    import time
    from photos_share import media
    _add_preview(libs_dir, "P1")
    client, col = make_client()
    r = client.get(f"/thumb/{fake_id}/P1")
    assert r.status_code == 200 and r.headers["cache-control"] == "no-store"
    lib = col.get(fake_id)
    out = media._thumb_path(lib, lib.by_uuid["P1"])
    for _ in range(100):               # made in the background
        if out.exists():
            break
        time.sleep(0.05)
    assert out.exists()
    r = client.get(f"/thumb/{fake_id}/P1")
    assert r.headers["cache-control"].startswith("private, max-age")   # the proper one now


def test_previews_folders_listed_once(make_client, fake_id, libs_dir, monkeypatch):
    import os
    from photos_share import library
    _add_preview(libs_dir, "P1")
    _add_preview(libs_dir, "P2")
    client, col = make_client()
    lib = col.get(fake_id)
    lib.ensure_open()
    calls = []
    real = os.listdir
    monkeypatch.setattr(library.os, "listdir", lambda d: calls.append(d) or real(d))
    assert lib.derivatives("P1") and lib.derivatives("P2") and not lib.derivatives("MV")
    first = len(calls)
    assert first <= 4                  # each folder once (2 roots + 2 subfolders here)
    lib.derivatives("P1")
    assert len(calls) == first         # not again per photo


def test_thumbnails_prepared_ahead(make_client, fake_id):
    import time
    from photos_share import media
    client, col = make_client()
    assert client.get(f"/api/libraries/{fake_id}").status_code in (200, 202)
    lib = col.get(fake_id)
    for _ in range(100):
        if lib.state == "ready":
            break
        time.sleep(0.05)
    client.get(f"/api/libraries/{fake_id}")
    want = [media._thumb_path(lib, a) for a in lib.assets if not a.is_movie]
    for _ in range(200):
        if all(p.exists() for p in want):
            break
        time.sleep(0.05)
    assert all(p.exists() for p in want)


def test_missing_original_gives_a_readable_page_and_is_flagged(make_client, fake_id, libs_dir, caplog):
    client, col = make_client(downloads=True)
    lib = col.get(fake_id)
    client.get(f"/api/libraries/{fake_id}")
    (libs_dir / "Fake.photoslibrary" / "originals" / "P" / "P2.jpeg").unlink()   # edited photo
    r = client.get(f"/original/{fake_id}/P2")
    assert r.status_code == 404 and r.headers["content-type"].startswith("text/html")
    assert "isn’t available" in r.text
    assert "Original file missing" in caplog.text and "originals/P/P2.jpeg" in caplog.text
    assert client.get(f"/download/{fake_id}/P2").status_code == 200   # the edited version still

    from dataclasses import replace
    from photos_share.server import _asset_json
    edited_only = replace(lib.by_uuid["P2"], original=None)   # Photos has no original recorded
    assert _asset_json(edited_only).get("no") is True and "nf" not in _asset_json(edited_only)
    nothing = replace(edited_only, edited=None)
    assert _asset_json(nothing).get("nf") is True


def test_library_cover_skips_items_without_files(make_client, fake_id):
    from dataclasses import replace
    client, col = make_client()
    client.get(f"/api/libraries/{fake_id}")
    lib = col.get(fake_id)
    first = lib.assets[0]
    lib.assets[0] = replace(first, original=None, edited=None)
    cover = next(l for l in client.get("/api/libraries").json() if l["id"] == fake_id)["cover"]
    assert cover == lib.assets[1].uuid


def test_album_cover_is_newest_photo_with_a_file(make_client, fake_id):
    from dataclasses import replace
    from photos_share.server import _album_cover
    client, col = make_client()
    client.get(f"/api/libraries/{fake_id}")
    lib = col.get(fake_id)
    al = {"title": "X", "uuids": ["P2", "P1"]}           # oldest first
    assert _album_cover(lib, al) == "P1"
    lib.by_uuid["P1"] = replace(lib.by_uuid["P1"], original=None, edited=None)
    assert _album_cover(lib, al) == "P2"                 # skips the one with no file


def test_small_thumbnail_is_photos_own_preview(make_client, fake_id, libs_dir):
    _add_preview(libs_dir, "P1", "_1_102_o.jpeg")
    client, _ = make_client()
    r = client.get(f"/thumb/{fake_id}/P1?size=small")
    assert r.status_code == 200 and r.headers["cache-control"].startswith("private, max-age")
    preview = libs_dir / "Fake.photoslibrary/resources/derivatives/masters/P/P1_1_102_o.jpeg"
    assert r.content == preview.read_bytes()


def test_album_folder_is_sent_when_it_has_one(make_client, fake_id):
    client, col = make_client()
    client.get(f"/api/libraries/{fake_id}")
    lib = col.get(fake_id)
    lib.albums[0] = {**lib.albums[0], "folder": "Travel / 2024", "order": [3, 1, 2]}
    lib.rev += 1      # as a re-index does: the listing is made again
    albums = client.get(f"/api/libraries/{fake_id}").json()["albums"]
    assert albums[0]["folder"] == "Travel / 2024"
    assert albums[0]["order"] == [3, 1, 2]                   # its place in Photos' sidebar
    assert all("folder" not in al for al in albums[1:])     # none for albums outside folders


def test_photo_info_for_the_iphone_app(client, fake_id):
    client.get(f"/api/libraries/{fake_id}")
    info = client.get(f"/api/libraries/{fake_id}/info/P1").json()
    assert info["name"] == "IMG_0001.JPG" and info["width"] == 64 and info["bytes"] > 0
    assert info["camera"] == "Apple iPhone 15 Pro"         # the make isn't said twice
    assert info["aperture"] == 1.78 and info["iso"] == 64 and info["shutter"] == 0.00833
    plain = client.get(f"/api/libraries/{fake_id}/info/P2").json()
    assert "camera" not in plain and plain["edited"] is True
    assert client.get(f"/api/libraries/{fake_id}/info/HD").status_code == 404   # hidden: not shared
    assert client.get(f"/api/libraries/{fake_id}/info/nope").status_code == 404
