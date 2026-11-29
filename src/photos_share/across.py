"""photos-across: which photos several libraries share, which exist in only one, and keeping
each shared photo in the library you choose.

  photos-across LIB_OR_FOLDER... [--json] [--progress]
  photos-across LIB_OR_FOLDER... --resolve FILE --json --yes
      FILE: [{"keep": [library path, uuid], "remove": [[library path, uuid], ...]}, ...]

Every library is read once; photos are matched the way Clean Up matches them (Photos' own
fingerprint of the original, else same name, size and moment). For each library it reports how
many photos exist only there, which are also elsewhere (and where), how many of its edits exist
only there, and which other libraries hold every one of its photos with their edits.

Each picture in more than one library is a group of copies; you choose the one to keep and the
others are removed. Resolving re-reads every library first and only removes a copy when the kept
one is still there and not itself marked for removal (in a "safe to delete" or "Duplicates to
delete" album), it's still the same picture, the removed copy's edit isn't lost (an edited copy
only goes when the kept one is edited too), and the kept copy's files check out as Clean Up
checks them. From the System Photo Library copies are handed to the Mac app to delete (Recently
Deleted, 30 days); from any other library they're put in an album there to delete in Photos.
"""

from __future__ import annotations

import argparse
import json
import logging
import sys
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

from . import dedupe

ALBUM = "Also in other libraries – safe to delete"
MARKED = ("safe to delete", "Duplicates to delete")     # albums whose photos are on their way out


@dataclass(frozen=True)
class Photo:
    item: dedupe.Item
    marked: bool = False        # already in an album of photos to delete


def is_marking_album(title: str | None) -> bool:
    return bool(title) and any(m.lower() in title.lower() for m in MARKED)


def load(path: Path, progress=None) -> list[Photo]:
    import osxphotos
    progress = progress or dedupe.Progress()
    progress("opening", library=path.stem, force=True)
    db = osxphotos.PhotosDB(dbfile=str(path), _skip_searchinfo=True)
    photos = db.photos()  # excludes Recently Deleted
    out = []
    for i, p in enumerate(photos):
        progress("reading", i, len(photos), path.stem)
        try:
            marked = any(is_marking_album(a.title) for a in p.album_info or [])
        except Exception:  # noqa: BLE001 - one odd photo shouldn't stop the read
            marked = False
        out.append(Photo(dedupe.Item.from_photo(p), marked))
    progress("reading", len(photos), len(photos), path.stem, force=True)
    return out


def key(item: dedupe.Item):
    """What makes two photos the same picture (as Clean Up's matching)."""
    if item.fingerprint:
        return ("fp", item.fingerprint)
    if item.fallback_key:
        return ("name",) + item.fallback_key
    return ("uuid", item.uuid)     # nothing to match it by: counts as its own picture


def _how(k) -> str:
    return "fingerprint" if k[0] == "fp" else "filename, size and date"


def _index(libraries) -> dict:
    """picture → {library index: [Photo]}"""
    where: dict[tuple, dict[int, list[Photo]]] = defaultdict(lambda: defaultdict(list))
    for i, (_, photos) in enumerate(libraries):
        for ph in photos:
            where[key(ph.item)][i].append(ph)
    return where


