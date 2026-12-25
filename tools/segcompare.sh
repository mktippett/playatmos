#!/bin/bash
# Checks that a code change left the served segments unchanged, byte for byte.
#   tools/segcompare.sh save  <file or album folder>...   before the change: record checksums
#   tools/segcompare.sh check <file or album folder>...   after it: compare with the record
# Covers the playlist, the init segment, every segment, and three segments
# requested cold (first request after opening, as after a jump).
# Offline and silent. Checksums go to build/segcompare/. ATMOSTEST=<path> uses another build.
# Two files at a time (JOBS=<n> changes that), each in four parts.
# Not for converted video (VC-1, XviD, MPEG-2: the hardware encoder's output may vary; use PSNR).
# TrueHD Atmos is compared with the Dolby Reference Player off (its timing varies), so
# this covers the bed only.
set -uo pipefail
mode=${1:-}; shift || true
case "$mode" in save|check) ;; *) sed -n '2,12p' "$0"; exit 2 ;; esac
[ $# -gt 0 ] || { echo "no files given"; exit 2; }
root="$(cd "$(dirname "$0")/.." && pwd)"
bin=${ATMOSTEST:-$root/build/atmostest}
store="$root/build/segcompare"; mkdir -p "$store"
if [ $# -gt 1 ]; then   # one process per file; each prints its result in one go
    printf '%s\0' "$@" | xargs -0 -n 1 -P "${JOBS:-2}" "$root/tools/segcompare.sh" "$mode"
    exit $(( $? != 0 ))
fi
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT
export PLAYATMOS_DRP=0

# sums <file>: one "<checksum> <name>" line per item served. The segments are dumped in four
# ranges at once, each by its own process, plus three single ones.
sums() {
    local n k i pids="" ok=0
    "$bin" dump "$1" "$tmp/one" 0 1 >"$tmp/log" 2>&1 || return 1
    n=$(sed -n 's/.* segments \([0-9]*\) .*/\1/p' "$tmp/log" | head -1)
    [ "${n:-0}" -gt 0 ] || return 1
    for i in 0 1 2 3; do
        "$bin" dump "$1" "$tmp/r$i" $((n * i / 4)) $((n * (i + 1) / 4 - n * i / 4)) >"$tmp/log$i" 2>&1 &
        pids="$pids $!"
    done
    for i in $pids; do wait "$i" || ok=1; done
    [ $ok = 0 ] || return 1
    # Every playlist line and every segment must be there.
    (cd "$tmp" && shasum -a 256 one/init.mp4 && cat r[0-3]/index.m3u8 | shasum -a 256 | sed 's/-$/index.m3u8/' &&
        for i in 0 1 2 3; do (cd r$i && ls | grep '^seg' | sort -V | xargs shasum -a 256); done) || return 1
    for k in $((n / 3)) $((n / 2)) $((n - 1)); do
        "$bin" dump "$1" "$tmp/cold" $k 1 >"$tmp/log" 2>&1 || return 1
        (cd "$tmp/cold" && shasum -a 256 seg$k.m4s | sed 's/$/ (cold)/') || return 1
    done
}

f="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
rec="$store/$(basename "$f" | tr -c 'A-Za-z0-9.\n' '_')-$(printf %s "$f" | cksum | cut -d' ' -f1).txt"
if [ "$mode" = check ] && [ ! -f "$rec" ]; then echo "NO RECORD  $f"; exit 1; fi
if ! sums "$f" >"$tmp/new"; then echo "FAILED     $f: $(tail -1 "$tmp/log")"; exit 1; fi
if [ "$mode" = save ]; then cp "$tmp/new" "$rec"; echo "saved      $f ($(grep -c . "$rec") items)"; exit 0; fi
if cmp -s "$rec" "$tmp/new"; then echo "same       $f ($(grep -c . "$rec") items)"; exit 0; fi
items=$(diff "$rec" "$tmp/new" | sed -n 's/^[<>] [0-9a-f]*  //p' | sort -uV)
printf 'DIFFERENT  %s: %s items, first ones: %s\n' "$f" "$(echo "$items" | grep -c .)" "$(echo "$items" | head -8 | tr '\n' ' ')"
exit 1
