import json
import sys
import types
from datetime import datetime, timezone
from pathlib import Path

import pytest

from photos_share import importer


def adj(*ops):
    return types.SimpleNamespace(adjustments=[{"identifier": o} for o in ops])


@pytest.fixture(autouse=True)
def _no_waiting(monkeypatch, request):
    monkeypatch.setattr(importer, "ARRIVE_WAIT", 0)
    # Most tests fake one photo list for every library; the guard has its own tests.
    if "real_guard" not in request.keywords:
        monkeypatch.setattr(importer, "already_in", lambda dst, photos: set())


def photo(uuid, name=None, edited_ops=None, **kw):
    base = dict(uuid=uuid, original_filename=name or f"IMG_{uuid}.HEIC",
                hasadjustments=edited_ops is not None, adjustments=adj(*(edited_ops or [])),
                date=datetime(2024, 5, 1, 10, 0, tzinfo=timezone.utc), ismovie=False,
                live_photo=False, favorite=False, hidden=False, albums=[], title=None,
                description=None, keywords=[], location=(None, None), fingerprint=f"fp-{uuid}",
                original_filesize=100, path=f"/lib/{uuid}.heic", path_live_photo=None,
                has_raw=False, path_raw=None)
    return types.SimpleNamespace(**{**base, **kw})


# ---- what counts as an edit ------------------------------------------------------------

@pytest.mark.parametrize("ops,real", [
    (None, False), (["DepthEffect"], False), (["PortraitEffect", "Orientation"], False),
    (["Crop"], True), (["DepthEffect", "SmartTone"], True), ([], True),  # undecoded → real
])
def test_has_real_edit(ops, real):
    assert importer.has_real_edit(photo("A", edited_ops=ops)) is real


# ---- batching ------------------------------------------------------------------------

def test_batches_respect_size_and_unique_filenames():
    ps = [photo(str(i)) for i in range(120)]
    assert [len(b) for b in importer.batches(ps, 50)] == [50, 50, 20]
    dup = [photo("1", "IMG_1.HEIC"), photo("2", "img_1.heic"), photo("3", "IMG_3.HEIC")]
    assert [[p.uuid for p in b] for b in importer.batches(dup)] == [["1"], ["2", "3"]]


# ---- exporting -----------------------------------------------------------------------

@pytest.fixture
def exports(monkeypatch, tmp_path):
    calls = []

    class Exporter:
        def __init__(self, p):
            self.p = p

        def export(self, folder, options):
            calls.append((self.p.uuid, options.edited, options.live_photo, options.raw_photo,
                          options.export_aae))
            stem = f"{self.p.uuid}{'_edited' if options.edited else ''}"
            return types.SimpleNamespace(exported=[f"{folder}/{stem}.heic", f"{folder}/{stem}.AAE"])

    import osxphotos.photoexporter as pe
    monkeypatch.setattr(pe, "PhotoExporter", Exporter)
    return calls


@pytest.mark.parametrize("mode,expect", [
    ("skip", []), ("flatten", [True]), ("both", [False, True])])
def test_export_modes_for_edited_photos(exports, tmp_path, mode, expect):
    files = importer.export_photo(photo("E", edited_ops=["Crop"]), tmp_path, mode)
    assert [c[1] for c in exports] == expect
    assert all(c[2] and c[3] and not c[4] for c in exports)  # live+raw on, never AAE
    assert not any(f.suffix.lower() == ".aae" for f in files)


def test_unedited_photo_exports_original_only(exports, tmp_path):
    importer.export_photo(photo("U", edited_ops=["DepthEffect"]), tmp_path, "flatten")
    assert [c[1] for c in exports] == [False]


# ---- carrying details across -----------------------------------------------------------

class Imported:
    def __init__(self, name="IMG_A.HEIC", **kw):
        self.filename, self.favorite, self.title, self.description = name, False, None, None
        self.keywords, self.location = [], (None, None)
        self.date = datetime(2024, 5, 1, 12, 0)
        self.__dict__.update(kw)


class FakeAlbum:
    def __init__(self, name):
        self.name, self.added = name, []

    def add(self, photos):
        self.added += photos


class FakeLibrary:
    def __init__(self, existing=()):
        self.albums = {n: FakeAlbum(n) for n in existing}
        self.created = []

    def album(self, name, top_level=False):
        return self.albums.get(name)

    def create_album(self, name):
        self.created.append(name)
        self.albums[name] = FakeAlbum(name)
        return self.albums[name]