def analyse(libraries: list[tuple[str, list]]) -> dict:
    """`libraries`: (name, photos) for each library, photos as `Photo` (or plain Items).

    Photos already marked for removal (in a "safe to delete" album) count as gone: a removal
    shows in every library straight away, not only once you've deleted them in Photos. Each
    library says how many are waiting (`pending`)."""
    libraries = [(n, [p if isinstance(p, Photo) else Photo(p) for p in ps]) for n, ps in libraries]
    pending = [sum(ph.marked for ph in ps) for _, ps in libraries]
    libraries = [(n, [ph for ph in ps if not ph.marked]) for n, ps in libraries]
    where = _index(libraries)
    n = len(libraries)
    out = []
    for i, (name, photos) in enumerate(libraries):
        keys = {key(ph.item) for ph in photos}
        unique, edited_here = [], 0
        shared_with = [0] * n
        holds_all = set(range(n)) - {i}
        for k in keys:
            libs = where[k]
            mine = libs[i]
            if len(libs) == 1:
                unique.append(mine[0].item)
                holds_all.clear()
                continue
            mine_edited = any(ph.item.edited for ph in mine)
            for j in libs:
                if j != i:
                    shared_with[j] += 1
            for j in list(holds_all):
                theirs = libs.get(j)
                if not theirs or (mine_edited and not any(ph.item.edited for ph in theirs)):
                    holds_all.discard(j)
            others_edited = any(ph.item.edited for j, its in libs.items() if j != i for ph in its)
            if mine_edited and not others_edited:
                edited_here += 1
        unique.sort(key=lambda it: it.date, reverse=True)
        out.append({
            "name": name,
            "total": len(photos),
            "pending": pending[i],
            "pictures": len(keys),
            "within_copies": len(photos) - len(keys),     # the same picture twice in this library
            "unique": len(unique),
            "shared": len(keys) - len(unique),
            "edited_here": edited_here,
            "shared_with": sorted(({"name": libraries[j][0], "count": c}
                                   for j, c in enumerate(shared_with) if j != i and c),
                                  key=lambda s: -s["count"]),
            "contained_in": [libraries[j][0] for j in sorted(holds_all)] if photos else [],
            "unique_items": unique,
        })
    groups = []
    for libs in where.values():
        if len(libs) < 2:
            continue
        copies = [(j, ph) for j in sorted(libs) for ph in libs[j]]
        k = next(iter(libs.values()))[0].item
        groups.append({"copies": copies, "keep": suggest(copies, libraries), "how": _how(key(k))})
    groups.sort(key=lambda g: max(ph.item.date for _, ph in g["copies"]), reverse=True)
    return {"libraries": out, "distinct": len(where), "in_several": len(groups), "groups": groups,
            "total": sum(len(photos) for _, photos in libraries), "pending": sum(pending)}


def suggest(copies: list[tuple[int, Photo]], libraries) -> tuple[int, Photo]:
    """The copy to keep unless you choose another: not marked for removal, edited, then in the
    biggest library (likely the one everything is going into)."""
    sizes = [len(ps) for _, ps in libraries]
    return max(copies, key=lambda c: (not c[1].marked, c[1].item.edited, sizes[c[0]], -c[0]))


def resolve(libraries: list[tuple[str, list[Photo]]], paths: list[Path], decisions: list[dict],
            check=dedupe.check_pair) -> tuple[dict[int, list[dedupe.Item]], list[dict]]:
    """Checks each decision against freshly read libraries. Returns ({library index: copies to
    remove}, skipped [{library, uuid, reason}])."""
    found = {(str(paths[i]), ph.item.uuid): (i, ph) for i, (_, ps) in enumerate(libraries) for ph in ps}
    go: dict[int, list[dedupe.Item]] = defaultdict(list)
    skipped = []
    for d in decisions:
        keep_ref = tuple(d.get("keep") or ())
        removes = [tuple(r) for r in d.get("remove") or [] if tuple(r) != keep_ref]

        def skip(ref, reason):
            skipped.append({"library": Path(ref[0]).stem, "uuid": ref[1], "reason": reason})

        kept = found.get(keep_ref)
        if kept is None or kept[1].marked:
            for ref in removes:
                skip(ref, "The copy to keep is gone, or marked for removal itself.")
            continue
        keep = kept[1].item
        for ref in removes:
            hit = found.get(ref)
            if hit is None:
                skip(ref, "It’s no longer in its library.")
                continue
            i, ph = hit
            if key(ph.item) != key(keep):
                skip(ref, "It’s no longer the same picture as the copy kept.")
            elif ph.item.edited and not keep.edited:
                skip(ref, "It’s edited and the copy kept isn’t: the edit would be lost.")
            elif (why := check(ph.item, keep, _how(key(keep)))) is not None:
                skip(ref, f"The copy kept didn’t check out: {why}")
            else:
                go[i].append(ph.item)
    return dict(go), skipped


