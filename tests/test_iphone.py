import json
import types
from datetime import datetime, timezone

import photos_share.iphone as iphone


def _photo(name, size, when):
    return types.SimpleNamespace(original_filename=name, original_filesize=size,
                                 date=datetime.fromtimestamp(when, timezone.utc) if when else None)


def test_library_items_lists_name_size_and_date(monkeypatch):
    photos = [_photo("IMG_0001.HEIC", 2_000_000, 1_700_000_000), _photo("IMG_0002.MOV", 9_000, None),
              _photo(None, 5, 1), _photo("NOSIZE.JPG", 0, 1)]
    fake = types.SimpleNamespace(PhotosDB=lambda **kw: types.SimpleNamespace(photos=lambda: photos))
    monkeypatch.setitem(__import__("sys").modules, "osxphotos", fake)
    assert iphone.library_items("/x") == [["img_0001.heic", 2_000_000, 1_700_000_000.0],
                                          ["img_0002.mov", 9_000, None]]


def test_main_reports_a_missing_library(monkeypatch, capsys):
    monkeypatch.setattr(iphone.dedupe, "system_library", lambda: None)
    try:
        iphone.main(["--json"])
    except SystemExit as e:
        assert e.code == 1
    assert "System Photo Library" in json.loads(capsys.readouterr().out)["error"]


def test_verify_needs_an_exact_match(monkeypatch, tmp_path):
    import osxphotos.fingerprint as fpmod
    photo, video, other = tmp_path / "IMG_1.HEIC", tmp_path / "IMG_2.MOV", tmp_path / "IMG_3.HEIC"
    photo.write_bytes(b"p" * 10)
    video.write_bytes(b"v" * 20)
    other.write_bytes(b"o" * 30)
    monkeypatch.setattr(fpmod, "fingerprint", lambda f: {"IMG_1.HEIC": "FP1", "IMG_3.HEIC": "FP3"}.get(f.name))
    lib = [types.SimpleNamespace(fingerprint="FP1", original_filename="IMG_1.HEIC", original_filesize=10),
           types.SimpleNamespace(fingerprint=None, original_filename="IMG_2.MOV", original_filesize=20),
           # Same name and size as IMG_3 but a different fingerprint: a photo isn't matched by name.
           types.SimpleNamespace(fingerprint="OTHER", original_filename="IMG_3.HEIC", original_filesize=30)]
    got = {r["path"].rsplit("/", 1)[1]: (r["in_library"], r["how"])
           for r in iphone.verify([str(photo), str(video), str(other)], lib)}
    assert got == {"IMG_1.HEIC": (True, "fingerprint"), "IMG_2.MOV": (True, "name and size"),
                   "IMG_3.HEIC": (False, None)}


def test_verify_a_video_needs_the_exact_size(monkeypatch, tmp_path):
    import osxphotos.fingerprint as fpmod
    video = tmp_path / "IMG_2.MOV"
    video.write_bytes(b"v" * 21)
    monkeypatch.setattr(fpmod, "fingerprint", lambda f: None)
    lib = [types.SimpleNamespace(fingerprint=None, original_filename="IMG_2.MOV", original_filesize=20)]
    assert iphone.verify([str(video)], lib)[0]["in_library"] is False


def test_privacy_block_is_explained(monkeypatch, capsys, tmp_path):
    def blocked(path):
        try:
            raise PermissionError("[Errno 1] Operation not permitted: 'Photos.sqlite'")
        except PermissionError as e:
            raise OSError("Error copying Photos.sqlite") from e
    monkeypatch.setattr(iphone.dedupe, "system_library", lambda: tmp_path)
    monkeypatch.setattr(iphone, "library_items", blocked)
    try:
        iphone.main(["--json"])
    except SystemExit as e:
        assert e.code == 1
    assert "Full Disk Access" in json.loads(capsys.readouterr().out)["error"]
