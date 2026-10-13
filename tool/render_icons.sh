#!/bin/bash
# Regenerate every platform icon from the vector masters:
#
#   assets/tayra.svg        full-colour mark on its tile
#   assets/tayra-glyph.svg  single-colour silhouette
#
# Requires Inkscape 1.x and ImageMagick 7 ("magick"). Run from anywhere:
#
#   tool/render_icons.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MARK="$ROOT/assets/tayra.svg"
GLYPH="$ROOT/assets/tayra-glyph.svg"

for cmd in inkscape magick; do
  if ! command -v "$cmd" &> /dev/null; then
    echo "❌ $cmd not found." >&2
    exit 1
  fi
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ── Frames (x0:y0:x1:y1 in SVG user units; the tile is 0..1024) ──────
TILE=0:0:1024:1024
HEAD=215:135:975:895          # tighter crop, used at 32 px and below
MASKABLE=-128:-128:1152:1152  # tile = inner 80 %, the maskable safe zone
ADAPTIVE=-256:-256:1280:1280  # tile = the 72 dp viewport of a 108 dp layer
STATUS=139:59:1051:971        # head in a 20 dp disc on a 24 dp canvas

# ── Master renders ──────────────────────────────────────────────────
# render <svg> <frame> <px> <out> [extra inkscape args]
render() {
  inkscape "$1" --export-area="$2" -w "$3" -h "$3" -o "$4" "${@:5}" &> /dev/null
}

echo "Rendering masters..."
render "$MARK" "$TILE" 1024 "$TMP/tile.png"
render "$MARK" "$HEAD" 512 "$TMP/head.png"
render "$MARK" "$MASKABLE" 1024 "$TMP/maskable.png"
render "$MARK" "$ADAPTIVE" 1728 "$TMP/foreground.png" --export-id=mark --export-id-only
render "$MARK" "$ADAPTIVE" 1728 "$TMP/background.png" --export-id=background --export-id-only
render "$GLYPH" "$ADAPTIVE" 1728 "$TMP/monochrome-src.png"
render "$GLYPH" "$STATUS" 912 "$TMP/status-src.png"

# The glyph only contributes coverage; flatten it to white-on-transparent.
# The status-bar icon is additionally clipped to a disc so that the body ends
# on an arc rather than on the straight edges of the crop.
magick "$TMP/monochrome-src.png" -alpha extract "$TMP/monochrome-mask.png"
magick "$TMP/status-src.png" -alpha extract \
  \( -size 912x912 xc:black -fill white -draw "circle 456,456 456,76" \) \
  -compose Multiply -composite "$TMP/status-mask.png"

# ── Output helpers ──────────────────────────────────────────────────
# opaque <master> <px> <out>
opaque() {
  mkdir -p "$(dirname "$3")"
  magick "$1" -resize "${2}x${2}" -alpha off -strip -define png:color-type=2 "$3"
}

# layer <master> <px> <out>   (keeps transparency)
layer() {
  mkdir -p "$(dirname "$3")"
  magick "$1" -resize "${2}x${2}" -strip -define png:color-type=6 "$3"
}

# white <mask> <px> <out>     (white, with the mask as alpha)
white() {
  mkdir -p "$(dirname "$3")"
  magick -size "${2}x${2}" xc:white \( "$1" -resize "${2}x${2}" \) \
    -alpha off -compose CopyOpacity -composite -strip -define png:color-type=6 "$3"
}

# tile_or_head <px> <out>     (picks the crop by size)
tile_or_head() {
  if [ "$1" -le 32 ]; then
    opaque "$TMP/head.png" "$1" "$2"
  else
    opaque "$TMP/tile.png" "$1" "$2"
  fi
}

# ── Flutter assets ──────────────────────────────────────────────────
echo "Flutter assets..."
opaque "$TMP/tile.png" 1024 "$ROOT/assets/tayra.png"
opaque "$TMP/head.png" 128 "$ROOT/assets/tayra-small.png"

# Rounded 512 px tile for the native Linux bundle (same recipe as
# make_rounded in flatpak/build.sh).
magick "$TMP/tile.png" -resize 512x512 -gravity center -alpha set \
  \( -size 512x512 xc:none -fill white -antialias \
     -draw "roundrectangle 0,0,511,511 85,85" \) \
  -compose CopyOpacity -composite -strip -define png:color-type=6 \
  "$ROOT/assets/tayra-rounded.png"

# ── Android (phone app and Wear OS) ─────────────────────────────────
echo "Android..."
DENSITIES=(mdpi:100 hdpi:150 xhdpi:200 xxhdpi:300 xxxhdpi:400)
for module in app wear; do
  res="$ROOT/android/$module/src/main/res"
  for entry in "${DENSITIES[@]}"; do
    density="${entry%%:*}"
    scale="${entry##*:}"
    opaque "$TMP/tile.png" $((48 * scale / 100)) "$res/mipmap-$density/ic_launcher.png"
    opaque "$TMP/background.png" $((108 * scale / 100)) "$res/drawable-$density/ic_launcher_background.png"
    layer "$TMP/foreground.png" $((108 * scale / 100)) "$res/drawable-$density/ic_launcher_foreground.png"
    if [ "$module" = app ]; then
      white "$TMP/monochrome-mask.png" $((108 * scale / 100)) "$res/drawable-$density/ic_launcher_monochrome.png"
      white "$TMP/status-mask.png" $((24 * scale / 100)) "$res/drawable-$density/ic_stat_tayra.png"
    fi
  done
done

# ── Web ─────────────────────────────────────────────────────────────
echo "Web..."
tile_or_head 32 "$ROOT/web/favicon.png"
tile_or_head 192 "$ROOT/web/icons/Icon-192.png"
tile_or_head 512 "$ROOT/web/icons/Icon-512.png"
opaque "$TMP/maskable.png" 192 "$ROOT/web/icons/Icon-maskable-192.png"
opaque "$TMP/maskable.png" 512 "$ROOT/web/icons/Icon-maskable-512.png"

# ── macOS ───────────────────────────────────────────────────────────
echo "macOS..."
for size in 16 32 64 128 256 512 1024; do
  tile_or_head "$size" "$ROOT/macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_$size.png"
done

# ── Windows ─────────────────────────────────────────────────────────
echo "Windows..."
ico_frames=()
for size in 16 24 32 48 64 128 256; do
  tile_or_head "$size" "$TMP/ico-$size.png"
  ico_frames+=("$TMP/ico-$size.png")
done
magick "${ico_frames[@]}" "$ROOT/windows/runner/resources/app_icon.ico"

echo "Done."
