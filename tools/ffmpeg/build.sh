#!/usr/bin/env bash
# Builds our minimal LGPL ffmpeg and ffprobe for one target, once, into
# .cache/helpers/ffmpeg-<version>/<target>/. Delete that folder to rebuild.
# Needs zig, make, cmake, meson, ninja, nasm and pkg-config.
# Usage: tools/ffmpeg/build.sh <linux|windows|macos>-<x86_64|aarch64>
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
target="${1:?usage: build.sh <target>}"
jobs="$(nproc 2>/dev/null || sysctl -n hw.ncpu)"
size_limit=$((44 * 1024 * 1024))

case "$target" in
  linux-x86_64)    zig_target=x86_64-linux-musl;  os=linux;   arch=x86_64;  host=x86_64-linux-musl ;;
  linux-aarch64)   zig_target=aarch64-linux-musl; os=linux;   arch=aarch64; host=aarch64-linux-musl ;;
  windows-x86_64)  zig_target=x86_64-windows-gnu; os=mingw32; arch=x86_64;  host=x86_64-w64-mingw32 ;;
  windows-aarch64) zig_target=aarch64-windows-gnu; os=mingw32; arch=aarch64; host=aarch64-w64-mingw32 ;;
  macos-x86_64)    zig_target=x86_64-macos.11.0;  os=darwin;  arch=x86_64;  host=x86_64-apple-darwin ;;
  macos-aarch64)   zig_target=aarch64-macos.11.0; os=darwin;  arch=aarch64; host=aarch64-apple-darwin ;;
  *) echo "unknown target: $target" >&2; exit 2 ;;
esac
case "$os" in
  linux) cmake_os=Linux; meson_os=linux ;;
  mingw32) cmake_os=Windows; meson_os=windows ;;
  darwin) cmake_os=Darwin; meson_os=darwin ;;
esac

declare -A version url
while read -r name v u _; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  version[$name]=$v; url[$name]=$u
done < "$here/sources.txt"

out="$root/.cache/helpers/ffmpeg-${version[ffmpeg]}/$target"
if [[ -x "$out/bin/ffmpeg" || -x "$out/bin/ffmpeg.exe" ]]; then
  echo "$target: already built in $out"
  exit 0
fi

src="$root/.cache/src"
work="$root/.cache/build/ffmpeg-${version[ffmpeg]}/$target"
deps="$work/deps"
rm -rf "$work"
mkdir -p "$work" "$deps/include" "$deps/lib"
"$here/fetch.sh" >/dev/null

unpack() {
  mkdir -p "$work/$1"
  tar -xf "$src/$(basename "${url[$1]}")" -C "$work/$1" --strip-components=1
}

