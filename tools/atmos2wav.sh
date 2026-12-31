#!/bin/bash
# atmos2wav.sh — render a TrueHD Atmos track to 7.1.4 WavPack with a cue sheet of its chapters.
#
#   tools/atmos2wav.sh [-a N] [-m album.txt] [-w] <file.mkv> <outdir>
#
#   -a N   use the file's N-th audio stream (0-based; default: the first TrueHD Atmos stream)
#   -m F   album metadata (UTF-8 text, drafted by tools/mbalbum.sh): KEY=value lines and one
#          "NN Title" line per chapter, e.g.  ARTIST=…  ALBUM=…  YEAR=…  MUSICBRAINZ_ALBUMID=…
#          01 First title.  Blank lines and lines starting with # are skipped.  ARTIST/ALBUM/
#          YEAR go into the cue sheet and tags, other keys into the .wv tags (APEv2) and the cue
#          as REM lines; the titles replace the chapter names (their count must match).
#          GENRE is needed for a new conversion.  With GENRE=Classical every track needs a composer:
#          COMPOSER=… if one wrote everything, else a line for each track or range of chapters,
#          e.g. COMPOSER.01-05=…  COMPOSER.06=…  (several names: "A; B"; nobody known: Anonymous or
#          Traditional).  They go into the cue as SONGWRITER.
#          The title "-" leaves a chapter out: only for the first or last ones (the near-silent
#          stubs of some discs), whose audio is trimmed off; the tracks are numbered without them.
#          With ARTIST and ALBUM, <outdir> is a library root: the files go into the album folder
#          <outdir>/<Artist - Album (Year)> (FOLDER=… overrides that name) and are named
#          "Artist - Album" (several artists: "A; B" in F and the tags, "A, B" in these names); F is copied there as album.txt, and a Cover.jpg next to F too.
#          Without -m, the files go straight into <outdir>, named after the MKV.
#   -w     also cut one WAV per chapter (default: .wv + .cue only)
#
# The examples below call the destination folder <dir>: the album folder or <outdir>.
#
# Step 1 decodes the whole TrueHD track with the Dolby Reference Player (DRP, optional, never
# bundled; macOS only) into <dir>/<name>.7.1.4.wv (lossless WavPack, 24-bit, 7.1.4).  DRP
# renders the Atmos presentation only from the stream's first access unit, so the track is
# decoded in one pass and split afterwards.  The .wv is reused if it already exists (and
# retagged by lossless stream copy if F is newer); after a change of ARTIST/ALBUM/YEAR, which
# names the folder, the old folder is left alone and the track is decoded again.
# Every run then checks the .wv: its length against the MKV's, and that the four height
# channels aren't silent in a minute from the middle (a bed-only render would be).
# Step 2 writes <dir>/<name>.7.1.4.cue (the chapters as tracks of the .wv, for players that
# read cue sheets); with -w it also cuts the .wv at the chapter starts (sample-exact, one pass)
# into <dir>/NN[. Title].wav (24-bit PCM, 7.1.4; stale WAVs from other titles are not removed).
# Step 2 needs only ffmpeg/ffprobe.
#
# PLAYATMOS_DRP=<path to the .app> points to a non-standard DRP install, as for the app.
set -euo pipefail

die() { echo "atmos2wav: $*" >&2; exit 1; }

usage="usage: $0 [-a N] [-m album.txt] [-w] <file.mkv> <outdir>"
astream=""; meta=""; wavs=""
while getopts "a:m:w" opt; do
    case $opt in
        a) astream=$OPTARG ;;
        m) meta=$OPTARG ;;
        w) wavs=1 ;;
        *) die "$usage" ;;
    esac