def test_apply_details():
    src = photo("A", favorite=True, title="Beach", description="Day one", keywords=["sea"],
                location=(44.4, 26.1), albums=["Trip", "Best"])
    imp = Imported()
    lib = FakeLibrary(existing=["Best"])
    importer.apply_details(imp, src, {}, lib)
    assert (imp.favorite, imp.title, imp.description, imp.keywords) == (True, "Beach", "Day one", ["sea"])
    assert imp.location == (44.4, 26.1)
    assert imp.date == src.date.astimezone().replace(tzinfo=None)  # adjusted date carried
    assert lib.created == ["Trip"]                                  # only missing albums made
    assert lib.albums["Trip"].added == [imp] and lib.albums["Best"].added == [imp]


def test_apply_details_leaves_matching_values_alone():
    src = photo("A")
    imp = Imported(date=src.date.astimezone().replace(tzinfo=None))
    before = dict(imp.__dict__)
    importer.apply_details(imp, src, {}, FakeLibrary())
    assert imp.__dict__ == before


# ---- a whole run, with Photos and osxphotos faked ---------------------------------------

def test_run_import(monkeypatch, tmp_path):
    src_photos = [photo("A", favorite=True), photo("B"), photo("E", edited_ops=["Crop"]),
                  photo("M"), photo("X")]
    monkeypatch.setattr(importer, "_photos", lambda p: src_photos)
    monkeypatch.setattr(importer, "_wait_for_library", lambda p: None)

    def fake_export(p, folder, mode):
        if p.uuid == "M":
            return []  # original missing
        f = folder / p.original_filename
        f.write_bytes(b"x")
        return [f]
    monkeypatch.setattr(importer, "export_photo", fake_export)

    staged_dirs, opened = [], []

    class Lib(FakeLibrary):
        def open(self, path):
            opened.append(path)

        def import_photos(self, paths, skip_duplicate_check=False):
            assert skip_duplicate_check is True     # a duplicate dialog would hang scripting
            staged_dirs.append(Path(paths[0]).parent)
            return [Imported(Path(x).name) for x in paths]

    monkeypatch.setitem(sys.modules, "photoscript", types.SimpleNamespace(PhotosLibrary=Lib))
    events = []
    out = importer.run_import(Path("/s.photoslibrary"), Path("/d.photoslibrary"),
                              ["A", "B", "E", "M"], "skip",
                              emit=lambda e, **d: events.append((e, d)))
    assert out["imported"] == 2 and out["requested"] == 3
    assert out["imported_uuids"] == ["A", "B"] and out["cancelled"] is False
    assert [s["uuid"] for s in out["skipped_edited"]] == ["E"]
    assert out["failed"] == [{"uuid": "M", "name": "IMG_M.HEIC", "reason": "the original file is missing"}]
    assert opened == ["/d.photoslibrary"]
    assert all(not d.exists() for d in staged_dirs)           # temp files removed
    assert events[0] == ("start", {"total": 3, "skipped_edited": 1})
    assert events[-1][0] == "done"


def test_plan(monkeypatch, tmp_path):
    from photos_share import dedupe
    src = [photo("A"), photo("B", edited_ops=["Crop"]), photo("H", hidden=True),
           photo("P", edited_ops=["DepthEffect"], albums=["Trip"])]
    dst = [photo("Z", fingerprint="fp-A")]  # A was imported already
    monkeypatch.setattr(importer, "_photos", lambda p: src if p.name == "s.photoslibrary" else dst)
    monkeypatch.setattr(dedupe, "thumbnail_map", lambda p: {"A": "/t/a.jpg"})
    out = importer.plan(Path("s.photoslibrary"), Path("d.photoslibrary")).to_json()
    items = {i["uuid"]: i for i in out["items"]}
    assert set(items) == {"A", "B", "P"}                      # hidden left out by default
    assert items["A"]["in_dest"] and not items["B"]["in_dest"]
    assert items["B"]["edited"] and not items["P"]["edited"]  # portrait effect isn't an edit
    assert items["A"]["thumb"] == "/t/a.jpg" and out["albums"] == ["Trip"]
    assert items["A"]["original"] == "/lib/A.heic"            # for the large preview
    with_hidden = importer.plan(Path("s.photoslibrary"), Path("d.photoslibrary"), True)
    assert "H" in {c.uuid for c in with_hidden.items}


