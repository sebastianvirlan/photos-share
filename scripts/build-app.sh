#!/bin/sh
# Builds "Photos Share.app": the native SwiftUI app in mac/, with its own Python and the
# tools inside, so it runs on any Apple silicon Mac with nothing else installed.
#
#   scripts/build-app.sh [destination folder]
#   scripts/build-app.sh --sign "Developer ID Application: NAME (TEAMID)" --notarize PROFILE --dmg
#
# destination  Default: /Applications if writable (it is for admin users), else ~/Applications.
# --sign ID    Sign with this Developer ID (and the hardened runtime), for other Macs to open it.
#              Default: an ad-hoc signature, enough for the Mac that built it.
# --notarize P Send it to Apple's notary service and staple the ticket. P is a keychain profile
#              made once with `xcrun notarytool store-credentials P`. Needs --sign.
# --zip        Also put a zip of the app in dist/, ready to attach to a release.
# --dmg        Also put a disk image in dist/ (the app and a link to Applications), signed and
#              notarized too when --sign and --notarize are given.
#
# Building needs uv (`brew install uv`) and Swift (`xcode-select --install`); running doesn't.
set -eu
REPO="$(cd "$(dirname "$0")/.." && pwd)"
SIGN="-"; NOTARIZE=""; ZIP=""; DMG=""; DEST=""
while [ $# -gt 0 ]; do
  case "$1" in
    --sign) SIGN="$2"; shift 2 ;;
    --notarize) NOTARIZE="$2"; shift 2 ;;
    --zip) ZIP=1; shift ;;
    --dmg) DMG=1; shift ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    -*) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
    *) DEST="$1"; shift ;;
  esac
done
if [ -n "$NOTARIZE" ] && [ "$SIGN" = "-" ]; then
  echo "--notarize needs --sign with a Developer ID certificate." >&2; exit 2
fi
UV="$(command -v uv || true)"
[ -n "$UV" ] || { echo "uv not found: brew install uv" >&2; exit 1; }
command -v swift >/dev/null || { echo "Swift not found: xcode-select --install" >&2; exit 1; }
if [ -z "$DEST" ]; then
  if [ -w /Applications ]; then DEST=/Applications; else DEST="$HOME/Applications"; fi
fi
mkdir -p "$DEST"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' "$REPO/pyproject.toml")"
BUILD="$(git -C "$REPO" rev-list --count HEAD 2>/dev/null || echo 1)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/Photos Share.app"
PY="$APP/Contents/Resources/python"

echo "Preparing the Python tools…"
"$UV" sync --project "$REPO" --frozen --quiet
BASE="$("$REPO/.venv/bin/python" -c 'import sys; print(sys.base_prefix)')"
case "$BASE" in
  */uv/python/cpython-*) ;;
  *) echo "The project's Python ($BASE) isn't one uv installed, so it can't be copied into the app." >&2
     echo "Fix: uv python install 3.12 && uv venv --python-preference only-managed && uv sync" >&2
     exit 1 ;;
esac
PYV="$("$REPO/.venv/bin/python" -c 'import sys; print(f"python{sys.version_info[0]}.{sys.version_info[1]}")')"

echo "Building the Swift app…"
swift build -c release --package-path "$REPO/mac" >/dev/null
BINDIR="$(swift build -c release --package-path "$REPO/mac" --show-bin-path)"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINDIR/PhotosShare" "$APP/Contents/MacOS/PhotosShare"
# Makes the smaller video copies (found by the share next to the app's own binary).
cp "$BINDIR/photos-share-video" "$APP/Contents/MacOS/photos-share-video"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Photos Share</string>
  <key>CFBundleDisplayName</key><string>Photos Share</string>
  <key>CFBundleIdentifier</key><string>io.github.photos-share</string>
  <key>CFBundleExecutable</key><string>PhotosShare</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>Photos Share asks Photos to open a library and collect photos into an album for you to review.</string>
  <key>NSPhotoLibraryUsageDescription</key>
  <string>Photos Share deletes photos you've confirmed were imported into another library.</string>
</dict></plist>
PLIST

