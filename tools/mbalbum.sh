#!/bin/bash
# mbalbum.sh — draft an atmos2wav album.txt (and Cover.jpg) from a MusicBrainz release.
#
#   tools/mbalbum.sh [-f] <release id or URL> <dir> [file.mkv]
#
# Writes <dir>/album.txt for `atmos2wav.sh -m`: ARTIST, ALBUM, YEAR (the release's date),
# MUSICBRAINZ_ALBUMID and one "NN Title" line per track (all discs numbered in one sequence,
# typographic quotes straightened), and <dir>/Cover.jpg (the Cover Art Archive's front image)
# if the release has one and <dir> has no Cover.jpg yet.  The file is a draft: check the year,
# spelling and capitalization (MusicBrainz often lacks the Blu-ray itself; a CD or digital
# release of the same album gives the titles, not necessarily the disc's year).
#
# With file.mkv it prints each track's MusicBrainz length next to the MKV chapter's and flags
# differences over 2 s or a different count: a wrong release, or chapters that aren't tracks.
#
#   -f   overwrite an existing album.txt
#
# Needs curl and jq.  Contacts musicbrainz.org and coverartarchive.org only, no account.
set -euo pipefail

die() { echo "mbalbum: $*" >&2; exit 1; }

usage="usage: $0 [-f] <release id or URL> <dir> [file.mkv]"
force=""
while getopts "f" opt; do
    case $opt in
        f) force=1 ;;
        *) die "$usage" ;;
    esac
done
shift $((OPTIND - 1))
[ $# -eq 2 ] || [ $# -eq 3 ] || die "$usage"
id=$(printf %s "$1" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1 || true)
[ -n "$id" ] || die "no MusicBrainz release id in: $1"
dir=$2; mkv=${3:-}
[ -z "$mkv" ] || [ -f "$mkv" ] || die "no such file: $mkv"
command -v curl >/dev/null && command -v jq >/dev/null || die "curl/jq not found"
out="$dir/album.txt"
if [ -e "$out" ] && [ -z "$force" ]; then die "$out exists (-f overwrites it)"; fi

ua="playatmos-mbalbum/1.0"
json=$(curl -fsS --retry 3 --retry-delay 2 -A "$ua" "https://musicbrainz.org/ws/2/release/$id?inc=recordings+artist-credits+release-groups+labels&fmt=json") ||
    die "MusicBrainz lookup failed for release $id"

mkdir -p "$dir"
jq -r --arg q "'" '
    def straight: gsub("[\u2018\u2019]"; $q) | gsub("[\u201c\u201d]"; "\"");
    def two: tostring | if length < 2 then "0" + . else . end;
    "# Draft from MusicBrainz release \(.id): check before use",
    "# \(.title) | \(.date // "no date") \(.country // "") | " +
      ([.media[] | "\(.format // "?") \(."track-count")"] | join(" + ")) + " | " +
      ([."label-info"[]? | .label.name? // empty] | join(", ")) +
      " | first released \(."release-group"."first-release-date" // "?")",
    "ARTIST=" + ([."artist-credit"[] | .name + (.joinphrase // "")] | join("") | straight),
    "ALBUM=" + (.title | straight),
    "YEAR=" + ((.date // "")[0:4]),
    "MUSICBRAINZ_ALBUMID=\(.id)",
    ([.media[].tracks[]] | to_entries[] | "\(.key + 1 | two) \(.value.title | straight)")
' <<<"$json" >"$out.part"
mv "$out.part" "$out"
echo "mbalbum: wrote $out"

# --- cover ------------------------------------------------------------------------------------
cover="$dir/Cover.jpg"
if [ -e "$cover" ]; then
    echo "mbalbum: keeping existing $cover"
elif [ "$(jq -r '."cover-art-archive".front' <<<"$json")" = true ]; then
    if curl -fsSL --retry 3 --retry-delay 2 -A "$ua" -o "$cover.part" "https://coverartarchive.org/release/$id/front"; then
        mv "$cover.part" "$cover"
        size=$(sips -g pixelWidth -g pixelHeight "$cover" 2>/dev/null | awk '/pixel/ { printf "%s%s", s, $2; s = "x" }' || true)
        echo "mbalbum: wrote $cover${size:+ ($size)}"
    else
        rm -f "$cover.part"; echo "mbalbum: warning: cover download failed" >&2
    fi
else
    echo "mbalbum: release has no front cover in the Cover Art Archive" >&2
fi

# --- compare with the MKV's chapters ---------------------------------------------------------
if [ -n "$mkv" ]; then
    command -v ffprobe >/dev/null || die "ffprobe not found"
    mb=$(jq -r --arg q "'" '[.media[].tracks[]] | .[] |
             ((.length // 0) / 1000 | tostring) + " " + (.title | gsub("[\u2018\u2019]"; $q))' <<<"$json")
    ch=$(ffprobe -v error -show_entries chapter=start_time,end_time -of csv=p=0 "$mkv" |
         awk -F, '{ printf "%.1f ", $2 - $1 }')
    awk -v chapters="$ch" '
        BEGIN { nc = split(chapters, c, " "); bad = 0
                printf "%3s  %8s  %8s  %s\n", "#", "MB (s)", "MKV (s)", "title" }
        { n++; t = $1; sub(/^[^ ]* /, ""); d = (n <= nc) ? c[n] - t : 0
          flag = (t == 0) ? "  <- no length" : (n > nc || d > 2 || d < -2) ? "  <- differs" : ""
          if (flag != "") bad++
          printf "%3d  %8.1f  %8s  %s%s\n", n, t, (n <= nc ? c[n] : "-"), $0, flag }
        END { for (i = n + 1; i <= nc; i++) { printf "%3d  %8s  %8.1f  (extra chapter)\n", i, "-", c[i]; bad++ }
              printf "mbalbum: %d tracks, %d chapters, %d to check\n", n, nc, bad }
    ' <<<"$mb"
fi