done
shift $((OPTIND - 1))
[ $# -eq 2 ] || die "$usage"
in=$1; outdir=$2
[ -f "$in" ] || die "no such file: $in"
command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null || die "ffmpeg/ffprobe not found"

# --- album metadata and chapters (checked before the long decode) --------------------------
q() { printf %s "$1" | tr '"' "'"; }      # cue sheets can't quote a double quote
artist=""; album=""; year=""; folder=""; extra=(); titles=()
genre=""; composer=""; composers=()    # composers: by chapter
if [ -n "$meta" ]; then
    [ -f "$meta" ] || die "no such metadata file: $meta"
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        case $line in
            ''|'#'*) ;;
            [0-9]*' '*)
                i=${line%% *}; i=$((10#$i)); titles[$i]=${line#* } ;;
            [A-Za-z]*=*)
                k=${line%%=*}; v=${line#*=}
                case $k in
                    ARTIST) artist=$v ;;
                    ALBUM) album=$v ;;
                    YEAR) year=$v ;;
                    FOLDER) folder=$v ;;
                    GENRE) genre=$v; [ -z "$v" ] || extra+=("$k=$v") ;;
                    COMPOSER) composer=$v; [ -z "$v" ] || extra+=("$k=$v") ;;
                    COMPOSER.*)
                        [[ ${k#COMPOSER.} =~ ^([0-9]+)(-([0-9]+))?$ ]] || die "$meta: can't read line: $line"
                        a=$((10#${BASH_REMATCH[1]})); b=${BASH_REMATCH[3]:-}; b=$((10#${b:-$a}))
                        [ $a -ge 1 ] && [ $b -ge $a ] || die "$meta: not a range of tracks: $line"
                        [ -n "$v" ] || die "$meta: no name: $line"
                        for i in $(seq $a $b); do composers[$i]=$v; done ;;
                    *) extra+=("$k=$v") ;;
                esac ;;
            *) die "$meta: can't read line: $line" ;;
        esac
    done <"$meta"
fi

chapters=$(ffprobe -v error -show_entries chapter=start_time:chapter_tags=title -of csv=p=0 "$in")
[ -n "$chapters" ] || die "no chapters in $in"
nchap=$(printf '%s\n' "$chapters" | wc -l | tr -d ' ')
if [ ${#titles[@]} -gt 0 ]; then
    [ ${#titles[@]} -eq "$nchap" ] || die "$meta has ${#titles[@]} titles, $in has $nchap chapters"
    for i in $(seq 1 "$nchap"); do
        [ -n "${titles[$i]:-}" ] || die "$meta: no title for track $i"
    done
fi
# Chapters titled "-" at either end are left out; first..last are the ones kept.
first=1; last=$nchap
while [ $first -le "$nchap" ] && [ "${titles[$first]:-}" = - ]; do first=$((first + 1)); done
[ $first -le "$nchap" ] || die "$meta: every chapter is left out"
while [ "${titles[$last]:-}" = - ]; do last=$((last - 1)); done
for i in $(seq $first $last); do
    [ "${titles[$i]:-}" != - ] || die "$meta: chapter $i can't be left out: only the first or last ones"
done
# Composers: one name for the album counts for every track; a list doesn't say who wrote which.
names=""; missing=""
for i in ${composers[@]+"${!composers[@]}"}; do
    [ "$i" -le "$nchap" ] || die "$meta: a composer for track $i, but $in has $nchap chapters"
done
for i in $(seq $first $last); do
    c=${composers[$i]:-}
    if [ -z "$c" ]; then case $composer in *';'*) ;; *) c=$composer ;; esac; fi
    if [ -z "$c" ]; then missing="$missing $i"; continue; fi
    while IFS= read -r p; do
        case "; $names; " in *"; $p; "*) ;; *) names="$names${names:+; }$p" ;; esac
    done <<<"$(printf '%s\n' "$c" | sed 's/ *; */;/g' | tr ';' '\n')"
done
# The album's tag: all the names.  One name there counts for every track, so not if some have none.
if [ ${#composers[@]} -gt 0 ] && [ -z "$composer" ] && [ -n "$names" ]; then
    case "$missing/$names" in /*|*';'*) extra+=("COMPOSER=$names") ;; esac
fi
case $(printf %s "$genre" | tr '[:upper:]' '[:lower:]') in *classical*)
    [ -z "$missing" ] || die "$meta: classical music needs a composer for every track (COMPOSER=… or COMPOSER.01-04=…); missing for:$missing" ;;
esac

if [ -n "$artist" ] && [ -n "$album" ]; then
    shown=${artist//;/,}   # "A; B" in the tags, "A, B" in names of files and folders
    name=$(printf %s "$shown - $album" | tr '/:' '--')
    [ -n "$folder" ] || folder="$shown - $album${year:+ ($year)}"
    outdir="$outdir/$(printf %s "$folder" | tr '/:' '--')"
else
    name=$(basename "${in%.*}")
fi
if [ -n "$meta" ] && [ -z "$genre" ] && ! [ -s "$outdir/$name.7.1.4.wv" ]; then
    die "$meta: GENRE is missing (GENRE=Classical needs composers; any other genre doesn't)"
fi
[ -n "$album" ] || album=$(ffprobe -v error -show_entries format_tags=title -of csv=p=0 "$in")

# Tags for the .wv (APEv2) and the WAVs (RIFF INFO, as far as ffmpeg maps them).
tags=(-map_metadata -1)
[ -n "$artist" ] && tags+=(-metadata "artist=$artist" -metadata "album_artist=$artist")
[ -n "$album" ] && tags+=(-metadata "album=$album")
[ -n "$year" ] && tags+=(-metadata "date=$year")
for kv in ${extra[@]+"${extra[@]}"}; do tags+=(-metadata "$kv"); done

mkdir -p "$outdir"
if [ -n "$meta" ] && [ -n "$folder" ]; then
    [ "$meta" -ef "$outdir/album.txt" ] || cp "$meta" "$outdir/album.txt"
    c="$(dirname "$meta")/Cover.jpg"
    if [ -f "$c" ] && ! [ "$c" -ef "$outdir/Cover.jpg" ]; then cp "$c" "$outdir/Cover.jpg"; fi
fi

# --- pick the audio stream ---------------------------------------------------------------
# One line per audio stream: codec|profile|sample_rate|start_time.  Read far enough into the file:
# audio that starts a second or two after the video otherwise shows no Atmos and a start of 0.
streams=$(ffprobe -v error -probesize 200M -analyzeduration 60M -select_streams a \
          -show_entries stream=codec_name,profile,sample_rate,start_time -of compact=p=0:nk=1 "$in")
if [ -z "$astream" ]; then
    astream=$(printf '%s\n' "$streams" | grep -n '^truehd|.*Atmos' | head -1 | cut -d: -f1 || true)
    [ -n "$astream" ] || die "no TrueHD Atmos stream in $in (use -a N to pick one)"
    astream=$((astream - 1))
fi
info=$(printf '%s\n' "$streams" | sed -n "$((astream + 1))p")
[ -n "$info" ] || die "no audio stream $astream"
IFS='|' read -r codec profile rate astart <<<"$info"
[ "$codec" = truehd ] || die "audio stream $astream is $codec, not TrueHD"
case $profile in *Atmos*) ;; *) echo "atmos2wav: warning: stream $astream is not flagged Atmos; DRP renders its bed" >&2 ;; esac
case $astart in ''|N/A) astart=0 ;; esac

wv="$outdir/$name.7.1.4.wv"

# Chapter starts (seconds, container time) -> sample positions relative to the audio start.
chapsample() {
    printf '%s\n' "$chapters" | awk -F, -v n="$1" -v a="$astart" -v r="$rate" \
        'NR == n { p = ($1 - a) * r; printf "%d", (p > 0 ? p + 0.5 : 0) }'
}
trim0=0; trim1=""; trim=""
if [ $first -gt 1 ]; then trim0=$(chapsample $first); fi
if [ $last -lt "$nchap" ]; then trim1=$(chapsample $((last + 1))); fi
if [ "$trim0" -gt 0 ] || [ -n "$trim1" ]; then
    trim="atrim=start_sample=$trim0${trim1:+:end_sample=$trim1},asetpts=PTS-STARTPTS,"
    echo "atmos2wav: keeping chapters $first-$last of $nchap"
fi

# --- step 1: DRP decode to WavPack -------------------------------------------------------
if [ -s "$wv" ]; then
    echo "atmos2wav: reusing $wv"
    if [ -n "$meta" ] && [ "$meta" -nt "$wv" ]; then    # retag: lossless stream copy
        ffmpeg -v error -nostdin -i "$wv" -map 0 -c copy "${tags[@]}" -f wv -y "$wv.part"
        mv "$wv.part" "$wv"
        echo "atmos2wav: tagged $wv"
    fi
else
    [ "$(uname)" = Darwin ] || die "decoding needs the Dolby Reference Player (macOS); copy $wv here to split only"
    app=""
    for cand in "${PLAYATMOS_DRP:-}" "/Applications/Dolby/Dolby Reference Player.app" \
                "/Applications/Dolby Reference Player.app" "$HOME/Applications/Dolby/Dolby Reference Player.app"; do
        [ -n "$cand" ] && [ -f "$cand/Contents/PlugIns/gst-plugins/libdlbtruehddec.dylib" ] && { app=$cand; break; }
    done
    [ -n "$app" ] || die "Dolby Reference Player not found (set PLAYATMOS_DRP=<path to the .app>)"
    res="$app/Contents/Frameworks/GStreamer.framework/Versions/1_16/Resources"
    cache="${TMPDIR:-/tmp}/atmos2wav-gst"; mkdir -p "$cache"

    echo "atmos2wav: decoding audio stream $astream ($rate Hz) with DRP -> $wv"
    t0=$(date +%s)
    # setts: laced TrueHD repeats timestamps; the raw muxer complains but keeps every byte.
    # DRP writes S32 frames as L R C LFE Ls Rs Lrs Rrs Ltf Rtf Ltr Rtr; FFmpeg's (and WAV's)
    # 7.1.4 order puts the rears before the sides: FL FR FC LFE BL BR SL SR TFL TFR TBL TBR.
    ffmpeg -v error -nostdin -i "$in" -map "0:a:$astream" -c copy -bsf:a setts=ts=N -f truehd - |
    env GST_PLUGIN_SYSTEM_PATH_1_0="$res/lib/gstreamer-1.0" \
        GST_PLUGIN_PATH_1_0="$app/Contents/PlugIns/gst-plugins" \
        GST_PLUGIN_SCANNER="$res/libexec/gst-plugin-scanner" \
        GST_REGISTRY_1_0="$cache/drp_gst_registry.bin" \
        "$res/bin/gst-launch-1.0" -q fdsrc fd=0 ! dlbtruehdparse align-major-sync=false ! \
        dlbaudiodecbin truehddec-presentation=16 out-ch-config=7.1.4 truehddec-drc-mode=disabled ! \
        audio/x-raw,format=S32LE,channels=12 ! fdsink fd=1 |
    { ffmpeg -v error -nostdin -f s32le -ar "$rate" -ch_layout 12c -i - \
        -af "${trim}channelmap=map=0|1|2|3|6|7|4|5|8|9|10|11:channel_layout=7.1.4" \
        -c:a wavpack -sample_fmt s32p -bits_per_raw_sample 24 "${tags[@]}" -f wv -y "$wv.part" &&
      cat >/dev/null; }    # with an end trim ffmpeg stops early: let DRP finish its output
    mv "$wv.part" "$wv"
    echo "atmos2wav: decoded in $(( $(date +%s) - t0 )) s"
fi

# --- check the decode ----------------------------------------------------------------------
# Length: DRP stopping early would leave a short file.  Heights: a bed-only render has silent
# top channels (TFL TFR TBL TBR; a quiet passage can trip this too, so it only warns).
# The audio may end before the video, so the MKV's end is the audio stream's last timestamp
# (looked for in the last minute; the container's duration if there is none).
dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$in")
aend=$(ffprobe -v error -select_streams "a:$astream" -show_entries packet=pts_time -of csv=p=0 \
       -read_intervals "$(awk -v d="$dur" 'BEGIN { print (d > 60 ? d - 60 : 0) }')%" "$in" |
       awk -F, '$1 + 0 > m { m = $1 + 0 } END { if (m) printf "%.3f", m }')
dur=${aend:-$dur}
# Without the chapters left out: the kept audio's end, minus what was trimmed before it.
dur=$(awk -v d="$dur" -v s="$astart" -v r="$rate" -v a="$trim0" -v b="$trim1" \
      'BEGIN { e = d - s; if (b != "" && b / r < e) e = b / r; printf "%.3f", s + e - a / r }')
wdur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$wv")
awk -v a="$dur" -v s="$astart" -v w="$wdur" 'BEGIN { exit !((a - s) - w > 1 || w - (a - s) > 1) }' &&
    die "$wv lasts $wdur s, the MKV's audio $(awk -v a="$dur" -v s="$astart" 'BEGIN { print a - s }') s: incomplete decode? (delete it to decode again)"
tops=$(ffmpeg -nostdin -hide_banner -ss "$(awk -v w="$wdur" 'BEGIN { print (w > 120 ? w / 2 - 30 : 0) }')" -t 60 -i "$wv"        -af astats=measure_overall=none:measure_perchannel=RMS_level -f null - 2>&1 |
       awk '/RMS level dB/ { n++; if (n > 8) printf "%s%.0f", (n > 9 ? " " : ""), $NF }')
echo "atmos2wav: $wdur s; height channels' RMS level (dBFS, a middle minute): $tops"
if printf '%s\n' $tops | awk '$1 > -80 { loud = 1 } END { exit loud }'; then
    echo "atmos2wav: warning: all height channels near silent: bed-only render, or a quiet passage?" >&2
fi

# --- step 2: cue sheet and split at chapters ---------------------------------------------
cue="$outdir/$name.7.1.4.cue"
{
    if [ -n "$year" ]; then echo "REM DATE $year"; fi
    for kv in ${extra[@]+"${extra[@]}"}; do echo "REM ${kv%%=*} \"$(q "${kv#*=}")\""; done
    if [ -n "$artist" ]; then echo "PERFORMER \"$(q "$artist")\""; fi
    if [ -n "$album" ]; then echo "TITLE \"$(q "$album")\""; fi
    echo "FILE \"$(basename "$wv")\" WAVE"
} >"$cue"
cuts=""; n=0; ttl=(); by=(); c=0
while IFS=, read -r s title; do
    c=$((c + 1))
    if [ $c -lt $first ] || [ $c -gt $last ]; then continue; fi
    n=$((n + 1))
    pos=0
    [ $n -gt 1 ] && pos=$(($(chapsample $c) - trim0))
    [ $n -gt 1 ] && cuts="$cuts${cuts:+|}$pos"    # track 1 starts at the first sample
    # Cue times are mm:ss:ff with 75 frames per second (to the nearest frame, <= 6.7 ms off).
    idx=$(awk -v p="$pos" -v r="$rate" 'BEGIN { f = int(p * 75 / r + 0.5); printf "%02d:%02d:%02d", int(f / 4500), int(f / 75) % 60, f % 75 }')
    title=${titles[$c]:-${title:-Track $n}}; ttl[$n]=$title
    by[$n]=${composers[$c]:-}
    {
        printf '  TRACK %02d AUDIO\n    TITLE "%s"\n' "$n" "$(q "$title")"
        if [ -n "${by[$n]}" ]; then printf '    SONGWRITER "%s"\n' "$(q "${by[$n]}")"; fi
        printf '    INDEX 01 %s\n' "$idx"
    } >>"$cue"
done <<<"$chapters"
echo "atmos2wav: wrote $cue"

if [ -z "$wavs" ]; then echo "atmos2wav: done"; exit 0; fi

# WAV names: "NN. Title.wav" with titles from -m, else "NN.wav".
labels=""; maps=()
for i in $(seq 1 $n); do
    labels="$labels[t$i]"
    f=$(printf %02d "$i")
    [ ${#titles[@]} -gt 0 ] && f="$f. $(printf %s "${ttl[$i]}" | tr '/:' '--')"
    maps+=(-map "[t$i]" -c:a pcm_s24le "${tags[@]}" -metadata "title=${ttl[$i]}" -metadata "track=$i/$n")
    [ -z "${by[$i]}" ] || maps+=(-metadata "composer=${by[$i]}")
    maps+=(-y "$outdir/$f.wav")
done
if [ $n -eq 1 ]; then graph="[0:a]anull[t1]"; else graph="[0:a]asegment=samples=$cuts$labels"; fi
echo "atmos2wav: writing $n tracks to $outdir"
ffmpeg -v error -nostdin -i "$wv" -filter_complex "$graph" "${maps[@]}"
echo "atmos2wav: done"
