#!/usr/bin/env bash
# Makes the downloads of one target in zig-out/packages/: a tarball and an
# AppImage for Linux, a zip for Windows, a disk image for macOS (on a mac only).
# "sources" makes the helpers' source archive, to publish next to them.
# Usage: tools/package/package.sh <linux|windows|macos>-<x86_64|aarch64> | sources
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
target="${1:?usage: package.sh <target> | sources}"
cd "$root"

version="$(sed -n 's/^ *\.version = "\(.*\)",$/\1/p' build.zig.zon)"
ffmpeg="$(sed -n 's/^ffmpeg \([^ ]*\) .*/\1/p' tools/ffmpeg/sources.txt)"
name="blackbeard-$version-$target"
out="$root/zig-out/packages"
work="$root/.cache/package/$target"
app="$work/$name"
bin="$app/bin"
licenses="$app/licenses"
rm -rf "$work"

tarball() { tar -C "$work" --sort=name --owner=root:0 --group=root:0 -czf "$out/$1.tar.gz" "$1"; }

mkdir -p "$out"

if [[ $target == sources ]]; then
  name="blackbeard-$version-helper-sources"
  mkdir -p "$work/$name"/{ffmpeg,third_party,tools}
  while read -r lib _ url sha; do
    [[ -z "$lib" || "$lib" == \#* ]] && continue
    file=".cache/src/$(basename "$url")"
    echo "$sha  $file" | sha256sum -c --quiet -
    cp "$file" "$work/$name/ffmpeg/"
  done < tools/ffmpeg/sources.txt
  cp -r third_party/sacd-ripper "$work/$name/third_party/"
  cp -r tools/ffmpeg tools/sacd_extract "$work/$name/tools/"
  cp build.zig build.zig.zon "$work/$name/"
  tarball "$name"
  exit
fi

case "$target" in
  linux-x86_64)
    zig_target=x86_64-linux-gnu.2.28
    runtime_sha=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d ;;
  linux-aarch64)
    zig_target=aarch64-linux-gnu.2.28
    runtime_sha=00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444 ;;
  windows-x86_64) zig_target=x86_64-windows-gnu ;;
  windows-aarch64) zig_target=aarch64-windows-gnu ;;
  macos-x86_64) zig_target=x86_64-macos.11.0 ;;
  macos-aarch64) zig_target=aarch64-macos.11.0 ;;
  *) echo "unknown target: $target" >&2; exit 2 ;;
esac
os="${target%-*}"
exe=""; [[ $os == windows ]] && exe=".exe"

if [[ $os == macos ]]; then
  contents="$app/BlackBeard.app/Contents"
  app="$contents/MacOS"
  bin="$contents/Helpers"
  licenses="$contents/Resources/licenses"
fi

# build.sh needs a newer bash than macOS has; build its ffmpeg on Linux.
[[ -d ".cache/helpers/ffmpeg-$ffmpeg/$target" ]] || tools/ffmpeg/build.sh "$target"
zig build helpers
zig build --release -Dtarget="$zig_target" --prefix "$work/build"

mkdir -p "$app" "$bin" "$licenses"
cp "$work/build/bin/blackbeard$exe" "$app/"
cp LICENSE "$licenses/BlackBeard.txt"
for from in ".cache/helpers/ffmpeg-$ffmpeg/$target" "zig-out/helpers/$target"; do
  cp "$from"/bin/* "$bin/"
  cp "$from"/licenses/* "$licenses/"
done
mv "$licenses/sources.txt" "$licenses/ffmpeg-sources.txt"
mv "$licenses/components.txt" "$licenses/ffmpeg-components.txt"
mv "$licenses/build.sh" "$licenses/ffmpeg-build.sh"
for tool in "ffmpeg$exe" "ffprobe$exe" "sacd_extract$exe"; do
  [[ -f "$bin/$tool" ]] || { echo "missing helper: $tool" >&2; exit 1; }
done

sed "s/@VERSION@/$version/" "$here/SOURCES.txt" > "$licenses/SOURCES.txt"
cp third_party/SDL3-3.4.20/LICENSE.txt "$licenses/SDL3.txt"
cp third_party/SDL3-3.4.20/src/video/yuv2rgb/LICENSE "$licenses/yuv2rgb.txt"
cp assets/fonts/OFL-Inter.txt "$licenses/Inter-font-OFL.txt"
sed -n '/^This software is available under 2 licenses/,/^ALTERNATIVE B/p' third_party/stb/stb_truetype.h > "$licenses/stb_truetype.txt"
libc="$(zig env | sed -n 's/^ *\.lib_dir = "\(.*\)",$/\1/p')/libc"
if [[ $os == linux ]]; then
  cp "$libc/musl/COPYRIGHT" "$licenses/musl.txt"
  for f in third_party/wayland/generated/*-protocol.c; do
    printf '%s\n' "$(basename "$f")"
    sed -n '/^\/\*$/,/^ \*\/$/p' "$f"
  done > "$licenses/wayland-protocols.txt"
elif [[ $os == windows ]]; then
  cp "$libc/mingw/COPYING" "$licenses/mingw-w64.txt"
fi

if [[ $os == windows ]]; then
  rm -f "$out/$name.zip"
  (cd "$work" && zip -qrX "$out/$name.zip" "$name")
  exit
fi
if [[ $os == macos ]]; then
  sed "s/@VERSION@/$version/" "$here/Info.plist" > "$contents/Info.plist"
  cp assets/icons/blackbeard.icns "$contents/Resources/"
  # "-" signs without an Apple account: it runs, but macOS warns the first time.
  for f in "$bin"/* "$work/$name/BlackBeard.app"; do
    codesign --force --options runtime --sign - "$f"
  done
  ln -s /Applications "$work/$name/Applications"
  hdiutil create -quiet -ov -volname BlackBeard -srcfolder "$work/$name" -format UDZO "$out/$name.dmg"
  exit
fi
tarball "$name"

# An AppImage is a runtime with the app's folder as a squashfs behind it.
runtime="$root/.cache/src/appimage-runtime-20251108-${target#*-}"
if [[ ! -f "$runtime" ]]; then
  curl -sSfL -o "$runtime.part" "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-${target#*-}"
  mv "$runtime.part" "$runtime"
fi
echo "$runtime_sha  $runtime" | sha256sum -c --quiet -
cp "$here/blackbeard.desktop" "$app/"
cp assets/icons/icon-256.png "$app/blackbeard.png"
ln -s blackbeard.png "$app/.DirIcon"
ln -s blackbeard "$app/AppRun"
mksquashfs "$app" "$work/app.squashfs" -root-owned -noappend -comp zstd -quiet -no-progress
cat "$runtime" "$work/app.squashfs" > "$out/$name.AppImage"
chmod +x "$out/$name.AppImage"
