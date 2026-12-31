#!/usr/bin/env bash
# Makes the downloads of one target in zig-out/packages/: an AppImage and a .tar.gz
# with an install script for Linux, a portable exe for Windows, a universal .pkg
# installer and disk image for macOS (on a mac only). For the .msi it leaves the
# Windows files in zig-out/msi/.
# "sources" makes the helpers' source archive.
# Usage: tools/package/package.sh <linux|windows>-<x86_64|aarch64> | macos-universal | sources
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

mkdir -p "$out"

if [[ $target == sources ]]; then
  name="blackbeard-$version-helper-sources"
  mkdir -p "$work/$name"/{ffmpeg,third_party,tools}
  tools/ffmpeg/fetch.sh | xargs -d '\n' cp -t "$work/$name/ffmpeg/"
  cp -r third_party/sacd-ripper "$work/$name/third_party/"
  cp -r tools/ffmpeg tools/sacd_extract "$work/$name/tools/"
  cp build.zig build.zig.zon "$work/$name/"
  tar -C "$work" --sort=name --owner=root:0 --group=root:0 -czf "$out/$name.tar.gz" "$name"
  exit
fi

builds="$target"
case "$target" in
  linux-x86_64)
    zig_target=x86_64-linux-gnu.2.28
    runtime_sha=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d ;;
  linux-aarch64)
    zig_target=aarch64-linux-gnu.2.28
    runtime_sha=00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444 ;;
  windows-x86_64) zig_target=x86_64-windows-gnu ;;
  windows-aarch64) zig_target=aarch64-windows-gnu ;;
  macos-universal) builds="macos-x86_64 macos-aarch64" ;;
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

mkdir -p "$app" "$bin" "$licenses"
for build in $builds; do
  # build.sh needs a newer bash than macOS has; build its ffmpeg on Linux.
  [[ -d ".cache/helpers/ffmpeg-$ffmpeg/$build" ]] || tools/ffmpeg/build.sh "$build"
  zig build "helpers-$build"
  [[ $os == macos ]] && zig_target="${build#macos-}-macos.11.0"
  zig build --release -Dtarget="$zig_target" --prefix "$work/$build"
  for from in ".cache/helpers/ffmpeg-$ffmpeg/$build" "zig-out/helpers/$build"; do
    cp "$from"/bin/* "$work/$build/bin/"
    cp "$from"/licenses/* "$licenses/"
  done
done
cp LICENSE "$licenses/BlackBeard.txt"
if [[ $os == macos ]]; then
  for f in "$work/macos-x86_64/bin"/*; do
    lipo -create "$work"/macos-*/bin/"$(basename "$f")" -output "$bin/$(basename "$f")"
  done
else
  cp "$work/$target/bin"/* "$bin/"
fi
mv "$bin/blackbeard$exe" "$app/"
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
  # src/tools/portable.zig unpacks the zip; -A makes its offsets count from the exe's start.
  (cd "$app" && zip -qrXD "$work/helpers.zip" bin licenses)
  cat "$app/blackbeard.exe" "$work/helpers.zip" > "$out/$name.exe"
  zip -qA "$out/$name.exe"
  rm -rf "zig-out/msi/$name"
  mkdir -p zig-out/msi
  mv "$app" zig-out/msi/
  exit
fi
if [[ $os == macos ]]; then
  sed "s/@VERSION@/$version/" "$here/Info.plist" > "$contents/Info.plist"
  cp assets/icons/blackbeard.icns "$contents/Resources/"
  # "-" signs without an Apple account: it runs, but macOS warns the first time.
  for f in "$bin"/* "$work/$name/BlackBeard.app"; do
    codesign --force --options runtime --sign - "$f"
  done
  pkgbuild --analyze --root "$work/$name" "$work/parts.plist"
  # Else it would update a copy found elsewhere instead of /Applications.
  plutil -replace 0.BundleIsRelocatable -bool NO "$work/parts.plist"
  pkgbuild --root "$work/$name" --component-plist "$work/parts.plist" --install-location /Applications \
    --identifier com.alexledezma.blackbeard --version "$version" "$work/blackbeard.pkg"
  productbuild --package "$work/blackbeard.pkg" "$out/$name.pkg"
  ln -s /Applications "$work/$name/Applications"
  hdiutil create -quiet -ov -volname BlackBeard -srcfolder "$work/$name" -format UDZO "$out/$name.dmg"
  exit
fi

cp "$here/blackbeard.desktop" "$app/"
cp assets/icons/icon-256.png "$app/blackbeard.png"
cp "$here/install.sh" "$here/uninstall.sh" "$app/"
tar -C "$work" --sort=name --owner=root:0 --group=root:0 -czf "$out/$name.tar.gz" "$name"
rm "$app/install.sh" "$app/uninstall.sh"

# An AppImage is a runtime with the app's folder as a squashfs behind it.
mkdir -p .cache/src
runtime="$root/.cache/src/appimage-runtime-20251108-${target#*-}"
if [[ ! -f "$runtime" ]]; then
  curl -sSfL -o "$runtime.part" "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-${target#*-}"
  mv "$runtime.part" "$runtime"
fi
echo "$runtime_sha  $runtime" | sha256sum -c --quiet -
ln -s blackbeard.png "$app/.DirIcon"
ln -s blackbeard "$app/AppRun"
mksquashfs "$app" "$work/app.squashfs" -root-owned -noappend -comp zstd -quiet -no-progress
cat "$runtime" "$work/app.squashfs" > "$out/$name.AppImage"
chmod +x "$out/$name.AppImage"
