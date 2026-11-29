from pathlib import Path

from photos_share import across
from photos_share.dedupe import Item


def item(uuid, fp, edited=False, name=None, size=None, date="2024-01-01T10:00:00"):
    return Item(uuid=uuid, fingerprint=fp, filename=name, size=size, date=date, edited=edited)


def by_name(result):
    return {lib["name"]: lib for lib in result["libraries"]}


def test_unique_shared_and_contained():
    a = [item("a1", "F1"), item("a2", "F2")]
    b = [item("b1", "F1"), item("b2", "F2"), item("b3", "F3")]      # holds all of A
    c = [item("c1", "F3"), item("c2", "F4")]
    r = across.analyse([("A", a), ("B", b), ("C", c)])
    libs = by_name(r)
    assert r["distinct"] == 4 and r["in_several"] == 3 and r["total"] == 7
    assert libs["A"]["unique"] == 0 and libs["A"]["contained_in"] == ["B"]
    assert libs["B"]["unique"] == 0 and libs["B"]["contained_in"] == []   # F3 in C, F1/F2 in A: no single one
    assert libs["C"]["unique"] == 1 and [i.uuid for i in libs["C"]["unique_items"]] == ["c2"]
    assert {s["name"]: s["count"] for s in libs["B"]["shared_with"]} == {"A": 2, "C": 1}


def test_an_edit_only_here_keeps_the_library_needed():
    a = [item("a1", "F1", edited=True)]
    b = [item("b1", "F1")]                       # same picture, without the edit
    libs = by_name(across.analyse([("A", a), ("B", b)]))
    assert libs["A"]["unique"] == 0 and libs["A"]["edited_here"] == 1
    assert libs["A"]["contained_in"] == []       # B doesn't have the edit
    assert libs["B"]["contained_in"] == ["A"]    # A has everything B has (and more)


def test_name_size_and_moment_when_there_is_no_fingerprint():
    a = [item("a1", None, name="img_1.jpg", size=10, date="2024-01-01T10:00:00+02:00")]
    b = [item("b1", None, name="img_1.jpg", size=10, date="2024-01-01T08:00:00+00:00")]  # same moment
    c = [item("c1", None)]                       # nothing to match it by
    libs = by_name(across.analyse([("A", a), ("B", b), ("C", c)]))
    assert libs["A"]["unique"] == 0 and libs["C"]["unique"] == 1


def test_copies_within_one_library_count_once():
    a = [item("a1", "F1"), item("a2", "F1")]
    libs = by_name(across.analyse([("A", a), ("B", [item("b1", "F1")])]))
    assert libs["A"]["pictures"] == 1 and libs["A"]["within_copies"] == 1
    assert libs["A"]["contained_in"] == ["B"]


def test_folders_expand_to_their_libraries(tmp_path):
    for name in ("B.photoslibrary", "A.photoslibrary", "notes.txt"):
        (tmp_path / "drive" / name).mkdir(parents=True) if name.endswith("library") else \
            (tmp_path / "drive" / name).write_text("x")
    single = tmp_path / "C.photoslibrary"
    single.mkdir()
    got = across.expand([tmp_path / "drive", single, tmp_path / "drive" / "A.photoslibrary"])
    assert [p.name for p in got] == ["A.photoslibrary", "B.photoslibrary", "C.photoslibrary"]


def test_json_lists_a_sample_of_photos_only_here(tmp_path, monkeypatch):
    monkeypatch.setattr(across.dedupe, "thumbnail_map", lambda path: {"c2": "/t/c2.jpg"})
    r = across.analyse([("A", [item("a1", "F1")]), ("C", [item("c1", "F1"), item("c2", "F2")])])
    out = across.to_json(r, [Path("/x/A.photoslibrary"), Path("/x/C.photoslibrary")])
    c = out["libraries"][1]
    assert c["path"] == "/x/C.photoslibrary" and "unique_items" not in c
    assert c["sample"] == [{"uuid": "c2", "name": None, "date": "2024-01-01T10:00:00", "edited": False,
                            "thumb": "/t/c2.jpg"}]
