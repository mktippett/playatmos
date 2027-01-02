#!/bin/bash
# mbalbum.sh — draft an atmos2wav album.txt (and Cover.jpg) from a MusicBrainz release.
#
#   tools/mbalbum.sh [-f] [-d disc] [-t A-B] [-o release] <release id or URL> <dir> [file.mkv]
#
# Writes <dir>/album.txt for `atmos2wav.sh -m`: ARTIST, ALBUM, YEAR (the album's first release),
# LABEL and CATALOGNUMBER (of this release, if MusicBrainz has them; a barcode only if there is no
# other number; of several labels, pick one), MUSICBRAINZ_ALBUMID, DISCOGS_RELEASE_ID if MusicBrainz
# links one, COMMENT (the source disc, with MusicBrainz's note on the edition) and
# GENRE, for classical music the composers (COMPOSER, or COMPOSER.NN-NN for each stretch of tracks), and
# one "NN Title" line per track (typographic quotes straightened), and <dir>/Cover.jpg (the Cover
# Art Archive's front image) if there is one and <dir> has no Cover.jpg yet.  The file is a draft:
# check the comment, spelling and capitalization (MusicBrainz often lacks the Blu-ray itself; a CD
# or digital release of the same album gives the titles, but not the source disc).
#
# GENRE is Classical if MusicBrainz has that genre or credits the tracks to their composers, as it does
# for classical releases; otherwise it is left empty, with
# the composers it knows as comments.  atmos2wav.sh refuses an empty GENRE, and Classical
# with a track that has no composer.  Tracks without one in MusicBrainz are listed in a comment.
# ARTIST is the performers only: of a "composers; performers" credit, usual for classical releases,
# the first part is left out.  Without the semicolon the credit is kept, and for classical music a
# message says so if it names a composer.
# Several artists are separated by ";", the only separator that PlayAtmos never takes for part of a name.
# A credit such as "Prince and The Revolution" stays as it is; " & " between two is replaced for classical music only.
#
# Tracks: all discs in one sequence.  If some are marked as Atmos mixes, only those are taken and
# the mark is removed from their titles.
#
# With file.mkv it prints each track's MusicBrainz length next to the MKV chapter's and flags
# differences over 2 s or a different count: a wrong release, or chapters that aren't tracks.
# Surplus chapters under 15 s at the start or end get the title "-", which atmos2wav leaves out;
# the tracks' lengths decide which end they are taken from.
#
#   -f   overwrite an existing album.txt
#   -d   take only this disc of the release (box sets)
#   -t   take only tracks A to B, counted over the discs taken (e.g. 1-12; replaces the Atmos choice)
#   -o   original release (id or URL): album title, year and cover come from it, for box sets and
#        reissues; the tracks, ids and comment still from the first release
#
# Needs curl and jq.  Contacts musicbrainz.org and coverartarchive.org only, no account.
set -euo pipefail

die() { echo "mbalbum: $*" >&2; exit 1; }

usage="usage: $0 [-f] [-d disc] [-t A-B] [-o release] <release id or URL> <dir> [file.mkv]"
force=""; disc=0; from=0; to=0; orig=""
while getopts "fd:t:o:" opt; do
    case $opt in
        f) force=1 ;;
        d) [[ $OPTARG =~ ^[1-9][0-9]*$ ]] || die "-d needs a disc number: $OPTARG"; disc=$OPTARG ;;
        t) [[ $OPTARG =~ ^([1-9][0-9]*)-([1-9][0-9]*)$ ]] || die "-t needs a range such as 1-12: $OPTARG"
           from=${BASH_REMATCH[1]}; to=${BASH_REMATCH[2]} ;;
        o) orig=$OPTARG ;;
        *) die "$usage" ;;
    esac
