#!/bin/bash
# Makes reads fail, as on a network share in trouble, and checks that PlayAtmos recovers:
#   tools/ioerrtest.sh <file>...
# For each file: errors while a segment is read (DRP off) and, for TrueHD Atmos with the Dolby
# Reference Player installed, errors in the stream fed to it.  Offline and silent.
# Four processes at a time (JOBS=<n>).  SAN=1 builds with the address and UB sanitizers.
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"; out="$root/build/ioerrtest${SAN:+-san}"; prog="$out/ioerrtest"
if [ "${1:-}" = --one ]; then   # <mode> <file>
    [ "$2" = seg ] && export PLAYATMOS_DRP=0
    res=$("$prog" "$2" "$3" 2>"$out/log.$$"); rc=$?
    echo "== $2: $(basename "$3")"; echo "$res"
    if [ $rc -gt 2 ] || grep -qE 'ERROR: AddressSanitizer|runtime error:' "$out/log.$$"; then echo "  BAD  exit $rc, see $out/log.$$"; exit 1; fi
    rm -f "$out/log.$$"; exit $((rc != 0))
fi
# The feeder cases run side by side; each makes its own clean run first.
[ $# -gt 0 ] || { sed -n '2,7p' "$0"; exit 2; }
mkdir -p "$out"; cd "$root"
eval "$(grep -E '^(BREW|FF|CF|SRC)=' build.sh)"
[ -n "${SAN:-}" ] && CF+=(-g -fsanitize=address,undefined)
clang -O2 -DINJECT -dynamiclib tools/ioerrtest.m -install_name "$out/libinject.dylib" -o "$out/libinject.dylib" &&
clang "${CF[@]}" -Isrc tools/ioerrtest.m "${SRC[@]}" "$out/libinject.dylib" "${FF[@]}" -framework Cocoa -o "$prog" || exit 1
cd - >/dev/null
for f in "$@"; do for m in seg drp1 drp3 drp20; do   # drpN: N failed reads in a row
     printf '%s\0%s\0' "$m" "$f"; done; done |
    xargs -0 -n 2 -P "${JOBS:-4}" "$root/tools/ioerrtest.sh" --one && echo "all ok"
