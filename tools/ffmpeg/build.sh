#!/usr/bin/env bash
# Builds our minimal LGPL ffmpeg and ffprobe for one target, once, into
# .cache/helpers/ffmpeg-<version>/<target>/. Delete that folder to rebuild.
# Usage: tools/ffmpeg/build.sh <linux|windows|macos>-<x86_64|aarch64>
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
target="${1:?usage: build.sh <target>}"
jobs="$(nproc 2>/dev/null || sysctl -n hw.ncpu)"

case "$target" in
  linux-x86_64)    zig_target=x86_64-linux-musl;  os=linux;   arch=x86_64;  host=x86_64-linux-musl ;;
  linux-aarch64)   zig_target=aarch64-linux-musl; os=linux;   arch=aarch64; host=aarch64-linux-musl ;;
  windows-x86_64)  zig_target=x86_64-windows-gnu; os=mingw32; arch=x86_64;  host=x86_64-w64-mingw32 ;;
  windows-aarch64) zig_target=aarch64-windows-gnu; os=mingw32; arch=aarch64; host=aarch64-w64-mingw32 ;;
  macos-x86_64)    zig_target=x86_64-macos.11.0;  os=darwin;  arch=x86_64;  host=x86_64-apple-darwin ;;
  macos-aarch64)   zig_target=aarch64-macos.11.0; os=darwin;  arch=aarch64; host=aarch64-apple-darwin ;;
  *) echo "unknown target: $target" >&2; exit 2 ;;
esac

declare -A version url sha
while read -r name v u s; do
  [[ -z "$name" || "$name" == \#* ]] && continue
  version[$name]=$v; url[$name]=$u; sha[$name]=$s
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
mkdir -p "$src" "$work" "$deps/include" "$deps/lib"

# Downloads a source once, checks its hash and unpacks it.
unpack() {
  local name=$1 file="$src/$(basename "${url[$1]}")"
  if [[ ! -f "$file" ]]; then curl -sSfL -o "$file.part" "${url[$name]}" && mv "$file.part" "$file"; fi
  echo "${sha[$name]}  $file" | sha256sum -c --quiet - || { echo "bad hash: $file" >&2; exit 1; }
  mkdir -p "$work/$name"
  tar -xf "$file" -C "$work/$name" --strip-components=1
}

# On PATH, so configure writes no folder of ours into the binary. It drops linker
# options zig does not take and does not need.
mkdir -p "$work/tools"
cat >"$work/tools/bb-cc" <<SCRIPT
#!/usr/bin/env bash
args=()
for a in "\$@"; do
  case \$a in
    -Wl,--pic-executable,-e,mainCRTStartup) a=-Wl,-e,mainCRTStartup ;;
    -Wl,-dynamic,-search_paths_first) continue ;;
  esac
  args+=("\$a")
done
exec zig cc -target $zig_target "\${args[@]}"
SCRIPT
chmod +x "$work/tools/bb-cc"
export PATH="$work/tools:$PATH"
cc=bb-cc
cflags="-Os -g0"

# For PNG cover art. Its configure does not know cross targets.
unpack zlib
(
  cd "$work/zlib"
  for f in adler32 compress crc32 deflate gzclose gzlib gzread gzwrite infback inffast inflate inftrees trees uncompr zutil; do
    $cc $cflags -D_LARGEFILE64_SOURCE=1 -c "$f.c" -o "$f.o"
  done
  zig ar rcs "$deps/lib/libz.a" ./*.o
  cp zlib.h zconf.h "$deps/include/"
)

# The mp3 encoder.
unpack lame
(
  cd "$work/lame"
  # Every target is little-endian; configure cannot test it when cross compiling.
  CC="$cc" CFLAGS="$cflags" AR="zig ar" RANLIB="zig ranlib" ac_cv_c_bigendian=no ./configure \
    --host="$host" --prefix="$deps" --disable-shared --enable-static \
    --disable-frontend --disable-decoder --disable-gtktest >/dev/null
  make -j"$jobs" >/dev/null 2>&1
  make install >/dev/null 2>&1
)

unpack ffmpeg
enables=()
while read -r kind name; do
  [[ -z "$kind" || "$kind" == \#* ]] && continue
  enables+=("--enable-$kind=$name")
done < "$here/components.txt"

(
  cd "$work/ffmpeg"
  # Relative paths: configure writes its command line into the binary.
  ./configure \
    --enable-cross-compile --target-os="$os" --arch="$arch" \
    --cc="$cc" --ld="$cc" --ar="zig ar" --ranlib="zig ranlib" --nm=nm \
    --pkg-config=false --disable-stripping \
    --extra-cflags="$cflags -I../deps/include" --extra-ldflags="-L../deps/lib -s" \
    --enable-small --enable-static --disable-shared \
    --disable-autodetect --disable-everything --disable-doc --disable-network \
    --disable-debug --disable-ffplay --disable-avdevice --disable-x86asm \
    --enable-ffmpeg --enable-ffprobe \
    --enable-zlib --enable-libmp3lame \
    "${enables[@]}" >"$work/configure.log" 2>&1 || { tail -n 30 ffbuild/config.log >&2; exit 1; }
  # GNU nm cannot read macOS objects, so configure misses the "_" symbol prefix.
  if [[ $os == darwin ]]; then
    sed -i.orig 's/^#define EXTERN_PREFIX ""$/#define EXTERN_PREFIX "_"/; s/^#define EXTERN_ASM $/#define EXTERN_ASM _/' config.h
    sed -i.orig 's/^EXTERN_PREFIX=$/EXTERN_PREFIX=_/' ffbuild/config.mak
  fi
  make -j"$jobs" >"$work/make.log" 2>&1 || { tail -n 40 "$work/make.log" >&2; exit 1; }
)

ext=""; [[ $os == mingw32 ]] && ext=".exe"
mkdir -p "$out/bin" "$out/licenses"
cp "$work/ffmpeg/ffmpeg$ext" "$work/ffmpeg/ffprobe$ext" "$out/bin/"
cp "$work/ffmpeg/COPYING.LGPLv2.1" "$out/licenses/ffmpeg-COPYING.LGPLv2.1"
cp "$work/lame/COPYING" "$out/licenses/lame-COPYING"
cp "$work/zlib/LICENSE" "$out/licenses/zlib-LICENSE"
# The LGPL asks for the recipe.
cp "$here/sources.txt" "$here/components.txt" "$here/build.sh" "$out/licenses/"
ls -l "$out/bin"
