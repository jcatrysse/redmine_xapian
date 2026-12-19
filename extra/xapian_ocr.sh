#!/bin/sh

# Redmine Xapian is a Redmine plugin to allow attachments searches by content.
#
# This file is part of Redmine Xapian plugin.
#
# Redmine Xapian plugin is free software: you can redistribute it and/or modify it under the terms of the GNU General
# Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any
# later version.
#
# Redmine Xapian plugin is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY; without even
# the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License for
# more details.
#
# You should have received a copy of the GNU General Public License along with Redmine Xapian plugin. If not, see
# <https://www.gnu.org/licenses/>.

# Prints the text in an image, read with Tesseract and ImageMagick. xapian_indexer.rb -o runs it for each image through
# omindex.
#
# Usage: xapian_ocr.sh [-s all|gated] [-m PIXELS] [-t SECONDS] [-v] IMAGE
#
#   -s all    (default) three passes on every image: the image as it is; a grey copy enlarged 200% with a white border,
#             read as a single column (small screen text, status bars at the image edge; only for images up to
#             4 megapixels, so photos are not enlarged); a grey, de-noised copy (photos).
#   -s gated  the image as it is, and only when Tesseract is sure of a word in it more passes: for images up to
#             4 megapixels the enlarged and the de-noised copy, as all does, for larger ones the de-noised copy reduced
#             to at most PIXELS a side.
#   -m        the largest side of the de-noised copy with gated, default 2560
#   -t        time limit for the image, 0 (default) for none. The passes still running then are stopped, the text of
#             the passes that finished is printed and the exit status is 0.
#   -v        say on stderr when the time limit stopped the reading of an image
#
# The passes after the first read run at the same time (all runs the first read with them), at most three, one per
# pass; their text is printed in the order above. The exit status is that of the last pass.

strategy=all
max_side=2560
limit=0
verbose=
while getopts s:m:t:v opt; do
  case $opt in
    s) strategy=$OPTARG ;;
    m) max_side=$OPTARG ;;
    t) limit=$OPTARG ;;
    v) verbose=1 ;;
    *) exit 2 ;;
  esac
done
shift $((OPTIND - 1))
f=$1
case $strategy in all | gated) ;; *) echo "xapian_ocr.sh: unknown strategy: $strategy" >&2; exit 2 ;; esac
case $max_side in '' | *[!0-9]* | 0) echo "xapian_ocr.sh: invalid size: $max_side" >&2; exit 2 ;; esac
case $limit in '' | *[!0-9]*) echo "xapian_ocr.sh: invalid time limit: $limit" >&2; exit 2 ;; esac
deadline=$(($(date +%s) + limit))

# Runs a command, stopped at the deadline when there is a time limit
run() {
  if [ "$limit" -eq 0 ]; then
    "$@"
    return
  fi
  left=$((deadline - $(date +%s)))
  [ "$left" -gt 0 ] || return 124
  timeout -k 5 "$left" "$@"
}

# Ends with the text read so far once the time limit has been reached
check_time() {
  [ "$limit" -gt 0 ] && [ "$(date +%s)" -ge "$deadline" ] || return 0
  [ -n "$verbose" ] && echo "xapian_ocr.sh: time limit of $limit s reached, $f not read completely" >&2
  exit 0
}

# Looks at the first frame: its size, its bits per sample and whether it has an alpha channel. The grey copies are
# written as 8-bit PGM, which takes a fraction of the time PNG compression takes, with the pixels Tesseract got from
# the PNG copies used before: libpng keeps the high byte of a 16-bit sample. A copy that keeps an alpha channel stays
# PNG, uncompressed, as Tesseract blends a PNG's alpha on white itself.
inspect() {
  # shellcheck disable=SC2046
  set -- $(run identify -ping -format "%w %h %z %q %A" "${f}[0]" 2>/dev/null)
  [ $# -eq 5 ] || set -- 4000001 1 8 8 False
  pixels=$(($1 * $2))
  pgm='-depth 8 pgm:-'
  [ "$3" -gt 8 ] && [ "$4" -eq 16 ] && pgm="-channel All -evaluate and 65280 -evaluate multiply 1.00390625 +channel $pgm"
  case $5 in False | Undefined) denoised_out=$pgm ;; *) denoised_out='-define png:compression-level=0 png:-' ;; esac
  vips=
  [ "$denoised_out" = "$pgm" ] && command -v vips > /dev/null && vips=1
}

# Tesseract with one thread: it gains nothing from more on one page, and next to the other passes its threads only
# wait on each other
ocr() {
  run env OMP_THREAD_LIMIT=1 tesseract "$@" 2>/dev/null
}

small() {
  [ "$pixels" -le 4000000 ]
}

# The white border leaves no transparency
# shellcheck disable=SC2317 # run through start
enlarged() {
  # shellcheck disable=SC2086
  run convert "${f}[0]" -colorspace Gray -resize 200% -bordercolor white -border 10 -alpha off $pgm 2>/dev/null |
    ocr stdin - --psm 4
}

# With an argument, the image is reduced first to at most that many pixels a side. vips (libvips-tools), when it is
# installed, takes the median in a fraction of ImageMagick's time, with the same pixels; not of a copy with an alpha
# channel, which it does not keep.
# shellcheck disable=SC2317 # run through start
denoised() {
  [ -n "$1" ] && set -- -resize "${1}x${1}>"
  # shellcheck disable=SC2086
  if [ -n "$vips" ]; then
    run convert "$f" "$@" -colorspace Gray $pgm 2>/dev/null | run vips rank stdin .pgm 3 3 4 2>/dev/null |
      ocr stdin -
  else
    run convert "$f" "$@" -colorspace Gray -median 3 $denoised_out 2>/dev/null | ocr stdin -
  fi
}

# Starts a pass in the background, its text and its exit status into files numbered after the pass
start() {
  n=$1
  shift
  { "$@" > "$tmp/$n.txt"; echo $? > "$tmp/$n.status"; } &
}

# Prints the text of the passes in their order once they have all ended, and ends with the status of the last
finish() {
  wait
  for n in 1 2 3; do
    [ -f "$tmp/$n.status" ] || continue
    cat "$tmp/$n.txt"
    read -r s < "$tmp/$n.status"
  done
  check_time
  exit "$s"
}

# Counts the words in Tesseract's tsv output that it is sure of: a confidence of 60 or more and at least three
# characters that are not punctuation
confident_words() {
  LC_ALL=C awk -F '\t' '$1 == 5 && $11 >= 60 { w = $12; gsub(/[[:punct:][:space:]]/, "", w); if (length(w) >= 3) n++ }
    END { print n + 0 }' "$1"
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/xapian_ocr.XXXXXX") || exit 1
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' INT TERM

if [ "$strategy" = all ]; then
  inspect
  start 1 ocr "$f" -
  small && start 2 enlarged
  start 3 denoised
  finish
fi

# One read gives the text and the confidence of each word
ocr "$f" "$tmp/text" txt tsv
s=$?
cat "$tmp/text.txt" 2>/dev/null
check_time
[ -f "$tmp/text.tsv" ] && [ "$(confident_words "$tmp/text.tsv")" -gt 0 ] || exit $s
inspect
if small; then
  start 2 enlarged
  start 3 denoised
else
  start 3 denoised "$max_side"
fi
finish