echo "Adding Python and the tools…"
ditto "$BASE" "$PY"
# What the tools never use: Tk, IDLE, tests, headers, pip, and the uv lock on changes.
rm -rf "$PY/include" "$PY/share" "$PY/lib/pkgconfig" "$PY"/lib/*tcl* "$PY"/lib/*tk* "$PY"/lib/itcl* \
       "$PY"/lib/thread* "$PY/lib/$PYV/config-"* "$PY/lib/$PYV/EXTERNALLY-MANAGED" \
       "$PY/lib/$PYV/test" "$PY/lib/$PYV/idlelib" "$PY/lib/$PYV/tkinter" "$PY/lib/$PYV/turtledemo" \
       "$PY/lib/$PYV/ensurepip" "$PY/lib/$PYV/lib-dynload/"_tkinter* "$PY/lib/$PYV/site-packages/"pip*
find "$PY/bin" -mindepth 1 ! -name "$PYV" ! -name python3 -exec rm -f {} +
# uv records its own install folder in Python's build settings (used only to compile C
# extensions): put back the neutral prefix the Python was built with.
sed -i '' "s#$BASE#/install#g" "$PY/lib/$PYV/"_sysconfigdata_*.py
"$UV" export --project "$REPO" --frozen --no-dev --no-emit-project --no-hashes --quiet > "$WORK/requirements.txt"
"$UV" pip install --quiet --python "$PY/bin/python3" --no-deps -r "$WORK/requirements.txt"
"$UV" build --project "$REPO" --wheel --out-dir "$WORK/wheel" --quiet
"$UV" pip install --quiet --python "$PY/bin/python3" --no-deps "$WORK"/wheel/*.whl
# Launchers (they hold this Mac's paths; the app uses `python -m photos_share.run`) and
# install records naming where things were installed from.
find "$PY/bin" -mindepth 1 ! -name "$PYV" ! -name python3 -exec rm -f {} +
find "$PY/lib" -name direct_url.json -delete
find "$PY" -name __pycache__ -type d -prune -exec rm -rf {} +
# Compiled now, since the app never writes into itself (python -B).
"$PY/bin/python3" -I -W ignore -m compileall -q -j 0 -s "$PY" "$PY/lib/$PYV" >/dev/null
"$PY/bin/python3" -I -B -m photos_share.run photos-share --help >/dev/null \
  || { echo "The bundled tools don't start." >&2; exit 1; }
LEAKS="$(grep -rlI -- "$HOME" "$APP" 2>/dev/null || true)"
if [ -n "$LEAKS" ]; then
  echo "These files in the app mention $HOME:" >&2; echo "$LEAKS" >&2; exit 1
fi

echo "Signing…"
# (--force replaces the signatures the packages came with; codesign says so for each.)
if [ "$SIGN" = "-" ]; then
  OPTS="--force --sign -"
else
  OPTS="--force --sign $SIGN --options runtime --timestamp"
fi
# Every compiled file inside first (notarization checks each), then the app itself.
find "$PY" -type f \( -name "*.so" -o -name "*.dylib" -o -perm -u+x \) | while IFS= read -r f; do
  if file -b "$f" | grep -q Mach-O; then
    if [ "$(basename "$f")" = "$PYV" ]; then
      # shellcheck disable=SC2086
      codesign $OPTS --entitlements "$REPO/mac/Python.entitlements" "$f" 2>&1 | { grep -v 'replacing existing signature' >&2 || true; }
    else
      # shellcheck disable=SC2086
      codesign $OPTS "$f" 2>&1 | { grep -v 'replacing existing signature' >&2 || true; }
    fi
    codesign --verify --strict "$f"
  fi
done
# shellcheck disable=SC2086
codesign $OPTS "$APP/Contents/MacOS/photos-share-video" 2>&1 | { grep -v 'replacing existing signature' >&2 || true; }
# shellcheck disable=SC2086
codesign $OPTS --entitlements "$REPO/mac/App.entitlements" "$APP" 2>&1 | { grep -v 'replacing existing signature' >&2 || true; }
codesign --verify --strict "$APP"

if [ -n "$NOTARIZE" ]; then
  echo "Notarizing (a few minutes)…"
  ditto -c -k --keepParent "$APP" "$WORK/notarize.zip"
  xcrun notarytool submit "$WORK/notarize.zip" --keychain-profile "$NOTARIZE" --wait
  xcrun stapler staple "$APP"
fi

rm -rf "$DEST/Photos Share.app"
ditto "$APP" "$DEST/Photos Share.app"
echo "Built: $DEST/Photos Share.app (version $VERSION, $(du -sh "$DEST/Photos Share.app" | cut -f1))"
if [ -n "$ZIP" ]; then
  mkdir -p "$REPO/dist"
  OUT="$REPO/dist/Photos-Share-$VERSION.zip"
  rm -f "$OUT"
  ditto -c -k --keepParent "$DEST/Photos Share.app" "$OUT"
  echo "Zipped: $OUT"
fi
if [ -n "$DMG" ]; then
  mkdir -p "$REPO/dist" "$WORK/dmg"
  OUT="$REPO/dist/Photos-Share-$VERSION.dmg"
  rm -f "$OUT"
  ditto "$DEST/Photos Share.app" "$WORK/dmg/Photos Share.app"
  ln -s /Applications "$WORK/dmg/Applications"
  hdiutil create -quiet -volname "Photos Share $VERSION" -srcfolder "$WORK/dmg" -fs HFS+ -format ULFO "$OUT"
  if [ "$SIGN" != "-" ]; then
    codesign --sign "$SIGN" --timestamp "$OUT"
  fi
  if [ -n "$NOTARIZE" ]; then
    echo "Notarizing the disk image…"
    xcrun notarytool submit "$OUT" --keychain-profile "$NOTARIZE" --wait
    xcrun stapler staple "$OUT"
  fi
  echo "Disk image: $OUT ($(du -h "$OUT" | cut -f1))"
fi
echo "Open it from Applications; it shows one window with the tools in a sidebar."
[ -z "${NO_REVEAL:-}" ] && open -R "$DEST/Photos Share.app" 2>/dev/null || true   # show it in Finder
