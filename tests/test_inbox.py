import json

import pytest

import photos_share.inbox as inbox_mod
from photos_share.inbox import Inbox


@pytest.fixture
def inbox(tmp_path, monkeypatch):
    ib = Inbox(tmp_path / "Inbox")
    lib = tmp_path / "Lib.photoslibrary"
    (lib / "database").mkdir(parents=True)
    (lib / "database" / "Photos.sqlite").write_bytes(b"x")
    monkeypatch.setattr(inbox_mod.iphone, "library_items",
                        lambda p: [["img_0001.heic", 100, 1_700_000_000.0], ["img_0002.mov", 50, None]])
    import photos_share.dedupe as dedupe
    monkeypatch.setattr(dedupe, "system_library", lambda: lib)
    return ib


@pytest.fixture
def client(make_client, inbox):
    c, _ = make_client(inbox=inbox)
    return c


def test_info_says_whether_photos_can_be_sent(make_client, client):
    assert client.get("/api/info").json()["inbox"] is True
    info = client.get("/api/info").json()
    assert info["inbox_library"] == "Lib" and info["inbox_library_is_system"] is True
    plain, _ = make_client()
    assert plain.get("/api/info").json()["inbox"] is False
    assert plain.put("/api/inbox/a/x.heic", content=b"1").status_code == 404   # no inbox: no route


def test_check_finds_what_the_library_has(client):
    items = [{"id": "a", "name": "IMG_0001.HEIC", "size": 100, "date": 1_700_000_000 + 3 * 3600},  # other zone
             {"id": "b", "name": "IMG_0001.HEIC", "size": 101, "date": 1_700_000_000},            # size differs
             {"id": "c", "name": "IMG_0002.MOV", "size": 50, "date": 5},                           # no date in library
             {"id": "d", "name": "IMG_0001.HEIC", "size": 100, "date": 1_700_000_000 + 3 * 86400}]  # days apart
    assert client.post("/api/inbox/check", json={"items": items}).json() == {"have": ["a", "c"]}


def test_upload_then_complete(client, inbox):
    assert client.post("/api/inbox/status", json={"ids": ["A1"]}).json() == {"A1": {"state": "missing"}}
    assert client.put("/api/inbox/A1/IMG_1.HEIC", content=b"photo").status_code == 200
    assert client.put("/api/inbox/A1/IMG_1.MOV", content=b"video").status_code == 200
    assert client.post("/api/inbox/status", json={"ids": ["A1"]}).json()["A1"]["state"] == "receiving"
    manifest = {"name": "IMG_1.HEIC", "date": 1.0, "favorite": True, "albums": ["Trip"],
                "parts": [{"type": "photo", "file": "IMG_1.HEIC"}, {"type": "pairedVideo", "file": "IMG_1.MOV"}]}
    assert client.post("/api/inbox/A1/done", json=manifest).status_code == 200
    saved = json.loads((inbox.root / "A1" / "manifest.json").read_text())
    assert saved["favorite"] is True and saved["albums"] == ["Trip"] and len(saved["parts"]) == 2
    assert (inbox.root / "A1" / "IMG_1.HEIC").read_bytes() == b"photo"
    assert client.post("/api/inbox/status", json={"ids": ["A1"]}).json()["A1"]["state"] == "waiting"
    (inbox.root / "A1" / "result.json").write_text(json.dumps({"state": "imported"}))
    assert client.post("/api/inbox/status", json={"ids": ["A1"]}).json()["A1"]["state"] == "imported"
    # Complete: no more parts for it.
    assert client.put("/api/inbox/A1/IMG_2.HEIC", content=b"x").status_code == 400


@pytest.mark.parametrize("item_id, name", [("../x", "a.heic"), ("A1", "..%2Fx"), ("A1", "manifest.json")])
def test_refuses_paths_outside_the_inbox(client, inbox, item_id, name):
    assert client.put(f"/api/inbox/{item_id}/{name}", content=b"x").status_code in (400, 404)
    assert not (inbox.root.parent / "x").exists()


def test_complete_needs_every_part_and_known_types(client):
    client.put("/api/inbox/A2/IMG_1.HEIC", content=b"photo")
    missing = {"parts": [{"type": "photo", "file": "IMG_1.HEIC"}, {"type": "pairedVideo", "file": "IMG_1.MOV"}]}
    assert "hasn't arrived" in client.post("/api/inbox/A2/done", json=missing).json()["error"]
    odd = {"parts": [{"type": "script", "file": "IMG_1.HEIC"}]}
    assert client.post("/api/inbox/A2/done", json=odd).status_code == 400


def test_a_chosen_library_is_used(client, inbox, tmp_path):
    other = tmp_path / "Other.photoslibrary"
    other.mkdir()
    inbox.root.mkdir(parents=True, exist_ok=True)
    (inbox.root / "config.json").write_text(json.dumps({"library": str(other)}))
    info = client.get("/api/info").json()
    assert info["inbox_library"] == "Other" and info["inbox_library_is_system"] is False


def test_sharing_mode_decides_whether_photos_can_be_sent(libs_dir, monkeypatch):
    from photos_share import share as share_mod
    from photos_share.share import Share, ShareConfig
    monkeypatch.setattr(share_mod, "tailscale_cli", lambda: "/usr/bin/true")
    monkeypatch.setattr(share_mod, "tailscale_name", lambda: "mac.tail1.ts.net")
    seen = {}
    import photos_share.server as server_mod
    monkeypatch.setattr(server_mod, "create_app", lambda *a: seen.setdefault("inbox", a[4]) or object())
    for mode, has in (("tailscale", True), ("funnel", False)):
        seen.clear()
        try:
            Share(ShareConfig(path=libs_dir, mode=mode, password="long-enough")).server()
        except Exception:
            pass
        assert (seen.get("inbox") is not None) is has, mode


def test_check_says_when_the_library_cant_be_read(client, monkeypatch):
    def blocked(path):
        raise OSError("Operation not permitted")
    monkeypatch.setattr(inbox_mod.iphone, "library_items", blocked)
    out = client.post("/api/inbox/check", json={"items": [{"id": "a", "name": "x", "size": 1}]}).json()
    assert out["have"] == [] and "Full Disk Access" in out["error"]