def test_cli_plan_json(monkeypatch, tmp_path, capsys):
    from conftest import build_library
    s = build_library(tmp_path / "S.photoslibrary", assets=[], write_index=False)
    d = build_library(tmp_path / "D.photoslibrary", assets=[], write_index=False)
    monkeypatch.setattr(importer, "plan", lambda a, b, include_hidden=False: importer.Plan(a, b))
    importer.main([str(s), str(d), "--plan", "--json"])
    out = json.loads(capsys.readouterr().out)
    assert (out["source_name"], out["dest_name"], out["items"]) == ("S", "D", [])
    with pytest.raises(SystemExit):
        importer.main([str(s), str(s), "--plan", "--json"])
    assert "same library" in json.loads(capsys.readouterr().out)["message"]


# ---- keeping edits: parts, checks, finishing ----------------------------------------------

@pytest.fixture
def lib(tmp_path):
    root = tmp_path / "S.photoslibrary"
    (root / "resources" / "renders" / "A").mkdir(parents=True)
    return root


def files_photo(lib, uuid="A1", edited=False, live=False, movie=False, render_ext=None, **kw):
    """A fake photo whose files exist on disk, like a real library."""
    def make(name):
        f = lib / "originals" / name
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_bytes(b"x" * 10)
        return str(f)
    p = photo(uuid, edited_ops=["Crop"] if edited else None, ismovie=movie,
              path=make(f"{uuid}.{'mov' if movie else 'heic'}"),
              live_photo=live, path_live_photo=make(f"{uuid}_live.mov") if live else None,
              path_edited=None, path_edited_live_photo=None, adjustments_path=None,
              _db=types.SimpleNamespace(library_path=str(lib)), **kw)
    if edited:
        p.adjustments_path = Path(make(f"{uuid}.plist"))  # osxphotos gives a Path here
        render = lib / "resources" / "renders" / uuid[0] / f"{uuid}_{'2_0' if movie else '1_201'}_a.{render_ext or ('mov' if movie else 'heic')}"
        render.write_bytes(b"e")
        if live:
            (lib / "resources" / "renders" / uuid[0] / f"{uuid}_2_100_a.mov").write_bytes(b"l")
    return p


def test_parts_unedited_and_live(lib):
    files, why = importer.parts(files_photo(lib, live=True))
    assert why is None and [f["type"] for f in files] == ["photo", "pairedVideo"]


def test_parts_edited_live_finds_renders_osxphotos_misses(lib):
    # HEIC original whose edit Photos saved as JPEG: osxphotos' path_edited is None
    p = files_photo(lib, edited=True, live=True, render_ext="jpeg")
    files, why = importer.parts(p)
    assert why is None
    assert [f["type"] for f in files] == ["photo", "pairedVideo", "adjustmentData",
                                          "fullSizePhoto", "fullSizePairedVideo"]
    assert files[3]["path"].endswith("_1_201_a.jpeg")
    assert files[4].get("optional") is True
    assert all(isinstance(f["path"], str) for f in files)  # JSON-safe


def test_parts_edited_video(lib):
    files, _ = importer.parts(files_photo(lib, edited=True, movie=True))
    assert [f["type"] for f in files] == ["video", "adjustmentData", "fullSizeVideo"]


def test_parts_reasons(lib):
    p = files_photo(lib, edited=True)
    for f in (lib / "resources" / "renders" / "A").iterdir():
        f.unlink()
    assert importer.parts(p) == ([], "it’s edited, but the edited photo file isn’t in the library "
                                     "(open it in Edit and click Done, so Photos saves it)")
    Path(p.adjustments_path).unlink()
    assert importer.parts(p) == ([], "it’s edited, but its edit recipe and the edited photo file "
                                     "aren’t in the library")
    p.path = "/missing.heic"
    assert importer.parts(p)[1] == "the original file isn’t in the library"


def test_manifest(monkeypatch, lib):
    ok = files_photo(lib, "A1", favorite=True, albums=["Trip", None], location=(1.0, 2.0))
    broken = files_photo(lib, "A2", edited=True)
    for f in (lib / "resources" / "renders" / "A").iterdir():
        f.unlink()
    monkeypatch.setattr(importer, "_photos", lambda p: [ok, broken, files_photo(lib, "A3")])
    out = importer.manifest(lib, ["A1", "A2"])
    assert [i["source_uuid"] for i in out["items"]] == ["A1"]
    item = out["items"][0]
    assert (item["favorite"], item["albums"], item["lat"], item["lon"]) == (True, ["Trip"], 1.0, 2.0)
    assert [p["uuid"] for p in out["problems"]] == ["A2"]
    json.dumps(out)


