#!/usr/bin/env bash
# Builds offmusic-x86_64.AppImage from a Flutter Linux release build.
#
# Usage (from the repo root):
#   bash installer/build-appimage.sh [version]
#
# Requirements:
#   flutter, appimagetool (auto-downloaded if not on PATH), imagemagick or
#   the png icon already at off_music_icon.png (512×512 recommended).
#
# Output: offmusic-<version>-x86_64.AppImage in the repo root.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-$(grep '^version:' "$REPO_ROOT/pubspec.yaml" | awk '{print $2}' | cut -d+ -f1)}"
BUNDLE="$REPO_ROOT/build/linux/x64/release/bundle"
APPDIR="$REPO_ROOT/build/AppDir"
OUTPUT="$REPO_ROOT/offmusic-${VERSION}-x86_64.AppImage"

echo "==> Building Flutter Linux release (v$VERSION) …"
cd "$REPO_ROOT"

# Flutter resolves clang++ symlinks to find the linker directory. On systems
# where the LLVM installation omits ld/ld.lld (e.g. Ubuntu LLVM apt packages),
# we place wrapper scripts next to a ld symlink so Flutter finds all tools in
# one directory — without needing root to touch /usr/lib/llvm-*/bin/.
WRAP_DIR="$(mktemp -d)"
_cleanup_wrap() { rm -rf "$WRAP_DIR"; }
trap _cleanup_wrap EXIT

for _bin in clang++ clang; do
  printf '#!/usr/bin/env bash\nexec /usr/lib/llvm-18/bin/%s "$@"\n' "$_bin" > "$WRAP_DIR/$_bin"
  chmod +x "$WRAP_DIR/$_bin"
done
ln -sf /usr/bin/ld                      "$WRAP_DIR/ld"
ln -sf /usr/lib/llvm-18/bin/llvm-ar     "$WRAP_DIR/llvm-ar"

PATH="$WRAP_DIR:$PATH" flutter build linux --release

echo "==> Assembling AppDir …"
rm -rf "$APPDIR"
mkdir -p \
  "$APPDIR/usr/lib" \
  "$APPDIR/usr/data" \
  "$APPDIR/usr/share/applications" \
  "$APPDIR/usr/share/icons/hicolor/256x256/apps" \
  "$APPDIR/usr/share/icons/hicolor/512x512/apps"

# Flutter embedder resolves /proc/self/exe to find lib/libapp.so and data/
# relative to the executable — keep them as siblings under usr/.
cp "$BUNDLE/offmusic"         "$APPDIR/usr/offmusic"
cp -r "$BUNDLE/data/."        "$APPDIR/usr/data/"
cp -r "$BUNDLE/lib/."         "$APPDIR/usr/lib/"
# Bundle yt-dlp next to the executable if present in linux/tools/ or already in the bundle
if [[ -f "$REPO_ROOT/linux/tools/yt-dlp" ]]; then
  cp "$REPO_ROOT/linux/tools/yt-dlp" "$APPDIR/usr/yt-dlp"
  chmod +x "$APPDIR/usr/yt-dlp"
elif [[ -f "$BUNDLE/yt-dlp" ]]; then
  cp "$BUNDLE/yt-dlp" "$APPDIR/usr/yt-dlp"
fi

# Desktop entry
cp "$REPO_ROOT/installer/offmusic.desktop" \
   "$APPDIR/usr/share/applications/offmusic.desktop"
cp "$REPO_ROOT/installer/offmusic.desktop" \
   "$APPDIR/offmusic.desktop"   # AppImage spec requires it at the root too

# Icon — convert the PNG to 256×256 and 512×512 (requires imagemagick)
ICON_SRC="$REPO_ROOT/off_music_icon.png"
if command -v convert &>/dev/null; then
  convert "$ICON_SRC" -resize 256x256 \
    "$APPDIR/usr/share/icons/hicolor/256x256/apps/offmusic.png"
  convert "$ICON_SRC" -resize 512x512 \
    "$APPDIR/usr/share/icons/hicolor/512x512/apps/offmusic.png"
  convert "$ICON_SRC" -resize 256x256 "$APPDIR/offmusic.png"
else
  echo "  [warn] imagemagick not found — copying icon as-is (may not be square)"
  cp "$ICON_SRC" "$APPDIR/usr/share/icons/hicolor/256x256/apps/offmusic.png"
  cp "$ICON_SRC" "$APPDIR/offmusic.png"
fi
# Symlink for the AppImage root icon (some tools look for .DirIcon)
ln -sf offmusic.png "$APPDIR/.DirIcon"

# AppRun — the entry point executed when the AppImage is run
cat > "$APPDIR/AppRun" << 'APPRUN'
#!/usr/bin/env bash
HERE="$(dirname "$(readlink -f "$0")")"
export LD_LIBRARY_PATH="$HERE/usr/lib:${LD_LIBRARY_PATH:-}"
exec "$HERE/usr/offmusic" "$@"
APPRUN
chmod +x "$APPDIR/AppRun"

echo "==> Packaging AppImage …"

# Download appimagetool if not on PATH
APPIMAGETOOL="$(command -v appimagetool || true)"
if [[ -z "$APPIMAGETOOL" ]]; then
  TOOL="$REPO_ROOT/build/appimagetool-x86_64.AppImage"
  if [[ ! -f "$TOOL" ]]; then
    echo "  appimagetool not found — downloading …"
    curl -sSL -o "$TOOL" \
      "https://github.com/AppImage/AppImageKit/releases/download/continuous/appimagetool-x86_64.AppImage"
    chmod +x "$TOOL"
  fi
  APPIMAGETOOL="$TOOL"
fi

ARCH=x86_64 APPIMAGE_EXTRACT_AND_RUN=1 "$APPIMAGETOOL" "$APPDIR" "$OUTPUT"

echo ""
echo "==> Done: $OUTPUT"