def after(libraries: list[tuple[str, list[Photo]]], removed: dict[int, list[dedupe.Item]],
          marked: set[int]) -> list[tuple[str, list[Photo]]]:
    """The libraries as they are once `removed` is done: copies put in an album (libraries in
    `marked`) are marked for removal; copies deleted (the System Photo Library) are gone."""
    out = []
    for i, (name, photos) in enumerate(libraries):
        gone = {it.uuid for it in removed.get(i, [])}
        if i in marked:
            photos = [Photo(ph.item, True) if ph.item.uuid in gone else ph for ph in photos]
        else:
            photos = [ph for ph in photos if ph.item.uuid not in gone]
        out.append((name, photos))
    return out


def expand(paths: list[Path]) -> list[Path]:
    """Libraries given directly, and every library inside a given folder (sorted), once each."""
    found: list[Path] = []
    for p in paths:
        p = p.expanduser().resolve()
        if p.suffix == ".photoslibrary":
            found.append(p)
        elif p.is_dir():
            found += sorted(c for c in p.iterdir() if c.suffix == ".photoslibrary")
    seen, out = set(), []
    for p in found:
        if p not in seen:
            seen.add(p)
            out.append(p)
    return out


def to_json(result: dict, paths: list[Path]) -> dict:
    system = dedupe.system_library()
    thumbs = [dedupe.thumbnail_map(p) for p in paths]
    libs = [{**{k: v for k, v in lib.items() if k != "unique_items"}, "path": str(path),
             "is_system": system == path} for lib, path in zip(result["libraries"], paths)]

    def copy(i, ph):
        it = ph.item
        return {"library": libs[i]["name"], "path": str(paths[i]), "uuid": it.uuid, "name": it.filename,
                "date": it.date, "edited": it.edited, "hidden": it.hidden, "size": it.size,
                "marked": ph.marked, "thumb": thumbs[i].get(it.uuid)}

    groups = [{"copies": [copy(i, ph) for i, ph in g["copies"]],
               "keep": [str(paths[g["keep"][0]]), g["keep"][1].item.uuid], "how": g["how"]}
              for g in result["groups"]]
    return {"libraries": libs, "groups": groups, "distinct": result["distinct"],
            "in_several": result["in_several"], "total": result["total"], "pending": result["pending"]}


