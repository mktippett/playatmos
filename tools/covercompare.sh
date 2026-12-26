#!/bin/bash
# Compares the covers found in folders (files without embedded art) with those of an earlier commit.
#   tools/covercompare.sh <commit> <folder>...
# One media file per folder is looked up with the committed and with the present code. Prints covers
# that changed or were lost, then the new ones. Read-only.
set -uo pipefail
[ $# -ge 2 ] || { sed -n '2,5p' "$0"; exit 2; }
rev=$1; shift
root="$(cd "$(dirname "$0")/.." && pwd)"
work="$root/build/covercompare"; rm -rf "$work"; mkdir -p "$work/old"
git -C "$root" archive "$rev" src | tar -x -C "$work/old" || exit 1
cat >"$work/main.m" <<'EOF'
#import "FileInfo.h"
@interface FileTags (Test)
- (void)readFolderCover:(NSString *)path;
@end
int main(int argc, char **argv) {
    char *line = NULL; size_t cap = 0; ssize_t n;
    while ((n = getline(&line, &cap, stdin)) > 0) @autoreleasepool {
        if (line[n - 1] == '\n') line[n - 1] = 0;
        FileTags *t = [FileTags alloc];   // only the folder lookup, so nothing is opened
        [t readFolderCover:@(line)];
        printf("%s\t%s\n", line, t.coverFile.UTF8String ?: "-");
    }
    return 0;
}
EOF
build() {   # <source folder> <output>
    local BREW FF CF
    eval "$(grep -E '^(BREW|FF|CF)=' "$root/build.sh")"
    local src=()
    for f in "$1"/*.m; do [ "${f##*/}" = main.m ] || src+=("$f"); done
    clang "${CF[@]}" -I"$1" "$work/main.m" "${src[@]}" "${FF[@]}" -framework Cocoa -framework AVFoundation -framework CoreMedia \
        -framework CoreVideo -framework VideoToolbox -framework AudioToolbox -framework CoreAudio -framework ImageIO -o "$2"
}
build "$work/old/src" "$work/before" & build "$root/src" "$work/after" & wait
[ -x "$work/before" ] && [ -x "$work/after" ] || { echo "build failed"; exit 1; }
# The first media file of each folder.
find "$@" -type f \( -iname '*.flac' -o -iname '*.wav' -o -iname '*.wv' -o -iname '*.dsf' -o -iname '*.m4a' -o -iname '*.mka' \
    -o -iname '*.mkv' -o -iname '*.mp4' -o -iname '*.m4v' -o -iname '*.avi' -o -iname '*.m2ts' \) ! -name '.*' 2>/dev/null |
    LC_ALL=C sort | LC_ALL=C awk '{ d = $0; sub(/\/[^\/]*$/, "", d); if (d != last) print; last = d }' >"$work/files"
for b in before after; do "$work/$b" <"$work/files" >"$work/$b.txt" 2>/dev/null & done; wait
LC_ALL=C paste "$work/before.txt" "$work/after.txt" | LC_ALL=C awk -F'\t' '
    { if ($2 != "-") a++; if ($4 != "-") b++; d = $1; sub(/\/[^\/]*$/, "", d) }
    $2 != "-" && $2 != $4 { print "CHANGED  " d ": " $2 " -> " $4; bad++ }
    $2 == "-" && $4 != "-" { new[++n] = "new      " d ": " $4 }
    END { for (i = 1; i <= n; i++) print new[i]
          print NR " folders; with a cover: " a + 0 " -> " b + 0 "; changed or lost: " bad + 0; exit bad > 0 }'
