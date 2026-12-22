#!/usr/bin/env bash
# Checks that our sacd_extract gives the same output, files and exit status as an
# upstream 0.3.9.3 release binary, wall clock aside.
# Usage: tools/sacd_extract/compare_upstream.sh <reference-bin> <our-bin> <iso>...

set -u

usage_fail() {
  echo "usage: $0 <reference-bin> <our-bin> <iso>..." >&2
  exit 2
}

absolute() {
  (cd "$(dirname "$1")" && printf '%s/%s\n' "$(pwd)" "$(basename "$1")")
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d' ' -f1
  else
    shasum -a 256 "$1" | cut -d' ' -f1
  fi
}

snapshot() {
  local f
  (
    cd "$1" || exit 1
    find . -type f | while IFS= read -r f; do
      printf '%s %s\n' "${f#./}" "$(sha256_of "$f")"
    done | LC_ALL=C sort
  )
}

# The app's argument lists, plus DFF.
CASES=(
  "-P -i ISO"
  "-2 -s -c -i ISO -y OUT"
  "-m -s -c -i ISO -y OUT"
  "-2 -p -c -i ISO -y OUT"
  "-m -p -c -i ISO -y OUT"
)

# Filled in word by word, so paths with spaces stay one argument.
case_argv() { # <index> <iso> <out>
  local word
  ARGV=()
  for word in ${CASES[$1]}; do
    case "$word" in
      ISO) ARGV+=("$2") ;;
      OUT) ARGV+=("$3") ;;
      *) ARGV+=("$word") ;;
    esac
  done
}

# Leaves <name>.log, .exit, .out/ and .sum in CASE_DIR.
run_one() { # <binary> <name>
  local bin=$1 name=$2
  (
    cd "$WORK" || exit 1
    mkdir out
    # A pipe, as the reference calls freopen(stdout) on exit.
    "$bin" "${ARGV[@]}" 2>&1 | cat > "$CASE_DIR/$name.log"
    echo "${PIPESTATUS[0]}" > "$CASE_DIR/$name.exit"
  )
  mkdir "$CASE_DIR/$name.out"
  find "$WORK" -mindepth 1 -maxdepth 1 -exec mv {} "$CASE_DIR/$name.out/" \;
  snapshot "$CASE_DIR/$name.out" > "$CASE_DIR/$name.sum"
}

mask_clock() {
  sed -E 's/^( Started at: | Ended at: ).*/\1<time>/; s/^( \[elapsed: ).*/\1<time>/'
}

# Prints nothing when the runs match.
compare_runs() {
  local ref_exit ours_exit
  ref_exit=$(cat "$CASE_DIR/ref.exit")
  ours_exit=$(cat "$CASE_DIR/ours.exit")
  if [ "$ref_exit" != "$ours_exit" ]; then
    echo "  exit codes differ: reference=$ref_exit ours=$ours_exit"
  fi
  if ! diff <(mask_clock < "$CASE_DIR/ref.log") <(mask_clock < "$CASE_DIR/ours.log") > "$CASE_DIR/log.diff"; then
    echo "  log differs (diff reference ours, first 20 lines):"
    head -n 20 "$CASE_DIR/log.diff" | sed 's/^/    /'
  fi
  if ! cmp -s "$CASE_DIR/ref.sum" "$CASE_DIR/ours.sum"; then
    echo "  files differ (diff reference ours, first 20 lines):"
    diff "$CASE_DIR/ref.sum" "$CASE_DIR/ours.sum" | head -n 20 | sed 's/^/    /'
  fi
}

run_case() { # <iso> <index>
  local iso=$1 n=$2 details status
  CASE_DIR=$(mktemp -d "$TMP/case.XXXXXX")
  WORK=$CASE_DIR/work
  mkdir "$WORK"

  case_argv "$n" "$iso" "$WORK/out"
  run_one "$REF" ref
  run_one "$OURS" ours

  details=$(compare_runs)
  if [ -z "$details" ]; then
    status=PASS
  else
    status=FAIL
  fi
  # Shows a case that made nothing on both sides.
  printf '%s  %s  %s  (%d files)\n' "$status" "$(basename "$iso")" "${CASES[$n]}" \
    "$(wc -l < "$CASE_DIR/ours.sum")"
  if [ -n "$details" ]; then
    printf '%s\n' "$details"
    return 1
  fi
}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/sacd-compare.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT

[ $# -ge 3 ] || usage_fail
[ -x "$1" ] || { echo "not executable: $1" >&2; exit 2; }
[ -x "$2" ] || { echo "not executable: $2" >&2; exit 2; }
REF=$(absolute "$1")
OURS=$(absolute "$2")
shift 2
ISOS=()
for iso in "$@"; do
  [ -f "$iso" ] || { echo "no such ISO: $iso" >&2; exit 2; }
  ISOS+=("$(absolute "$iso")")
done

total=0
passed=0
for iso in "${ISOS[@]}"; do
  n=0
  while [ "$n" -lt "${#CASES[@]}" ]; do
    total=$((total + 1))
    if run_case "$iso" "$n"; then
      passed=$((passed + 1))
    fi
    n=$((n + 1))
  done
done

echo "$passed of $total cases pass"
[ "$passed" -eq "$total" ]
