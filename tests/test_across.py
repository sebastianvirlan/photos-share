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


def test_json_lists_each_picture_in_several_libraries(monkeypatch):
    monkeypatch.setattr(across.dedupe, "thumbnail_map", lambda path: {"c1": "/t/c1.jpg"})
    monkeypatch.setattr(across.dedupe, "system_library", lambda: Path("/x/A.photoslibrary"))
    r = across.analyse([("A", [item("a1", "F1")]), ("C", [item("c1", "F1", edited=True), item("c2", "F2")])])
    out = across.to_json(r, [Path("/x/A.photoslibrary"), Path("/x/C.photoslibrary")])
    a, c = out["libraries"]
    assert a["is_system"] and not c["is_system"] and "unique_items" not in c
    assert out["in_several"] == 1 and len(out["groups"]) == 1
    g = out["groups"][0]
    assert [(x["library"], x["uuid"], x["thumb"]) for x in g["copies"]] == [("A", "a1", None), ("C", "c1", "/t/c1.jpg")]
    assert g["keep"] == ["/x/C.photoslibrary", "c1"]          # the edited copy is suggested
    assert g["how"] == "fingerprint"
    r = across.analyse([("A", [item("a1", None, name="x.jpg", size=5)]), ("B", [item("b1", None, name="x.jpg", size=5)])])
    assert r["groups"][0]["how"] == "filename, size and date"


# ---- keeping one copy ---------------------------------------------------------------------

P = across.Photo
ok = lambda s, d, how: None        # noqa: E731 - every file check passes
PATHS = [Path("/x/A.photoslibrary"), Path("/x/B.photoslibrary"), Path("/x/C.photoslibrary")]
A, B, C = (str(p) for p in PATHS)


def test_suggests_the_biggest_library_when_nothing_else_differs():
    libs = [("A", [P(item("a1", "F1"))]), ("B", [P(item("b1", "F1")), P(item("b2", "F2"))])]
    g = across.analyse(libs)["groups"][0]
    assert g["keep"][1].item.uuid == "b1"
    libs[1] = ("B", [P(item("b1", "F1"), marked=True), P(item("b2", "F2"))])
    assert across.analyse(libs)["groups"] == []     # B's copy is on its way out: A's is the only one


def test_removes_the_other_copies():
    libs = [("A", [P(item("a1", "F1"))]), ("B", [P(item("b1", "F1"))]), ("C", [P(item("c1", "F1"))])]
    go, skipped = across.resolve(libs, PATHS, [{"keep": [B, "b1"], "remove": [[A, "a1"], [C, "c1"], [B, "b1"]]}],
                                 check=ok)
    assert {i: [x.uuid for x in v] for i, v in go.items()} == {0: ["a1"], 2: ["c1"]} and skipped == []


def test_same_uuid_in_two_libraries_is_told_apart():
    """A library copied as a whole keeps its photos' ids."""
    libs = [("A", [P(item("u1", "F1"))]), ("B", [P(item("u1", "F1"))])]
    go, _ = across.resolve(libs, PATHS[:2], [{"keep": [A, "u1"], "remove": [[B, "u1"]]}], check=ok)
    assert list(go) == [1]


def test_nothing_goes_when_the_kept_copy_is_marked_for_removal():
    libs = [("A", [P(item("a1", "F1"), marked=True)]), ("B", [P(item("b1", "F1"))])]
    go, skipped = across.resolve(libs, PATHS[:2], [{"keep": [A, "a1"], "remove": [[B, "b1"]]}], check=ok)
    assert go == {} and skipped[0]["reason"].startswith("The copy to keep is gone")


def test_an_edit_is_never_given_up_for_a_copy_without_it():
    libs = [("A", [P(item("a1", "F1", edited=True))]), ("B", [P(item("b1", "F1"))])]
    go, skipped = across.resolve(libs, PATHS[:2], [{"keep": [B, "b1"], "remove": [[A, "a1"]]}], check=ok)
    assert go == {} and "edit would be lost" in skipped[0]["reason"]
    go, _ = across.resolve(libs, PATHS[:2], [{"keep": [A, "a1"], "remove": [[B, "b1"]]}], check=ok)
    assert list(go) == [1]


def test_kept_copy_must_check_out_and_still_match():
    libs = [("A", [P(item("a1", "F1"))]), ("B", [P(item("b1", "F1")), P(item("b2", "F9"))])]
    go, skipped = across.resolve(libs, PATHS[:2], [{"keep": [A, "a1"], "remove": [[B, "b1"]]}],
                                 check=lambda s, d, how: "The original file is missing from the destination library.")
    assert go == {} and "didn’t check out" in skipped[0]["reason"]
    go, skipped = across.resolve(libs, PATHS[:2], [{"keep": [A, "a1"], "remove": [[B, "b2"], [B, "gone"]]}], check=ok)
    assert go == {} and [s["reason"] for s in skipped] == [
        "It’s no longer the same picture as the copy kept.", "It’s no longer in its library."]


def test_marking_albums_are_recognised():
    assert across.is_marking_album("In Main Library – safe to delete (2)")
    assert across.is_marking_album("Duplicates to delete")
    assert across.is_marking_album(across.ALBUM)
    assert not across.is_marking_album("Trips") and not across.is_marking_album(None)


def test_copies_marked_to_delete_count_as_gone():
    libs = [("A", [P(item("a1", "F1"), marked=True), P(item("a2", "F2"))]), ("B", [P(item("b1", "F1"))])]
    r = across.analyse(libs)
    a, b = by_name(r)["A"], by_name(r)["B"]
    assert a["total"] == 1 and a["pending"] == 1 and r["pending"] == 1
    assert b["unique"] == 1 and r["groups"] == []          # B's copy is the only one left


def test_after_a_removal_every_library_reflects_it():
    libs = [("A", [P(item("a1", "F1")), P(item("a2", "F2"))]),          # A: marked in an album
            ("B", [P(item("b1", "F1")), P(item("b2", "F2"))]),          # B: kept
            ("S", [P(item("s1", "F2"))])]                               # S: System library, deleted
    before = by_name(across.analyse(libs))
    assert before["B"]["unique"] == 0 and before["B"]["shared"] == 2
    removed = {0: [libs[0][1][0].item, libs[0][1][1].item], 2: [libs[2][1][0].item]}
    now = across.analyse(across.after(libs, removed, marked={0}))
    libs_now = by_name(now)
    assert libs_now["A"]["total"] == 0 and libs_now["A"]["pending"] == 2
    assert libs_now["S"]["total"] == 0 and libs_now["S"]["pending"] == 0
    assert libs_now["B"]["unique"] == 2 and libs_now["B"]["shared"] == 0 and now["groups"] == []
