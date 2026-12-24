#!/usr/bin/env bash
# Runs every encode the app does with our ffmpeg, checks each output with ffprobe,
# and decodes every fixture and output. Fixtures are downloaded once.
# Usage: tools/ffmpeg/smoke.sh <bin-dir>
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
fixtures_dir="$(cd "$here/../.." && pwd)/.cache/fixtures"
ffmpeg=
ffprobe=
tmp=
passed=0
failed=0
made=()

pass() { echo "ok $1"; passed=$((passed + 1)); }
fail() { echo "FAIL $1: $2"; failed=$((failed + 1)); }

last_line() {
  tr '\r' '\n' | grep -v '^\(size=\|frame=\|out_time=\)' | grep -v '^ *$' | tail -n 1
}

find_tool() {
  local f
  for f in "$1/$2" "$1/$2.exe"; do
    if [[ -x "$f" ]]; then echo "$f"; return 0; fi
  done
  echo "no $2 in $1" >&2
  return 1
}

fetch_fixtures() {
  local id ext url sha file
  mkdir -p "$fixtures_dir"
  while read -r id ext url sha; do
    [[ -z "$id" || "$id" == \#* ]] && continue
    file="$fixtures_dir/$id.$ext"
    [[ -f "$file" ]] || curl -sSfL -o "$file" "$url" || rm -f "$file"
    if ! echo "$sha  $file" | sha256sum -c --status -; then
      rm -f "$file"
      fail "fixture $id" "download or SHA-256 mismatch"
    fi
  done < "$here/fixtures.txt"
}

fixture_files() {
  local id ext rest
  while read -r id ext rest; do
    [[ -z "$id" || "$id" == \#* ]] && continue
    echo "$id $fixtures_dir/$id.$ext"
  done < "$here/fixtures.txt"
}

make_inputs() {
  python3 "$here/make_inputs.py" "$1"
}

# Prints nothing when the first audio stream is as expected.
audio_mismatch() {
  local out=$1 want got
  want="codec_name=$2 sample_rate=$3 channels=$4"
  got=$("$ffprobe" -v error -select_streams a:0 \
    -show_entries stream=codec_name,sample_rate,channels -of default=nw=1 "$out" 2>&1 \
    | paste -sd' ' -)
  [[ "$got" == "$want" ]] || echo "got '$got', want '$want'"
}

# check_case NAME FILE CODEC RATE CHANNELS
check_case() {
  local name=$1 file=$2 reason
  made+=("$file")
  reason=$(audio_mismatch "$file" "$3" "$4" "$5")
  if [[ -z "$reason" ]]; then pass "$name"; else fail "$name" "$reason"; fi
}

# encode_case NAME OUT CODEC RATE CHANNELS COMMAND...
encode_case() {
  local name=$1 out=$2 codec=$3 rate=$4 channels=$5 log
  shift 5
  log="$tmp/$name.log"
  if ! "$@" >/dev/null 2>"$log"; then
    fail "$name" "ffmpeg: $(last_line < "$log")"
    return
  fi
  check_case "$name" "$out" "$codec" "$rate" "$channels"
}

# As the Audio Formatter does: af_case NAME SRC OUT CODEC RATE CHANNELS ARGS...
af_case() {
  local name=$1 src=$2 out=$3 codec=$4 rate=$5 channels=$6
  shift 6
  encode_case "$name" "$out" "$codec" "$rate" "$channels" \
    "$ffmpeg" -y -i "$src" -vn -sn -map 0:a "$@" -progress pipe:1 -loglevel info -stats "$out"
}

# As the CUE Splitter does: cue_case NAME SRC OUT CODEC RATE CHANNELS ARGS...
cue_case() {
  local name=$1 src=$2 out=$3 codec=$4 rate=$5 channels=$6
  shift 6
  encode_case "$name" "$out" "$codec" "$rate" "$channels" \
    "$ffmpeg" -ss 0.5 -i "$src" -t 1.0 "$@" \
    -metadata title=T -metadata artist=A -metadata track=1 -y "$out"
}

# ffmpeg drops attached pictures when -ss is given: cover_dropped_case NAME OUT
cover_dropped_case() {
  local name="$1 no video" out=$2 got
  got=$("$ffprobe" -v error -show_entries stream=codec_type -of default=nw=1 "$out" 2>&1 \
    | grep -c '^codec_type=video' || true)
  if [[ "$got" == "0" ]]; then pass "$name"; else fail "$name" "$got video stream(s)"; fi
}

# decode_case NAME FILE
decode_case() {
  local name=$1 file=$2 err rc
  err=$("$ffmpeg" -v error -i "$file" -map 0:a -f null - 2>&1 >/dev/null)
  rc=$?
  if (( rc != 0 )); then
    fail "decode $name" "exit $rc: $(printf '%s\n' "$err" | last_line)"
  elif [[ -n "$err" ]]; then
    fail "decode $name" "stderr: $(printf '%s\n' "$err" | last_line)"
  else
    pass "decode $name"
  fi
}

encode_cases() {
  local tone=$tmp/tone.wav hires=$tmp/hires.wav aiff=$tmp/src.aiff
  local ape=$fixtures_dir/ape-24bit-stereo.ape
  local mp3_cover=$fixtures_dir/mp3-cover.mp3
  local flac_cover=$tmp/flac-cover.flac

  af_case af-mp3-vbr  "$tone" "$tmp/af-mp3-vbr.mp3" mp3 44100 2 -c:a libmp3lame -q:a 0
  af_case af-mp3-320  "$tone" "$tmp/af-mp3-320.mp3" mp3 44100 2 -c:a libmp3lame -b:a 320k
  af_case af-aac      "$tone" "$tmp/af-aac.aac" aac 44100 2 -c:a aac -b:a 256k
  af_case af-m4a-alac "$hires" "$tmp/af-m4a-alac.m4a" alac 96000 2 -c:a alac -sample_fmt s32p
  af_case af-m4a-aac  "$tone" "$tmp/af-m4a-aac.m4a" aac 44100 2 -c:a aac -b:a 256k
  af_case af-flac-16  "$tone" "$tmp/af-flac-16.flac" flac 44100 2 \
    -c:a flac -compression_level 5 -sample_fmt s16
  af_case af-flac-24  "$hires" "$tmp/af-flac-24.flac" flac 96000 2 \
    -c:a flac -compression_level 5 -sample_fmt s32
  af_case af-flac-44k "$hires" "$tmp/af-flac-44k.flac" flac 44100 2 \
    -c:a flac -compression_level 5 -sample_fmt s16 -ar 44100
  af_case af-wav-16   "$tone" "$tmp/af-wav-16.wav" pcm_s16le 44100 2 -c:a pcm_s16le
  af_case af-wav-24   "$hires" "$tmp/af-wav-24.wav" pcm_s24le 96000 2 -c:a pcm_s24le
  af_case af-wav-32   "$hires" "$tmp/af-wav-32.wav" pcm_s32le 96000 2 -c:a pcm_s32le
  af_case af-wav-mono "$tone" "$tmp/af-wav-mono.wav" pcm_s16le 44100 1 -c:a pcm_s16le -ac 1
  af_case af-wv       "$tone" "$tmp/af-wv.wv" wavpack 44100 2 \
    -c:a wavpack -sample_fmt s16p -compression_level 8

  # The FATE suite has no AIFF sample.
  encode_case cue-aiff-source "$aiff" pcm_s16le 44100 2 \
    "$ffmpeg" -v error -y -i "$tone" -c:a pcm_s16le -f aiff "$aiff"

  cue_case cue-flac       "$tone" "$tmp/cue-flac.flac" flac 44100 2 -c:a flac -compression_level 8
  cue_case cue-wav        "$tone" "$tmp/cue-wav.wav" pcm_s16le 44100 2 -c:a pcm_s16le
  cue_case cue-m4a        "$tone" "$tmp/cue-m4a.m4a" alac 44100 2 -c:a alac
  cue_case cue-wv         "$tone" "$tmp/cue-wv.wv" wavpack 44100 2 -c:a wavpack -compression_level 1
  cue_case cue-mp3        "$tone" "$tmp/cue-mp3.mp3" mp3 44100 2 -c:a libmp3lame -b:a 320k
  cue_case cue-aac        "$tone" "$tmp/cue-aac.aac" aac 44100 2 -c:a aac -b:a 256k
  cue_case cue-aiff-copy  "$aiff" "$tmp/cue-copy.aiff" pcm_s16le 44100 2 -c:a copy
  cue_case cue-ape-flac   "$ape" "$tmp/cue-ape.flac" flac 44100 2 -c:a flac -compression_level 0

  # The FATE suite has no FLAC with cover art that decodes cleanly.
  encode_case flac-cover-source "$flac_cover" flac 44100 2 \
    "$ffmpeg" -v error -y -i "$tone" -i "$mp3_cover" -map 0:a -map 1:v \
    -c:a flac -c:v copy -disposition:v attached_pic "$flac_cover"

  cue_case cue-flac-cover "$flac_cover" "$tmp/cue-cover.flac" flac 44100 2 \
    -c:a flac -compression_level 8
  cover_dropped_case cue-flac-cover "$tmp/cue-cover.flac"
  cue_case cue-mp3-cover  "$mp3_cover" "$tmp/cue-cover.mp3" mp3 44100 2 \
    -c:a libmp3lame -b:a 320k
  cover_dropped_case cue-mp3-cover "$tmp/cue-cover.mp3"

  check_case dsd-dsf "$tmp/dsd.dsf" dsd_lsbf_planar 352800 2
  check_case dsd-dff "$tmp/dsd.dff" dsd_msbf 352800 2
}

main() {
  local bin=${1:?usage: smoke.sh <bin-dir>} id file out

  ffmpeg=$(find_tool "$bin" ffmpeg) || exit 2
  ffprobe=$(find_tool "$bin" ffprobe) || exit 2
  tmp=$(mktemp -d) || exit 2
  trap 'rm -rf "$tmp"' EXIT

  fetch_fixtures
  make_inputs "$tmp" || fail "inputs" "python3 could not write the test inputs"
  encode_cases

  while read -r id file; do
    # tests/video.zig converts these.
    [[ "$id" == video-* ]] || decode_case "$id" "$file"
  done < <(fixture_files)
  for out in "${made[@]}"; do
    decode_case "$(basename "$out")" "$out"
  done

  echo "$passed passed, $failed failed"
  if (( failed > 0 )); then exit 1; fi
}

main "$@"