def test_compare(lib):
    s = files_photo(lib, "A1", edited=True, live=True)
    same = types.SimpleNamespace(**{**s.__dict__})
    assert importer.compare(s, same) == []
    lost = types.SimpleNamespace(**{**s.__dict__, "hasadjustments": False, "live_photo": False})
    assert importer.compare(s, lost) == ["Live Photo video", "the edit"]


def test_finish(monkeypatch, lib):
    a = files_photo(lib, "A1", title="Beach", keywords=["sea"])
    b = files_photo(lib, "A2", edited=True)
    made_a = types.SimpleNamespace(**{**a.__dict__, "uuid": "D1"})
    made_b = types.SimpleNamespace(**{**b.__dict__, "uuid": "D2", "hasadjustments": False})
    monkeypatch.setattr(importer, "_photos",
                        lambda p: [a, b] if p.name == "S.photoslibrary" else [made_a, made_b])
    monkeypatch.setattr(importer, "_wait_for_library", lambda p: None)
    set_on = {}

    class Photo:
        def __init__(self, uuid):
            self.uuid = uuid

        def __setattr__(self, k, v):
            set_on.setdefault(self.__dict__.get("uuid"), {})[k] = v
            object.__setattr__(self, k, v)

    opened = []
    monkeypatch.setitem(sys.modules, "photoscript", types.SimpleNamespace(
        Photo=Photo, PhotosLibrary=lambda: types.SimpleNamespace(open=opened.append)))
    run = {"requested": 3,
           "created": [{"source_uuid": "A1", "created": "D1/L0/001"},
                       {"source_uuid": "A2", "created": "D2/L0/001"}],
           "failed": [{"uuid": "A3", "name": "IMG_A3.HEIC", "reason": "Photos refused it"}]}
    events = []
    out = importer.finish(lib, lib.with_name("D.photoslibrary"), run,
                          emit=lambda e, **d: events.append((e, d)))
    assert out["imported"] == 2 and out["requested"] == 3
    assert out["imported_uuids"] == ["A1", "A2"]
    reasons = {f["uuid"]: f["reason"] for f in out["failed"]}
    assert reasons == {"A3": "Photos refused it", "A2": "imported, but differs: the edit"}
    assert set_on["D1"] == {"title": "Beach", "keywords": ["sea"]}
    assert opened == [str(lib.with_name("D.photoslibrary"))]
    assert events[-1][0] == "done"


def test_finish_without_details_never_opens_photos(monkeypatch, lib):
    a = files_photo(lib, "A1")
    monkeypatch.setattr(importer, "_photos", lambda p: [a] if p.name == "S.photoslibrary"
                        else [types.SimpleNamespace(**{**a.__dict__, "uuid": "D1"})])
    monkeypatch.setitem(sys.modules, "photoscript", None)  # importing it would fail
    out = importer.finish(lib, lib.with_name("D.photoslibrary"),
                          {"created": [{"source_uuid": "A1", "created": "D1/L0/001"}]})
    assert out["failed"] == [] and out["imported"] == 1


def test_plan_says_whether_dest_is_system(monkeypatch, tmp_path):
    from photos_share import dedupe
    monkeypatch.setattr(dedupe, "system_library", lambda: (tmp_path / "D.photoslibrary").resolve())
    assert importer.Plan(tmp_path / "S.photoslibrary", tmp_path / "D.photoslibrary").to_json()["dest_is_system"]
    assert not importer.Plan(tmp_path / "D.photoslibrary", tmp_path / "S.photoslibrary").to_json()["dest_is_system"]


