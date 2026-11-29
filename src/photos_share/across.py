"""photos-across: which photos several libraries share, and which exist in only one.

  photos-across LIB_OR_FOLDER... [--json] [--progress]

Every library is read once; photos are matched the way Clean Up matches them (Photos' own
fingerprint of the original, else same name, size and moment). For each library it reports how
many photos exist only there, how many are also elsewhere (and where), how many of its edits
exist only there, and which other libraries hold every one of its photos with their edits.
Nothing is changed in any library.
"""

from __future__ import annotations

import argparse
import json
import logging
import sys
from collections import defaultdict
from pathlib import Path

from . import dedupe

SAMPLE = 60       # photos only in one library, shown as a preview per library


def key(item: dedupe.Item):
    """What makes two photos the same picture (as Clean Up's matching)."""
    if item.fingerprint:
        return ("fp", item.fingerprint)
    if item.fallback_key:
        return ("name",) + item.fallback_key
    return ("uuid", item.uuid)     # nothing to match it by: counts as its own picture


def analyse(libraries: list[tuple[str, list[dedupe.Item]]]) -> dict:
    """`libraries`: (name, items) for each library. Returns the summary (see main)."""
    # picture → {library index: [items]}
    where: dict[tuple, dict[int, list[dedupe.Item]]] = defaultdict(lambda: defaultdict(list))
    for i, (_, items) in enumerate(libraries):
        for it in items:
            where[key(it)][i].append(it)

    n = len(libraries)
    out = []
    for i, (name, items) in enumerate(libraries):
        keys = {key(it) for it in items}
        unique, edited_here = [], 0
        shared_with = [0] * n
        holds_all = set(range(n)) - {i}
        for k in keys:
            libs = where[k]
            mine = libs[i]
            if len(libs) == 1:
                unique.append(mine[0])
                holds_all.clear()
                continue
            mine_edited = any(it.edited for it in mine)
            for j, theirs in libs.items():
                if j != i:
                    shared_with[j] += 1
            # Another library "holds" this photo only if it also has the edit.
            for j in list(holds_all):
                theirs = libs.get(j)
                if not theirs or (mine_edited and not any(it.edited for it in theirs)):
                    holds_all.discard(j)
            if mine_edited and not any(it.edited for j, its in libs.items() if j != i for it in its):
                edited_here += 1
        unique.sort(key=lambda it: it.date, reverse=True)
        out.append({
            "name": name,
            "total": len(items),
            "pictures": len(keys),
            "within_copies": len(items) - len(keys),     # the same picture twice in this library
            "unique": len(unique),
            "shared": len(keys) - len(unique),
            "edited_here": edited_here,
            "shared_with": sorted(({"name": libraries[j][0], "count": c}
                                   for j, c in enumerate(shared_with) if j != i and c),
                                  key=lambda s: -s["count"]),
            "contained_in": [libraries[j][0] for j in sorted(holds_all)] if items else [],
            "unique_items": unique,
        })
    in_several = sum(1 for libs in where.values() if len(libs) > 1)
    return {"libraries": out, "distinct": len(where), "in_several": in_several,
            "total": sum(len(items) for _, items in libraries)}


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
    libs = []
    for lib, path in zip(result["libraries"], paths):
        thumbs = dedupe.thumbnail_map(path)
        sample = [{"uuid": it.uuid, "name": it.filename, "date": it.date, "edited": it.edited,
                   "thumb": thumbs.get(it.uuid)} for it in lib["unique_items"][:SAMPLE]]
        libs.append({**{k: v for k, v in lib.items() if k != "unique_items"},
                     "path": str(path), "sample": sample})
    return {"libraries": libs, "distinct": result["distinct"], "in_several": result["in_several"],
            "total": result["total"]}


def main(argv: list[str] | None = None) -> None:
    ap = argparse.ArgumentParser(prog="photos-across", description=__doc__.split("\n")[0])
    ap.add_argument("paths", nargs="+", type=Path, help="libraries, or folders that hold them")
    ap.add_argument("--json", action="store_true", help="one JSON result for the Mac app")
    ap.add_argument("--progress", action="store_true", help="with --json: progress lines first")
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
            loaded.append((path.stem, dedupe.load(path, dedupe.Progress(show))))
        except Exception as e:  # noqa: BLE001
            fail(f"couldn’t read “{path.stem}”: {e}")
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
