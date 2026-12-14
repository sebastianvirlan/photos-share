# photos-share

Share macOS Photos libraries (e.g. on an external drive) as a Photos-style web page served
from your Mac. Read-only, no uploads, no copies. The library is the source of truth.

## Mac app

A native SwiftUI app (in `mac/`). It carries its own Python with the tools inside, so once
built it runs on any Apple silicon Mac (macOS 14 or later) with nothing else installed.

```sh
scripts/build-app.sh          # builds Photos Share.app in /Applications and shows it in Finder
```

Building needs `uv` (`brew install uv`) and Swift (`xcode-select --install`). Xcode isn't
needed. To update, `git pull` and run the script again.

For other Macs, sign it with a Developer ID, have Apple notarize it, and zip it (needs an
Apple Developer account; the profile is made once with `xcrun notarytool store-credentials`):

```sh
scripts/build-app.sh --sign "Developer ID Application: NAME (TEAMID)" --notarize PROFILE --zip
```

Without `--sign` the app gets an ad-hoc signature: fine on the Mac that built it, but a copy
downloaded elsewhere is blocked by Gatekeeper.

One window, with the tools in a sidebar (⌘1–⌘4). Each tool keeps running when you switch
to another, so an import, a comparison and a duplicate scan can go at the same time; the
sidebar shows what each is doing. Closing the window keeps the app (and sharing) running;
click its Dock icon to bring it back. Quitting while something runs asks first.
- **Sharing:** choose a library or folder and who can see it (this Mac, Tailscale, or a
  public link with a password). Then set the options: hidden photos, screenshots,
  downloads, video conversion and keep-awake. The viewer password is kept in your Keychain.
- **Import:** a faster alternative to Photos' own import screen.
  - Pick the two libraries and see the source as a grid. Photos already in the destination
    are left out.
  - Filter by album, year, photos or videos, and favourites, then select: click, Shift-click for
    a range, or drag a box (Shift/⌘ adds, Option removes). Double-click opens a photo large
    (← → to browse, Space to select); the zoom slider (or ⌘+ / ⌘−) sets the tile size.
  - **When the destination is the System Photo Library** (Photos → Settings → General), edits
    stay editable: the app creates each photo itself from all its parts (original, Live
    video, Photos' edit recipe, edited versions), so crops, adjustments, styles, Clean Up,
    portrait depth and video trims can still be changed or reverted. Each imported photo is
    then checked against its source, and titles, captions and keywords are added through
    Photos (it opens briefly, only if any photo has them).
  - Otherwise Photos imports them in batches, without its duplicate prompts. Photos ignores
    edit recipes that way, so choose whether to skip edited photos (the default), import them
    as they look now, or import both versions.
  - Favourites, location, adjusted dates, album membership, Live Photos and RAW+JPEG pairs
    come across either way.
  - Afterwards, **Open Clean Up** checks what arrived.
  - Safety: each photo arrives whole or not at all. Before starting, the app checks the
    destination's disk has room (the files plus a fifth, plus 1 GB). If Photos refuses 5
    photos in a row (a disk that filled up refuses everything) the import stops and says
    why, instead of failing the rest. Progress is saved after every batch, so an import cut
    short by a quit or crash shows **Finish It** next time, to check its photos and copy
    their titles, captions and keywords.
- **Find Duplicates:** pick one library and scan it. Exact copies (the same file more than
  once) and look-alikes (the same picture saved again: resized, recompressed, re-exported,
  sent through a messaging app) are shown in groups, with a suggested copy to keep (biggest,
  then edited, favourite, in most albums…); click another to keep it instead, double-click to
  open. Exact groups start selected; look-alikes wait for you to check them. The kept photo
  first gets the others' favourite, albums, keywords, title, caption and place, then the
  copies are deleted (System Photo Library: to Recently Deleted) or put in the album
  “Duplicates to delete”. Previews are hashed once and remembered, so later scans are quick.
- **Clean Up:** pick the two libraries, see the three groups as thumbnails,
  compare any photo side by side, then **Move to Trash**, **Delete N Photos** (when the source
  is the System Photo Library) or **Mark in Photos**. Every action re-checks both libraries
  first.

To try Python changes without rebuilding, start the app's binary with `PS_REPO` set to the
checkout: it then runs the tools from there through uv, as does a bare `swift build` binary.

Layout check without clicking around: `$(swift build --package-path mac --show-bin-path)/PhotosShare --snapshot /tmp/shots` renders the Clean Up window to PNGs with sample data.

## Command line

```sh
uv run photos-share "/Volumes/MyDrive/Photolibraries" --tailscale
```

| Option | Meaning |
|---|---|
| `PATH` | A `.photoslibrary`, or a folder containing several (shown as a library picker) |
| `--only NAME` | Share only this library; repeatable |
| `--hidden` | Include Photos' Hidden album, shown only under **Hidden** (excluded by default) |
| `--screenshots` | Include screenshots and screen recordings (hidden by default) |
| `--video original\|convert` | Send videos as they are (default), or send viewers away from this Mac's network (and browsers that can't play HEVC) a 1080p H.264 copy at about 5 Mbit/s, made with the Mac's hardware encoder when first played. Needs `photos-share-video` (built into the app, or `swift build -c release --package-path mac`). The Mac app turns this on by default |
| `--video-cache-gb GB` | Space for those copies (default 20); the least recently watched are removed first |
| `--downloads` | Show download buttons: ↓ gives the photo as shown (with its edits), and edited photos also offer the Original (off by default) |
| `--password` | Require a password (prompted at start, or `PHOTOS_SHARE_PASSWORD`) |
| `--tailscale` | Listen only on this Mac's Tailscale address; viewers need the Tailscale app |
| `--funnel` | Public `https://…ts.net` link via Tailscale Funnel; no app needed; password required |
| `--refresh SECONDS` | How often to check for photos added in Photos (default 60; `0` = off) |
| `--no-keep-awake` | Let the Mac sleep while sharing (kept awake by default) |
| `--host`, `--port` | Bind address (default `127.0.0.1`) and port (default `8080`) |