def test_run_import_cancel_reports_what_was_imported(monkeypatch):
    src_photos = [photo(str(i)) for i in range(60)]   # two batches
    monkeypatch.setattr(importer, "_photos", lambda p: src_photos)
    monkeypatch.setattr(importer, "_wait_for_library", lambda p: None)

    def fake_export(p, folder, mode):
        f = folder / p.original_filename
        f.write_bytes(b"x")
        return [f]
    monkeypatch.setattr(importer, "export_photo", fake_export)
    calls = []

    class Lib(FakeLibrary):
        def open(self, path):
            pass

        def import_photos(self, paths, skip_duplicate_check=False):
            calls.append(len(paths))
            if len(calls) == 2:
                raise KeyboardInterrupt   # Cancel during the second batch
            return [Imported(Path(x).name) for x in paths]

    monkeypatch.setitem(sys.modules, "photoscript", types.SimpleNamespace(PhotosLibrary=Lib))
    out = importer.run_import(Path("/s.photoslibrary"), Path("/d.photoslibrary"),
                              [p.uuid for p in src_photos])
    assert out["cancelled"] is True
    assert out["imported_uuids"] == [str(i) for i in range(50)]


def test_edited_video_found_under_other_names(lib):
    p = files_photo(lib, "A5", edited=True, movie=True)
    for f in (lib / "resources" / "renders" / "A").iterdir():
        f.unlink()
    (lib / "resources" / "renders" / "A" / "A5_2_100_a.MOV").write_bytes(b"v")
    (lib / "resources" / "renders" / "A" / "A5_2_100_a.plist").write_bytes(b"p")  # not a video
    assert importer.edited_image(p).endswith("A5_2_100_a.MOV")


# ---- safety: free space, stopping early ---------------------------------------------------

def test_check_space(tmp_path):
    f = tmp_path / "a.heic"
    f.write_bytes(b"x" * 1000)
    importer.check_space(Path("/Volumes/My Disk/D.photoslibrary"), [f], free=2 << 30)
    with pytest.raises(importer.NotEnoughSpace, match="Not enough space on “My Disk”"):
        importer.check_space(Path("/Volumes/My Disk/D.photoslibrary"), [f], free=500 << 20)


def test_free_space_of_a_library_not_made_yet(tmp_path):
    assert importer.free_space(tmp_path / "nope" / "D.photoslibrary") > 0


def test_stop_reason_says_when_the_disk_is_full():
    full = importer.stop_reason(Path("/Volumes/Passport/D.photoslibrary"), 10, free=10 << 20)
    assert full.startswith("“Passport” is full") and "last 10 photos" in full
    other = importer.stop_reason(Path("/Volumes/Passport/D.photoslibrary"), 5, free=50 << 30)
    assert other.startswith("Photos refused the last 5 photos in a row")


def test_manifest_refuses_when_the_destination_is_full(monkeypatch, lib):
    monkeypatch.setattr(importer, "_photos", lambda p: [files_photo(lib, "A1")])
    monkeypatch.setattr(importer, "free_space", lambda p: 100)
    with pytest.raises(importer.NotEnoughSpace):
        importer.manifest(lib, ["A1"], lib.with_name("D.photoslibrary"))
    assert importer.manifest(lib, ["A1"])["items"]       # no destination given: no check


def test_run_import_stops_when_photos_refuses_everything(monkeypatch):
    src_photos = [photo(str(i)) for i in range(150)]   # three batches
    monkeypatch.setattr(importer, "_photos", lambda p: src_photos)
    monkeypatch.setattr(importer, "_wait_for_library", lambda p: None)
    monkeypatch.setattr(importer, "free_space", lambda p: 0)

    def fake_export(p, folder, mode):
        f = folder / p.original_filename
        f.write_bytes(b"x")
        return [f]
    monkeypatch.setattr(importer, "export_photo", fake_export)
    calls = []

    class Lib(FakeLibrary):
        def open(self, path):
            pass

        def import_photos(self, paths, skip_duplicate_check=False):
            calls.append(len(paths))
            return [Imported(Path(x).name) for x in paths] if len(calls) == 1 else []

    monkeypatch.setitem(sys.modules, "photoscript", types.SimpleNamespace(PhotosLibrary=Lib))
    monkeypatch.setattr(importer, "check_space", lambda dst, paths: None)
    out = importer.run_import(Path("/s.photoslibrary"), Path("/d.photoslibrary"),
                              [p.uuid for p in src_photos])
    assert len(calls) == 2                               # the third batch was never tried
    assert out["imported"] == 50 and "is full" in out["stopped"]


def test_run_import_checks_space_first(monkeypatch):
    monkeypatch.setattr(importer, "_photos", lambda p: [photo("A")])
    monkeypatch.setattr(importer, "free_space", lambda p: 0)
    monkeypatch.setitem(sys.modules, "photoscript", types.SimpleNamespace(
        PhotosLibrary=lambda: pytest.fail("Photos shouldn’t be opened")))
    with pytest.raises(importer.NotEnoughSpace):
        importer.run_import(Path("/s.photoslibrary"), Path("/d.photoslibrary"), ["A"])