done
shift $((OPTIND - 1))
[ $# -eq 2 ] || [ $# -eq 3 ] || die "$usage"
mbid() { printf %s "$1" | grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' | head -1 || true; }
id=$(mbid "$1")
[ -n "$id" ] || die "no MusicBrainz release id in: $1"
oid=$id
if [ -n "$orig" ]; then oid=$(mbid "$orig"); [ -n "$oid" ] || die "no MusicBrainz release id in: $orig"; fi
dir=$2; mkv=${3:-}
[ -z "$mkv" ] || [ -f "$mkv" ] || die "no such file: $mkv"
command -v curl >/dev/null && command -v jq >/dev/null || die "curl/jq not found"
out="$dir/album.txt"
if [ -e "$out" ] && [ -z "$force" ]; then die "$out exists (-f overwrites it)"; fi

ua="playatmos-mbalbum/1.0"
lookup() {      # MusicBrainz answers 503 when busy, often several times in a row
    local i
    for i in 1 2 3 4 5 6 7 8; do
        curl -fsS -m 20 -A "$ua" "https://musicbrainz.org/ws/2/release/$1?inc=recordings+artist-credits+release-groups+labels+url-rels+genres+tags+recording-level-rels+work-rels+work-level-rels+artist-rels&fmt=json" 2>/dev/null && return 0
        sleep 3
    done
    return 1
}
json=$(lookup "$id") || die "MusicBrainz lookup failed for release $id"
ojson=$json
if [ "$oid" != "$id" ]; then sleep 1; ojson=$(lookup "$oid") || die "MusicBrainz lookup failed for release $oid"; fi

# The tracks taken, as [{title, length}].
tracks=$(jq -c --argjson disc $disc --argjson from "$from" --argjson to "$to" '
    def atmos: ((.title // "") + " " + (.recording.disambiguation // "")) | test("\\batmos\\b"; "i");
    [.media[] | select($disc == 0 or .position == $disc) | .tracks[]?] |
    if $from > 0 then .[$from - 1:$to] elif any(.[]; atmos) then map(select(atmos)) else . end |
    map({title: (.title | gsub(" *[(\\[][^()\\[\\]]*\\batmos\\b[^()\\[\\]]*[)\\]]$"; ""; "i")), length: (.length // 0),
         credit: [."artist-credit"[]? | {id: .artist.id, name}],
         composers: ([.recording.relations[]?.work?.relations[]?, .recording.relations[]? | select(.type == "composer" and .artist) |
                      {id: .artist.id, name: .artist.name, sort: .artist."sort-name"}] | unique_by(.id))})' <<<"$json")
n=$(jq length <<<"$tracks")
[ "$n" -gt 0 ] || die "no tracks taken from release $id"
isatmos=$(jq -r --argjson disc $disc '[.media[] | select($disc == 0 or .position == $disc) | .tracks[]? |
          (.title + " " + (.recording.disambiguation // "")) | test("\\batmos\\b"; "i")] | any' <<<"$json")

# Surplus short chapters at the ends: how many to leave out before and after the tracks.
lead=0; tail=0; ch=""
if [ -n "$mkv" ]; then
    command -v ffprobe >/dev/null || die "ffprobe not found"
    ch=$(ffprobe -v error -show_entries chapter=start_time,end_time -of csv=p=0 "$mkv" |
         awk -F, '{ printf "%.1f ", $2 - $1 }')
    # Of the possible splits, the one whose chapters fit the tracks' lengths best (each counted up to
    # 30 s, so that one odd track doesn't decide); if equal, the one with most at the start.
    len=$(jq -r 'map(.length / 1000 | tostring) | join(" ")' <<<"$tracks")
    read -r lead tail <<<"$(awk -v ch="$ch" -v len="$len" -v n="$n" 'BEGIN {
        k = split(ch, c, " "); split(len, t, " "); best = -1; lead = tail = 0
        for (a = k - n; a >= 0; a--) {
            ok = 1; off = 0
            for (i = 1; i <= k; i++) {
                if (i <= a || i > a + n) { if (c[i] >= 15) ok = 0; continue }
                if (t[i - a] > 0) { d = c[i] - t[i - a]; if (d < 0) d = -d; off += d > 30 ? 30 : d }
            }
            if (ok && (best < 0 || off < best)) { best = off; lead = a; tail = k - n - a }
        }
        print lead, tail }')"
fi

# Classical?  Then each track's composers, named as the release credits them if it does.
genre=$(jq -r --argjson tracks "$tracks" '
    ([.genres[]?, .tags[]?, (."release-group" | .genres[]?, .tags[]?)] | any(.[]; .name | test("^(classical|opera|baroque|chamber music|choral|symphony)$|classical$"; "i"))) as $g |
    ($tracks | map(select(.composers | length > 0)) | length > 0 and all(.[]; (.credit | map(.id)) as $c | any(.composers[]; .id | IN($c[])))
             and ([.[].composers[].id] | unique | length > 1 or ($tracks | any(.[]; .title | test(": |[Oo]p\\. ")))) ) as $credited |
    if $g or $credited then "Classical" else "" end' <<<"$json")
composers=""
if [ -n "$genre" ] || [ "$(jq 'any(.[]; .composers | length > 0)' <<<"$tracks")" = true ]; then
    composers=$(jq -r --argjson lead "$lead" '
        def two: tostring | if length < 2 then "0" + . else . end;
        def tidy: gsub("[\u2018\u2019]"; "\u0027") | gsub("\u2010"; "-");
        (map(.credit[] | {(.id): .name}) | add // {}) as $credits |
        def who: if .name == "[traditional]" then "Traditional" elif .name == "[anonymous]" then "Anonymous"
                 elif $credits[.id] then $credits[.id]
                 elif .name | test("[\u0370-\u1dff\u2e80-\uffff]") then .sort | split(", ") | reverse | join(" ")
                 else .name end | tidy;
        map(.composers | map(who) | join("; ")) as $c | ($c | length) as $n |
        if all($c[]; . == $c[0]) and $c[0] != "" and ($c[0] | contains(";") | not) then "COMPOSER=\($c[0])" else
            (range($n) | select($c[.] != "" and (. == 0 or $c[. - 1] != $c[.])) | . as $a |
             ([range($a; $n) | select($c[.] != $c[$a])][0] // $n) as $b |
             "COMPOSER.\($a + 1 + $lead | two)\(if $b - $a > 1 then "-\($b + $lead | two)" else "" end)=\($c[$a])"),
            ([range($n) | select($c[.] == "") | . + 1 + $lead | two] | if length > 0 then "# No composer in MusicBrainz, add COMPOSER.NN=... for: " + join(" ") else empty end)
        end' <<<"$tracks")
    # Genre unknown: only offered, as comments.
    [ -n "$genre" ] || composers=$(printf '# If classical:\n%s\n' "$composers" | sed 's/^COMPOSER/# &/')
fi

# The performers.  Classical releases are credited as "composers; performers": the composers are left
# out, since they have a tag of their own.  One who also performs is named again after the semicolon.
artist=$(jq -r --arg genre "$genre" '
    ([.media[].tracks[]?.recording.relations[]? | (.work?.relations[]?, .) | select(.type == "composer" and .artist) | .artist.id] | unique) as $composers |
    ."artist-credit" as $c |
    ([$c | to_entries[] | select(.value.joinphrase // "" | contains(";")) | .key][0]) as $semi |
    (if $semi != null and $semi + 1 < ($c | length) and all($c[:$semi + 1][]; .artist.id | IN($composers[]))
     then $c[$semi + 1:] else $c end) as $kept |
    def between: (.joinphrase // "") | gsub("^\\s+|\\s+$"; "") | ascii_downcase;
    any($kept[:-1][]; between | test("^[,;/]")) as $list |
    ([$kept[:-1][] | .name + (if ($list and (between | test("^([,;/&+]|,? ?and|, ?&)$"))) or ($genre != "" and between == "&") then "; " else .joinphrase // "" end)]
     + [$kept[-1:][] | .name + (.joinphrase // "")] | join("")),
    ($genre != "" and ($kept | length) == ($c | length) and any($c[]; .artist.id | IN($composers[])))' <<<"$json")
mixed=${artist##*$'\n'}; artist=${artist%$'\n'*}

mkdir -p "$dir"
jq -r --arg genre "$genre" --arg artist "$artist" --arg composers "$composers"  --arg q "'" --slurpfile orig <(printf '%s\n' "$ojson") --argjson tracks "$tracks" --argjson lead "$lead" --argjson tail "$tail" --arg atmos "$isatmos" '
    def straight: gsub("[\u2018\u2019]"; $q) | gsub("[\u201c\u201d]"; "\"") | gsub("\u2010"; "-");
    def blank: if . == null or . == "" then null else . end;
    def digits: (. // "") | gsub("[ .-]"; "") | until(startswith("0") | not; .[1:]);      # to compare with the barcode
    def once: reduce .[] as $x ([]; if index([$x]) then . else . + [$x] end);
    $orig[0] as $o |      # from a file: a big box is too long for an argument
    ($o."release-group"."first-release-date" | blank // $o.date | blank // "") as $first |
    def two: tostring | if length < 2 then "0" + . else . end;
    "# Draft from MusicBrainz release \(.id): check before use",
    "# \(.title) | \(.date // "no date") \(.country // "") | " +
      ([.media[] | "\(.format // "?") \(."track-count")"] | join(" + ")) + " | " +
      ([."label-info"[]? | .label.name? // empty] | join(", ")) +
      " | first released \(."release-group"."first-release-date" // "?")",
    "ARTIST=" + ($artist | straight),
    "ALBUM=" + ($o.title | straight),
    "YEAR=" + $first[0:4],
    "GENRE=\($genre)",
    (if $composers == "" then empty else $composers end),
    ([."label-info"[]? | .label.name? | blank // empty | select(. != "[no label]") | straight] | once | join("; ") | blank // empty | "LABEL=" + .),
    (.barcode | digits) as $barcode |
    ([."label-info"[]? | ."catalog-number"? | blank // empty | select(. != "[none]") | straight] | once |
      map(select($barcode == "" or digits != $barcode)) as $numbers | (if $numbers == [] then .[:1] else $numbers end) | join("; ") | blank // empty | "CATALOGNUMBER=" + .),
    "MUSICBRAINZ_ALBUMID=\(.id)",
    ([.relations[]?.url.resource? // empty | capture("discogs\\.com/release/(?<i>[0-9]+)").i][0] // empty | "DISCOGS_RELEASE_ID=\(.)"),
    (if $atmos == "true" or (.date // "")[0:4] != $first[0:4] then
        "COMMENT=" + (if $atmos == "true" then "Dolby Atmos mix from" else "From" end) + " the " +
        (((.date // "")[0:4] | blank | if . then . + " " else "" end)) +
        (if any(.media[]; .format == "Blu-ray") then "Blu-ray" else "release" end) +
        (if .id != $o.id then " " + (.title | straight) else "" end) +
        (.disambiguation | blank | if . and (test("^(dolby )?atmos( mix)?$"; "i") | not) then " (" + straight + ")" else "" end) +
        (if (.date // "")[0:4] != $first[0:4] then "; originally released " + $first else "" end)
     else empty end),
    (range(1; $lead + 1) | "\(. | two) -"),
    ($tracks | to_entries[] | "\(.key + 1 + $lead | two) \(.value.title | straight)"),
    (($lead + ($tracks | length)) as $k | range($k + 1; $k + $tail + 1) | "\(. | two) -")
' <<<"$json" >"$out.part"
mv "$out.part" "$out"
echo "mbalbum: wrote $out"
[ -n "$genre" ] || echo "mbalbum: fill in GENRE (Classical needs composers too)"
[ "$mixed" = false ] || echo "mbalbum: ARTIST names a composer: leave them in only if they also perform"
case $(grep '^LABEL=' "$out" || true) in *';'*) echo "mbalbum: several labels: keep the one that this album should be found under" ;; esac
case $composers in *'# No composer'*) echo "mbalbum: some tracks have no composer in MusicBrainz: see album.txt" ;; esac

# --- cover ------------------------------------------------------------------------------------
cover="$dir/Cover.jpg"
if [ -e "$cover" ]; then
    echo "mbalbum: keeping existing $cover"
elif [ "$(jq -r '."cover-art-archive".front' <<<"$ojson")" = true ]; then
    if curl -fsSL --retry 3 --retry-delay 2 -A "$ua" -o "$cover.part" "https://coverartarchive.org/release/$oid/front"; then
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
    if [ $((lead + tail)) -gt 0 ]; then
        echo "mbalbum: left out as stubs (title \"-\"): $lead chapter(s) at the start, $tail at the end; check that they hold no music"
    fi
    mb=$(jq -r --arg q "'" '.[] | (.length / 1000 | tostring) + " " + (.title | gsub("[\u2018\u2019]"; $q))' <<<"$tracks")
    awk -v chapters="$ch" -v lead="$lead" -v tail="$tail" '
        BEGIN { nc = split(chapters, all, " ") - lead - tail; bad = 0
                for (i = 1; i <= nc; i++) c[i] = all[i + lead]
                printf "%3s  %8s  %8s  %s\n", "#", "MB (s)", "MKV (s)", "title" }
        { n++; t = $1; sub(/^[^ ]* /, ""); d = (n <= nc) ? c[n] - t : 0
          flag = (t == 0) ? "  <- no length" : (n > nc || d > 2 || d < -2) ? "  <- differs" : ""
          if (flag != "") bad++
          printf "%3d  %8.1f  %8s  %s%s\n", n, t, (n <= nc ? c[n] : "-"), $0, flag }
        END { for (i = n + 1; i <= nc; i++) { printf "%3d  %8s  %8.1f  (extra chapter)\n", i, "-", c[i]; bad++ }
              printf "mbalbum: %d tracks, %d chapters, %d to check\n", n, nc, bad }
    ' <<<"$mb"
fi