Recently Deleted photos are never shared. Hidden photos are shared only with `--hidden`, and then only under a separate **Hidden** entry, as in Photos.

The web page mirrors Photos: Library (Years / Months / Days / All Photos), Favourites, People,
Places (map; needs internet for map tiles), Media Types and Albums.

### Sharing without the Tailscale app (Funnel)

```sh
uv run photos-share "/Volumes/MyDrive/Photolibraries" --funnel
```

You're asked for a password (8+ characters). The printed `https://<mac>.<tailnet>.ts.net` link
works in any browser. Viewers enter the password once and stay signed in for 30 days, or until
you change the password. The link closes when you stop the tool. The first time, Tailscale may
ask you to enable Funnel for your network via a link it prints.

Generated thumbnails, previews and library indexes are cached in
`~/Library/Caches/photos-share/` and can be deleted at any time.

Photos you add or edit in Photos.app while sharing appear automatically. Every minute, the
tool checks whether the library changed. Once the changes have settled, it re-indexes in the
background, and the viewer's page shows a **New photos · Show** button. Edited photos get
fresh previews.

## Cleaning up after importing one library into another

Photos' **File → Import** from another library copies photos but can't delete them from the
source. `photos-dedupe`, or **Clean Up** in the Mac app, finds what's safe
to delete:

```sh
uv run photos-dedupe "Source.photoslibrary" "Destination.photoslibrary"          # report only
uv run photos-dedupe "Source.photoslibrary" "Destination.photoslibrary" --mark   # + album
```

- **Matching:** photos are matched by content fingerprint, or by filename, size and date
  when that fails. Photos edited in the source whose edit didn't come across are left out.
- **File checks:** every match must also pass these, or it goes to **Needs a look** and is
  kept:
  - the destination's original file exists and is exactly the same size;
  - Live Photo videos and RAW+JPEG files came across;
  - matches found by filename, size and date have identical SHA-256 checksums.
- **`--mark`:** opens the source in Photos and puts the verified photos into an album
  "In <destination> – safe to delete". Review it, then press ⌘A, ⌘⌫ and confirm.
- **Deleting:** the tool never deletes photos itself, and Photos' scripting doesn't allow it.
  Deleted photos stay in Recently Deleted for 30 days.

### Importing from the command line

```sh
uv run photos-import "Source.photoslibrary" "Dest.photoslibrary" --plan     # what's new
uv run photos-import "Source.photoslibrary" "Dest.photoslibrary" --uuids-file ids.txt --edited skip
```

## Tests

```sh
uv run pytest
```

The suite uses fake libraries with pre-built indexes, so no real Photos library or drive is
needed. Everything runs on macOS, since it uses `sips`, `caffeinate` and JavaScriptCore.
- **Server:** API routes, path-traversal protection, downloads, video range requests, and
  unplugged-drive handling.
- **Password:** login, lockout, and cookies.
- **Sharing:** start/stop, port conflicts, keep-awake, and the Tailscale/Funnel safety checks.
- **Frontend:** `app.js` runs under JavaScriptCore with a tiny DOM stand-in
  (`tests/frontend/`), covering routing, views, filters and the viewer.

## License

MIT. See [LICENSE](LICENSE).
