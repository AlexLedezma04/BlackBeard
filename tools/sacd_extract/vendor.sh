#!/usr/bin/env bash
# Copies the files we build from sacd-ripper, at the commit of the 0.3.9.3 release
# binaries, into third_party/sacd-ripper/. Run again only to move the pin.
set -euo pipefail

repo=https://github.com/EuFlo/sacd-ripper.git
commit=c9af7d40a2a186aee1763ddc4c73f60c32270f8c

root="$(cd "$(dirname "$0")/../.." && pwd)"
dest="$root/third_party/sacd-ripper"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

git clone -q "$repo" "$tmp/src"
git -C "$tmp/src" checkout -q "$commit"

rm -rf "$dest"
mkdir -p "$dest"
cd "$tmp/src"
# no_xml.c stands in for scarletbook_xml.c, which needs libxml2.
# socket.c includes usocket.c and wsocket.c.
files=(
  COPYING
  tools/sacd_extract/{main.c,getopt.c,getopt1.c,getopt.h}
  libs/libcommon/{charset,fileutils,log,logging,pb_decode,pb_encode,socket,timeout,usocket,utils,wsocket}.c
  libs/libcommon/{charset,fileutils,list,log,logging,pb_decode,pb_encode,pb,socket,timeout,usocket,utils,wsocket}.h
  libs/libcommon/sys
  libs/libdstdec
  libs/libid3
  libs/libsacd/{cuesheet,dsdiff,dsf,iso_writer,sacd_input,sacd_pb_stream,sacd_reader,sacd_ripper.pb,scarletbook,scarletbook_helpers,scarletbook_id3,scarletbook_output,scarletbook_print,scarletbook_read}.c
  libs/libsacd/{cuesheet,dsdiff,dsf,endianess,sacd_input,sacd_pb_stream,sacd_reader,sacd_read_internal,sacd_ripper.pb,scarletbook,scarletbook_helpers,scarletbook_id3,scarletbook_output,scarletbook_print,scarletbook_read,scarletbook_xml,version}.h
  # musl and macOS lack SACD text charsets such as SHIFT_JISX0213.
  libs/libiconv/COPYING.LIB
  libs/libiconv/include/iconv.h.in
  libs/libiconv/lib/{config.h.in,iconv.c}
  libs/libiconv/lib/*.h
  libs/libiconv/lib/*.def
  libs/libiconv/libcharset/include/localcharset.h.in
  libs/libiconv/libcharset/lib/localcharset.c
)
for f in "${files[@]}"; do
  mkdir -p "$dest/$(dirname "$f")"
  cp -R "$f" "$dest/$f"
done
rm -f "$dest"/libs/*/Makefile
# Upstream can stop before the last track when the computer is busy.
patch -s -d "$dest" -p1 <"$root/tools/sacd_extract/wait_for_tracks.patch"
# On Windows no disc opened from a folder with an accent in its path, nor one over
# 2 GiB from a network share.
patch -s -d "$dest" -p1 <"$root/tools/sacd_extract/windows.patch"
printf 'sacd-ripper %s %s\n' "$commit" "$repo" >"$dest/PIN"
echo "vendored $commit into $dest"