def test_finish_explains_a_stopped_run(monkeypatch, lib):
    a = files_photo(lib, "A1")
    monkeypatch.setattr(importer, "_photos", lambda p: [a] if p.name == "S.photoslibrary"
                        else [types.SimpleNamespace(**{**a.__dict__, "uuid": "D1"})])
    monkeypatch.setattr(importer, "free_space", lambda p: 0)
    out = importer.finish(lib, lib.with_name("D.photoslibrary"),
                          {"created": [{"source_uuid": "A1", "created": "D1/L0/001"}], "refused": 5})
    assert "is full" in out["stopped"]
    out = importer.finish(lib, lib.with_name("D.photoslibrary"),
                          {"created": [{"source_uuid": "A1", "created": "D1/L0/001"}]})
    assert out["stopped"] is None


def test_run_import_reports_photos_that_photos_silently_left_out(monkeypatch):
    src_photos = [photo("A"), photo("B"), photo("C")]
    monkeypatch.setattr(importer, "_photos", lambda p: src_photos)
    monkeypatch.setattr(importer, "_wait_for_library", lambda p: None)
    monkeypatch.setattr(importer, "check_space", lambda dst, paths: None)

    def fake_export(p, folder, mode):
        f = folder / p.original_filename
        f.write_bytes(b"x")
        return [f]
    monkeypatch.setattr(importer, "export_photo", fake_export)

    class Lib(FakeLibrary):
        def open(self, path):
            pass

        def import_photos(self, paths, skip_duplicate_check=False):
            return [Imported(Path(x).name) for x in paths if "IMG_A" in x]   # B and C refused

    monkeypatch.setitem(sys.modules, "photoscript", types.SimpleNamespace(PhotosLibrary=Lib))
    monkeypatch.setattr(importer, "find_arrived", lambda dst, names, since: {})  # not there either
    out = importer.run_import(Path("/s.photoslibrary"), Path("/d.photoslibrary"), ["A", "B", "C"])
    assert out["imported_uuids"] == ["A"]
    assert {f["uuid"]: f["reason"] for f in out["failed"]} == {"B": importer.NOT_IMPORTED,
                                                               "C": importer.NOT_IMPORTED}


def test_run_import_reports_photos_it_cant_find(monkeypatch):
    monkeypatch.setattr(importer, "_photos", lambda p: [photo("A")])
    monkeypatch.setattr(importer, "check_space", lambda dst, paths: None)
    monkeypatch.setitem(sys.modules, "photoscript", types.SimpleNamespace(PhotosLibrary=FakeLibrary))
    out = importer.run_import(Path("/s.photoslibrary"), Path("/d.photoslibrary"), ["Z1", "Z2"])
    assert out["requested"] == 2 and out["imported"] == 0
    assert [f["uuid"] for f in out["failed"]] == ["Z1", "Z2"]
    assert "not found in “s”" in out["failed"][0]["reason"]


def test_manifest_reports_photos_it_cant_find(monkeypatch, lib):
    monkeypatch.setattr(importer, "_photos", lambda p: [files_photo(lib, "A1")])
    out = importer.manifest(lib, ["A1", "GONE"])
    assert [i["source_uuid"] for i in out["items"]] == ["A1"]
    assert [p["uuid"] for p in out["problems"]] == ["GONE"]


def test_run_import_finds_photos_that_photos_didnt_report(monkeypatch):
    """Photos' import can answer with nothing although the photos arrived."""
    src_photos = [photo("A", favorite=True), photo("B")]
    monkeypatch.setattr(importer, "_photos", lambda p: src_photos)
    monkeypatch.setattr(importer, "_wait_for_library", lambda p: None)
    monkeypatch.setattr(importer, "check_space", lambda dst, paths: None)

    def fake_export(p, folder, mode):
        f = folder / p.original_filename
        f.write_bytes(b"x")
        return [f]
    monkeypatch.setattr(importer, "export_photo", fake_export)

    class Lib(FakeLibrary):
        def open(self, path):
            pass

        def import_photos(self, paths, skip_duplicate_check=False):
            return []                                    # says nothing came in

    looked = []

    def arrived(dst, names, since):
        looked.append(sorted(names))
        return {"img_a.heic": "DA", "img_b.heic": "DB"}
    monkeypatch.setattr(importer, "find_arrived", arrived)
    made = {}

    def Photo(uuid):
        made[uuid] = Imported(uuid)
        return made[uuid]
    monkeypatch.setitem(sys.modules, "photoscript", types.SimpleNamespace(PhotosLibrary=Lib, Photo=Photo))
    out = importer.run_import(Path("/s.photoslibrary"), Path("/d.photoslibrary"), ["A", "B"])
    assert looked == [["img_a.heic", "img_b.heic"]]
    assert out["imported"] == 2 and sorted(out["imported_uuids"]) == ["A", "B"]
    assert out["failed"] == [] and out["stopped"] is None
    assert made["DA"].favorite is True                   # details still copied across