# On PATH, so configure writes no folder of ours into the binary. It drops linker
# options zig does not take and does not need, and names ARM features its way.
mkdir -p "$work/tools"
cat >"$work/tools/bb-cc" <<SCRIPT
#!/usr/bin/env bash
args=()
for a in "\$@"; do
  case \$a in
    -Wl,--pic-executable,-e,mainCRTStartup) a=-Wl,-e,mainCRTStartup ;;
    -Wl,-dynamic,-search_paths_first) continue ;;
    # "-march=armv8.2-a+dotprod" is "-mcpu=generic+v8_2a+dotprod" for zig.
    -march=armv*) a=\${a#-march=armv}; v=\${a%%-a*}; a=-mcpu=generic+v\${v/./_}a\${a#*-a} ;;
  esac
  args+=("\$a")
done
exec zig cc -target $zig_target "\${args[@]}"
SCRIPT
printf '#!/bin/sh\nexec zig ar "$@"\n' >"$work/tools/bb-ar"
printf '#!/bin/sh\nexec zig ranlib "$@"\n' >"$work/tools/bb-ranlib"
chmod +x "$work"/tools/bb-*
export PATH="$work/tools:$PATH"
cc=bb-cc
cflags="-O2 -g0"
export PKG_CONFIG_LIBDIR="$deps/lib/pkgconfig"

# For PNG cover art. Its configure does not know cross targets.
unpack zlib
(
  cd "$work/zlib"
  for f in adler32 compress crc32 deflate gzclose gzlib gzread gzwrite infback inffast inflate inftrees trees uncompr zutil; do
    $cc $cflags -D_LARGEFILE64_SOURCE=1 -c "$f.c" -o "$f.o"
  done
  bb-ar rcs "$deps/lib/libz.a" ./*.o
  cp zlib.h zconf.h "$deps/include/"
)

# The mp3 encoder.
unpack lame
(
  cd "$work/lame"
  # Every target is little-endian; configure cannot test it when cross compiling.
  CC="$cc" CFLAGS="$cflags" AR=bb-ar RANLIB=bb-ranlib ac_cv_c_bigendian=no ./configure \
    --host="$host" --prefix="$deps" --disable-shared --enable-static \
    --disable-frontend --disable-decoder --disable-gtktest >/dev/null
  make -j"$jobs" >/dev/null 2>&1
  make install >/dev/null 2>&1
)

# The AV1 encoder. Its checks only compile, as linking them takes zig minutes
# when nothing is cached. They would then miss that Windows has no strnlen_s.
unpack svtav1
cmake -S "$work/svtav1" -B "$work/svtav1/out" -G Ninja \
  -DCMAKE_SYSTEM_NAME="$cmake_os" -DCMAKE_SYSTEM_PROCESSOR="$arch" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_COMPILER="$cc" -DCMAKE_CXX_COMPILER="$cc" \
  -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY -DHAVE_STRNLEN_S=OFF \
  -DCMAKE_INSTALL_NAME_TOOL=true -DCMAKE_AR="$work/tools/bb-ar" -DCMAKE_RANLIB="$work/tools/bb-ranlib" \
  -DCMAKE_INSTALL_PREFIX="$deps" -DCMAKE_INSTALL_LIBDIR=lib \
  -DBUILD_SHARED_LIBS=OFF -DBUILD_APPS=OFF -DSVT_AV1_LTO=OFF -DREPRODUCIBLE_BUILDS=ON \
  >"$work/svtav1.log" 2>&1 && ninja -j"$jobs" -C "$work/svtav1/out" install >>"$work/svtav1.log" 2>&1 \
  || { tail -n 40 "$work/svtav1.log" >&2; exit 1; }

cat >"$work/cross.ini" <<INI
[binaries]
c = '$cc'
ar = 'bb-ar'
nasm = 'nasm'
pkg-config = 'pkg-config'
[host_machine]
system = '$meson_os'
cpu_family = '$arch'
cpu = '$arch'
endian = 'little'
INI
# meson_lib NAME OPTIONS...
meson_lib() {
  local name=$1
  shift
  unpack "$name"
  (
    # Meson leaves files where it runs.
    cd "$work/$name"
    meson setup out --cross-file "$work/cross.ini" \
      --prefix "$deps" --libdir lib --buildtype release --default-library static \
      "$@" >"$work/$name.log" 2>&1 \
      && ninja -j"$jobs" -C out install >>"$work/$name.log" 2>&1
  ) || { tail -n 40 "$work/$name.log" >&2; exit 1; }
}
# The AV1 decoder, and the sound of WebM.
meson_lib dav1d -Denable_tools=false -Denable_tests=false
# Opus cannot tell what the CPU can do on Windows on ARM.
meson_lib opus -Drtcd=disabled -Dtests=disabled -Ddocs=disabled -Dextra-programs=disabled

unpack ffmpeg
enables=()
while read -r kind name; do
  [[ -z "$kind" || "$kind" == \#* ]] && continue
  enables+=("--enable-$kind=$name")
done < "$here/components.txt"

(
  cd "$work/ffmpeg"
  # GNU nm cannot read macOS objects, so configure misses the "_" symbol prefix.
  if [[ $os == darwin ]]; then sed -i.orig 's/^extern_prefix=.*/extern_prefix=_/' configure; fi
  # Relative paths: configure writes its command line into the binary.
  ./configure \
    --enable-cross-compile --target-os="$os" --arch="$arch" \
    --cc="$cc" --ld="$cc" --ar=bb-ar --ranlib=bb-ranlib --nm=nm \
    --pkg-config=pkg-config --pkg-config-flags=--static --disable-stripping \
    --extra-cflags="$cflags -I../deps/include" --extra-ldflags="-L../deps/lib -s" \
    --enable-static --disable-shared \
    --disable-autodetect --disable-everything --disable-doc --disable-network \
    --disable-debug --disable-ffplay --disable-avdevice \
    --enable-ffmpeg --enable-ffprobe \
    --enable-zlib --enable-libmp3lame --enable-libsvtav1 --enable-libdav1d --enable-libopus \
    "${enables[@]}" >"$work/configure.log" 2>&1 || { tail -n 30 ffbuild/config.log >&2; exit 1; }
  make -j"$jobs" >"$work/make.log" 2>&1 || { tail -n 40 "$work/make.log" >&2; exit 1; }
)

ext=""; [[ $os == mingw32 ]] && ext=".exe"
programs=("$work/ffmpeg/ffmpeg$ext" "$work/ffmpeg/ffprobe$ext")
size=$(cat "${programs[@]}" | wc -c)
(( size <= size_limit )) || { echo "$target: ffmpeg + ffprobe are $size bytes, over the $size_limit byte limit" >&2; exit 1; }
mkdir -p "$out/bin" "$out/licenses"
cp "${programs[@]}" "$out/bin/"
cp "$work/ffmpeg/COPYING.LGPLv2.1" "$out/licenses/ffmpeg-COPYING.LGPLv2.1"
cp "$work/lame/COPYING" "$out/licenses/lame-COPYING"
cp "$work/zlib/LICENSE" "$out/licenses/zlib-LICENSE"
cp "$work/svtav1/LICENSE.md" "$out/licenses/svtav1-LICENSE.md"
cp "$work/svtav1/PATENTS.md" "$out/licenses/svtav1-PATENTS.md"
cp "$work/dav1d/COPYING" "$out/licenses/dav1d-COPYING"
cp "$work/opus/COPYING" "$out/licenses/opus-COPYING"
# The LGPL asks for the recipe.
cp "$here/sources.txt" "$here/components.txt" "$here/build.sh" "$out/licenses/"
ls -l "$out/bin"
