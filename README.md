# photos-share

[![Buy Me a Coffee on Ko-fi](https://img.shields.io/badge/Ko--fi-Buy%20me%20a%20coffee-FF5E5B?logo=ko-fi&logoColor=white)](https://ko-fi.com/sebastianvirlan)

Browse and tidy up your macOS Photos libraries, including old ones on an external drive,
without opening them one by one in Photos.

- **Share them** as a Photos-style website served from your Mac, or browse them in the
  iPhone app. Your Mac stays the source of truth: nothing is uploaded to a cloud service.
- **Merge them:** copy photos from one library into another (keeping edits editable when
  the destination is your System Photo Library), then remove from the source only what has
  verifiably arrived.
- **Tidy them:** find duplicates within a library, and pictures kept in more than one.

![The Import tool copying photos between two libraries](docs/screenshots/mac-importer.jpg)

<p>
<img src="docs/screenshots/web-years.jpg" width="49%" alt="Years view on the website">
<img src="docs/screenshots/web-viewer.jpg" width="49%" alt="A photo open on the website">
</p>
<p>
<img src="docs/screenshots/ios-grid.jpg" width="32%" alt="All Photos in the iPhone app">
<img src="docs/screenshots/ios-years.jpg" width="32%" alt="Years in the iPhone app">
<img src="docs/screenshots/ios-albums.jpg" width="32%" alt="Albums in the iPhone app">
</p>

Photos in the screenshots are from [Unsplash](https://unsplash.com) (see
[Credits](#credits)); the libraries are made up.

## Requirements

- A Mac with Apple silicon, macOS 14 or later. Libraries from any Photos version can be
  read, back to Photos 1.x (OS X 10.10).
- To share beyond your Mac: [Tailscale](https://tailscale.com) (free for personal use).
  Viewers either install it too, or use a public Funnel link with a password.
- The iPhone app needs iOS 26.

macOS asks for these permissions the first time they're needed. All are under System
Settings → Privacy & Security:
- **Photos:** to import into, and delete from, your System Photo Library.
- **Automation → Photos:** to open a library in Photos and make albums.
- **Full Disk Access:** only if macOS blocks reading a library; the app says when.

The tools never change a library's database directly. Changes go through Photos itself:
PhotoKit for the System Photo Library, and Photos' import or AppleScript for the others.
Anything deleted from the System Photo Library goes to Recently Deleted. From other
libraries, photos are put in an album for you to delete in Photos.

## Install

Download `Photos-Share-<version>.dmg` from the
[latest release](https://github.com/sebastianvirlan/photos-share/releases/latest), open it and
drag **Photos Share** to Applications.

The app isn't notarized by Apple yet, so macOS blocks it the first time. Open it once, then
go to System Settings → Privacy & Security, scroll down to “Photos Share was blocked…” and
click **Open Anyway**. Or, in Terminal:

```sh
xattr -dr com.apple.quarantine "/Applications/Photos Share.app"
```

Until it's signed with a Developer ID, each update also asks again for the permissions
above.

Or build it from source:

```sh
git clone https://github.com/sebastianvirlan/photos-share.git
cd photos-share
scripts/build-app.sh          # builds Photos Share.app in /Applications and shows it in Finder
```

## Mac app

A native SwiftUI app (in `mac/`). It carries its own Python with the tools inside, so once
built it runs on any Apple silicon Mac with nothing else installed.

Building needs `uv` (`brew install uv`) and Swift (`xcode-select --install`). Xcode isn't
needed. To update, `git pull` and run the script again.

For other Macs, sign it with a Developer ID, have Apple notarize it, and zip it (needs an
Apple Developer account; the profile is made once with `xcrun notarytool store-credentials`):

```sh
scripts/build-app.sh --sign "Developer ID Application: NAME (TEAMID)" --notarize PROFILE --dmg
```

`--dmg` (or `--zip`) puts a disk image (or zip) for a release in `dist/`.

Without `--sign` the app gets an ad-hoc signature: fine on the Mac that built it, but a copy
downloaded elsewhere is blocked by Gatekeeper.

One window, with the tools in a sidebar (⌘1–⌘7). Each tool keeps running when you switch
to another, so an import, a comparison and a duplicate scan can go at the same time; the
sidebar shows what each is doing. Closing the window keeps the app (and sharing) running;
click its Dock icon, or the menu bar icon, to bring it back. Quitting while something runs
asks first.
- **iPhone:** import from an iPhone connected by cable into a library you choose. Photos
  already in the library are marked. After importing, it can remove from the iPhone the
  photos verified to be in the library: each is copied off the iPhone and compared first,
  and photos edited on the iPhone stay there. Photos can also come from the iPhone app
  without a cable (see [iPhone app](#iphone-app)).
- **Overview:** when you're merging several libraries into one, shows how far each has
  come: how many of its photos are verified in the destination. Each one links to Import
  (for what's missing) or Clean Up (to remove what's safely there).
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
- **Clean Up:** pick the two libraries, see the three groups as thumbnails,
  compare any photo side by side, then **Move to Trash**, **Delete N Photos** (when the source
  is the System Photo Library) or **Mark in Photos**. Every action re-checks both libraries
  first.
- **Find Duplicates:** pick one library and scan it. Exact copies (the same file more than
  once) and look-alikes (the same picture saved again: resized, recompressed, re-exported,
  sent through a messaging app) are shown in groups, with a suggested copy to keep (biggest,
  then edited, favourite, in most albums…); click another to keep it instead, double-click to
  open. Exact groups start selected; look-alikes wait for you to check them. The kept photo
  first gets the others' favourite, albums, keywords, title, caption and place, then the
  copies are deleted (System Photo Library: to Recently Deleted) or put in the album
  “Duplicates to delete”. Previews are hashed once and remembered, so later scans are quick.
- **Across Libraries:** add several libraries (or the folder that holds them) and see which
  pictures are in more than one. Pick the library each one stays in, and the other copies
  are removed. Every library is read again first, and a copy is only removed if the kept
  one is still there and checks out.
- **Sharing:** choose libraries or folders and who can see them (this Mac, Tailscale, or a
  public link with a password). Then set the options: hidden photos, screenshots,
  downloads, smaller video copies, and keep-awake. The viewer password is kept in your
  Keychain. The app can open at login, start sharing when it opens (waiting for the
  library's drive to connect), and show sharing in the menu bar.

![Clean Up comparing two libraries](docs/screenshots/mac-cleanup.jpg)

![Find Duplicates grouping copies in one library](docs/screenshots/mac-duplicates.jpg)

To try Python changes without rebuilding, start the app's binary with `PS_REPO` set to the
checkout: it then runs the tools from there through uv, as does a bare `swift build` binary.

Layout check without clicking around: `$(swift build --package-path mac --show-bin-path)/PhotosShare --snapshot /tmp/shots` renders the Clean Up window to PNGs with sample data.

## iPhone app

A native iOS 26 app (in `ios/`) for browsing a share. Enter the link shown on the Mac under
Sharing (and the password, if there is one). Then browse each library by Years, Months
and All Photos, with Albums, People, Places, On This Day, Favourites and filters. Live Photos
play, videos stream, and photos can be saved to the iPhone's own library.

**Send to Mac:** while the Mac shares on the private (Tailscale) link, select photos on the
iPhone and send them to the Mac, which adds them to the library chosen in its iPhone tool
as they arrive, whenever the Mac app is open. **Send and Remove** deletes each photo from the
iPhone only once the Mac confirms it's in the library.

It isn't on the App Store. Build it with Xcode (`ios/PhotosShare.xcodeproj`), or as an
.ipa for your devices or TestFlight:

```sh
scripts/build-ipa.sh --team ABCDE12345 [--method release-testing|app-store-connect|debugging]
```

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

The other tools (`photos-import`, `photos-dedupe`, `photos-duplicates`, `photos-across`,
`photos-iphone`) also run on their own; `--help` lists their options.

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

`--edited` is `skip` (the default), `flatten` (as they look now) or `both`. `--edits-again`
also imports, as a copy, photos the destination has only without the edit made in the
source.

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

## Support

photos-share is free. If it saved you some time, you can
[buy me a coffee on Ko-fi](https://ko-fi.com/sebastianvirlan).

## Credits

Photos in the screenshots are by Unsplash photographers, used under the
[Unsplash License](https://unsplash.com/license) via [Lorem Picsum](https://picsum.photos).

## License

MIT. See [LICENSE](LICENSE).