def test_find_arrived_only_counts_photos_added_since(monkeypatch):
    from datetime import datetime, timedelta, timezone
    now = datetime.now(timezone.utc)
    dest = [types.SimpleNamespace(uuid="OLD", original_filename="IMG_1.HEIC", date_added=now - timedelta(days=3)),
            types.SimpleNamespace(uuid="NEW", original_filename="IMG_1.HEIC", date_added=now),
            types.SimpleNamespace(uuid="N2", original_filename="img_2.heic", date_added=now)]
    monkeypatch.setattr(importer, "_photos", lambda p: dest)
    got = importer.find_arrived(Path("/d.photoslibrary"), {"img_1.heic": 1, "img_2.heic": 2},
                                now - timedelta(seconds=1), wait=0)
    assert got == {"img_1.heic": "NEW", "img_2.heic": "N2"}


def test_finish_reads_the_apps_journal(monkeypatch, lib):
    """The app passes its whole journal ({..., "run": {...}}); this once read as 0 of 0."""
    a = files_photo(lib, "A1")
    monkeypatch.setattr(importer, "_photos", lambda p: [a] if p.name == "S.photoslibrary"
                        else [types.SimpleNamespace(**{**a.__dict__, "uuid": "D1"})])
    journal = {"id": "J", "source": str(lib), "dest": "x", "started": 0,
               "run": {"requested": 1, "created": [{"source_uuid": "A1", "created": "D1/L0/001"}],
                       "failed": [], "cancelled": False}}
    out = importer.finish(lib, lib.with_name("D.photoslibrary"), journal)
    assert (out["imported"], out["requested"], out["imported_uuids"]) == (1, 1, ["A1"])


@pytest.mark.real_guard
def test_run_import_never_imports_a_photo_twice(monkeypatch):
    src = [photo("A"), photo("B")]
    dest = [photo("D1", fingerprint="fp-A")]          # A is already there
    monkeypatch.setattr(importer, "_photos", lambda p: src if p.name == "s.photoslibrary" else dest)
    monkeypatch.setattr(importer, "_wait_for_library", lambda p: None)
    monkeypatch.setattr(importer, "check_space", lambda dst, paths: None)
    exported = []

    def fake_export(p, folder, mode):
        exported.append(p.uuid)
        f = folder / p.original_filename
        f.write_bytes(b"x")
        return [f]
    monkeypatch.setattr(importer, "export_photo", fake_export)

    class Lib(FakeLibrary):
        def open(self, path):
            pass

        def import_photos(self, paths, skip_duplicate_check=False):
            return [Imported(Path(x).name) for x in paths]

    monkeypatch.setitem(sys.modules, "photoscript", types.SimpleNamespace(PhotosLibrary=Lib))
    out = importer.run_import(Path("/s.photoslibrary"), Path("/d.photoslibrary"), ["A", "B"])
    assert exported == ["B"]
    assert out["imported_uuids"] == ["B"] and out["already_in_dest"] == ["A"]
    assert out["requested"] == 2 and out["failed"][0]["already"] is True


@pytest.mark.real_guard
def test_manifest_leaves_out_what_the_destination_has(monkeypatch, lib):
    a, b = files_photo(lib, "A1"), files_photo(lib, "A2")
    there = types.SimpleNamespace(**{**a.__dict__, "uuid": "D1"})
    monkeypatch.setattr(importer, "_photos", lambda p: [a, b] if p == lib else [there])
    monkeypatch.setattr(importer, "check_space", lambda dst, paths: None)
    out = importer.manifest(lib, ["A1", "A2"], lib.with_name("D.photoslibrary"))
    assert [i["source_uuid"] for i in out["items"]] == ["A2"]
    assert out["problems"] == [{"uuid": "A1", "name": a.original_filename, "already": True,
                                "reason": "already in “D”, so it wasn’t imported again"}]