def main(argv: list[str] | None = None) -> None:
    ap = argparse.ArgumentParser(prog="photos-across", description=__doc__.split("\n")[0])
    ap.add_argument("paths", nargs="+", type=Path, help="libraries, or folders that hold them")
    ap.add_argument("--json", action="store_true", help="one JSON result for the Mac app")
    ap.add_argument("--progress", action="store_true", help="with --json: progress lines first")
    ap.add_argument("--resolve", type=Path, metavar="FILE",
                    help='keep one copy of each picture: [{"keep": [lib, uuid], "remove": [[lib, uuid], ...]}]')
    ap.add_argument("--yes", action="store_true", help="don't ask (the app asked already)")
    args = ap.parse_args(argv)
    logging.getLogger("osxphotos").setLevel(logging.ERROR)

    def fail(msg: str):
        if args.json:
            print(json.dumps({"error": msg}), flush=True)
            sys.exit(1)
        sys.exit(f"Error: {msg}")

    paths = expand(args.paths)
    for p in paths:
        if not (p / "database" / "Photos.sqlite").exists():
            fail(f"not a Photos library: {p}")
    if len(paths) < 2:
        fail("give at least two libraries (or a folder holding them).")
    if args.resolve and args.json and not args.yes:
        fail("--json with --resolve needs --yes (confirm in the app first).")

    loaded = []
    for n, path in enumerate(paths):
        def show(phase, done, total, library, n=n):
            if args.json and args.progress:
                print(json.dumps({"event": "progress", "phase": phase, "done": done, "total": total,
                                  "library": library, "index": n, "count": len(paths)}), flush=True)
            elif not args.json:
                print(f"\r\033[K[{n + 1}/{len(paths)}] {phase.capitalize()} “{library}”… "
                      f"{done:,}/{total:,}" if total else f"\r\033[K[{n + 1}/{len(paths)}] Opening “{library}”…",
                      end="", file=sys.stderr, flush=True)
        try:
            loaded.append((path.stem, load(path, dedupe.Progress(show))))
        except Exception as e:  # noqa: BLE001
            fail(f"couldn’t read “{path.stem}”: {e}")

    if args.resolve:
        try:
            decisions = json.loads(args.resolve.read_text())
        except (OSError, ValueError) as e:
            fail(f"couldn’t read the choices: {e}")
        apply(args, paths, loaded, decisions, fail)
        return

    result = analyse(loaded)
    if args.json:
        print(json.dumps(to_json(result, paths)), flush=True)
        return
    print(file=sys.stderr)
    print(f"{result['total']:,} photos in {len(paths)} libraries: {result['distinct']:,} different pictures, "
          f"{result['in_several']:,} of them in more than one library.\n")
    for lib in result["libraries"]:
        print(f"{lib['name']}: {lib['total']:,} photos · only here {lib['unique']:,} · "
              f"also elsewhere {lib['shared']:,} · edits only here {lib['edited_here']:,}")
        if lib["contained_in"]:
            print(f"   everything (with edits) is also in: {', '.join(lib['contained_in'])}")
        for s in lib["shared_with"][:5]:
            print(f"   shares {s['count']:,} with {s['name']}")


def apply(args, paths: list[Path], loaded, decisions: list[dict], fail) -> None:
    if args.json and args.progress:
        print(json.dumps({"event": "progress", "phase": "checking", "done": 0, "total": 0,
                          "library": "", "index": 0, "count": len(paths)}), flush=True)
    go, skipped = resolve(loaded, paths, decisions)
    system = dedupe.system_library()
    out: dict = {"skipped": skipped, "removed": {}, "marked": {}, "delete": []}
    problems = []
    for i, items in go.items():
        lib = paths[i]
        if lib == system:
            # PhotoKit, from the Mac app: macOS asks, and they go to Recently Deleted.
            out["delete"] = [{"uuid": it.uuid, "date": it.date} for it in items]
            out["delete_library"] = lib.stem
            continue
        if not args.yes and not dedupe._confirm(
                f"Photos will open “{lib.stem}” and put {len(items):,} photos in an album to delete. Continue?"):
            sys.exit("Cancelled.")
        try:
            out["marked"][lib.stem] = dedupe.mark(lib, items, ALBUM)
        except (OSError, RuntimeError) as e:
            problems.append(f"“{lib.stem}”: {e}")
    if problems:
        out["problems"] = problems
    # Where things stand now, for every library, without reading them all again. The System
    # Photo Library's copies are counted as deleted: the Mac app deletes them next, and reads
    # everything again if that doesn't happen.
    marked_ok = {i for i in go if paths[i].stem in out["marked"]}
    done = {i: items for i, items in go.items() if i in marked_ok or paths[i] == system}
    out["report"] = to_json(analyse(after(loaded, done, marked_ok)), paths)
    if args.json:
        print(json.dumps(out), flush=True)
        return
    for s in skipped:
        print(f"kept {s['library']} {s['uuid']}: {s['reason']}")
    for name, n in out["marked"].items():
        print(f"{name}: {n:,} photos put in the album “{ALBUM}” to delete in Photos.")
    if out["delete"]:
        print(f"{out['delete_library']}: {len(out['delete']):,} photos to delete with PhotoKit (use the Mac app).")
    for p in problems:
        print(p)