def test_plan_marks_photos_the_destination_has_only_unedited(monkeypatch):
    src = [photo("A", edited_ops=["Crop"]), photo("B", edited_ops=["DepthEffect"]), photo("C", edited_ops=["Crop"])]
    dst = [photo("DA", fingerprint="fp-A"), photo("DB", fingerprint="fp-B"),
           photo("DC", fingerprint="fp-C", edited_ops=["Crop"])]
    monkeypatch.setattr(importer, "_photos", lambda p: src if p.name == "s.photoslibrary" else dst)
    monkeypatch.setattr(importer.dedupe, "thumbnail_map", lambda p: {})
    items = {c.uuid: c for c in importer.plan(Path("s.photoslibrary"), Path("d.photoslibrary")).items}
    assert all(c.in_dest for c in items.values())
    assert [u for u, c in items.items() if c.edit_missing] == ["A"]   # B: only automatic; C: has it


@pytest.mark.real_guard
def test_edits_again_creates_a_second_copy_with_the_edit(monkeypatch, lib):
    a, c = files_photo(lib, "A1", edited=True), files_photo(lib, "A3", edited=True)
    b = files_photo(lib, "A2", edited=True)
    b.adjustments = adj("DepthEffect")                       # only an automatic adjustment
    d = [types.SimpleNamespace(**{**x.__dict__, "uuid": "D" + x.uuid}) for x in (a, b, c)]
    d[0].hasadjustments = d[1].hasadjustments = False         # D has A1 and A2 unedited, A3 edited
    monkeypatch.setattr(importer, "_photos", lambda p: [a, b, c] if p == lib else d)
    monkeypatch.setattr(importer, "check_space", lambda dst, paths: None)
    dest = lib.with_name("D.photoslibrary")
    assert importer.manifest(lib, ["A1", "A2", "A3"], dest)["items"] == []
    out = importer.manifest(lib, ["A1", "A2", "A3"], dest, edits_again=True)
    assert [i["source_uuid"] for i in out["items"]] == ["A1"]
    assert [p["uuid"] for p in out["problems"]] == ["A2", "A3"]


@pytest.mark.real_guard
def test_edits_again_through_photos_adds_the_flattened_edit_only(monkeypatch):
    src = [photo("A", edited_ops=["Crop"]), photo("B", edited_ops=["Crop"]), photo("N")]
    dest = [photo("DA", fingerprint="fp-A")]                  # A there unedited; B and N new
    monkeypatch.setattr(importer, "_photos", lambda p: src if p.name == "s.photoslibrary" else dest)
    monkeypatch.setattr(importer, "_wait_for_library", lambda p: None)
    monkeypatch.setattr(importer, "check_space", lambda dst, paths: None)
    modes = {}

    def fake_export(p, folder, mode):
        modes[p.uuid] = mode
        f = folder / p.original_filename
        f.write_bytes(b"x")
        return [f]
    monkeypatch.setattr(importer, "export_photo", fake_export)

    class Lib(FakeLibrary):
        def open(self, path):
            pass

        def import_photos(self, paths, skip_duplicate_check=False):
            return [Imported(Path(x).name) for x in paths]

    monkeypatch.setitem(sys.modules, "photoscript", types.SimpleNamespace(PhotosLibrary=Lib))
    s, d = Path("/s.photoslibrary"), Path("/d.photoslibrary")
    out = importer.run_import(s, d, ["A", "B", "N"])
    assert out["already_in_dest"] == ["A"] and [x["uuid"] for x in out["skipped_edited"]] == ["B"]
    modes.clear()
    out = importer.run_import(s, d, ["A", "B", "N"], edits_again=True)
    assert modes == {"A": "flatten", "N": "skip"}             # B (new, edited) still skipped as asked
    assert sorted(out["imported_uuids"]) == ["A", "N"] and out["already_in_dest"] == []


def test_finish_lists_what_was_already_there(monkeypatch, lib):
    monkeypatch.setattr(importer, "_photos", lambda p: [])
    out = importer.finish(lib, lib.with_name("D.photoslibrary"),
                          {"requested": 1, "created": [],
                           "failed": [{"uuid": "A1", "name": "x", "reason": "already", "already": True}]})
    assert out["already_in_dest"] == ["A1"]
