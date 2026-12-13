#!/bin/bash
# atmos2wav.sh — render a TrueHD Atmos track to 7.1.4 and split it into one WAV per chapter.
#
#   tools/atmos2wav.sh [-a N] <file.mkv> <outdir>
#
#   -a N   use the file's N-th audio stream (0-based; default: the first TrueHD Atmos stream)
#
# Step 1 decodes the whole TrueHD track with the Dolby Reference Player (DRP, optional, never
# bundled; macOS only) into <outdir>/<name>.7.1.4.wv (lossless WavPack, 24-bit, 7.1.4).  DRP
# renders the Atmos presentation only from the stream's first access unit, so the track is
# decoded in one pass and split afterwards; the .wv is reused if it already exists.
# Step 2 writes <outdir>/<name>.7.1.4.cue (the chapters as tracks of the .wv, for players that
# read cue sheets) and cuts the .wv at the chapter starts (sample-exact, one pass) into
# <outdir>/NN.wav (24-bit PCM, 7.1.4).  Step 2 needs only ffmpeg/ffprobe.
#
# PLAYATMOS_DRP=<path to the .app> points to a non-standard DRP install, as for the app.
set -euo pipefail

die() { echo "atmos2wav: $*" >&2; exit 1; }

astream=""
while getopts "a:" opt; do
    case $opt in
        a) astream=$OPTARG ;;
        *) die "usage: $0 [-a N] <file.mkv> <outdir>" ;;
    esac
done
shift $((OPTIND - 1))
[ $# -eq 2 ] || die "usage: $0 [-a N] <file.mkv> <outdir>"
in=$1; outdir=$2
[ -f "$in" ] || die "no such file: $in"
command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null || die "ffmpeg/ffprobe not found"
mkdir -p "$outdir"

# --- pick the audio stream ---------------------------------------------------------------
# One line per audio stream: codec|profile|sample_rate|start_time
streams=$(ffprobe -v error -select_streams a \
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

name=$(basename "${in%.*}")
wv="$outdir/$name.7.1.4.wv"

# --- step 1: DRP decode to WavPack -------------------------------------------------------
if [ -s "$wv" ]; then
    echo "atmos2wav: reusing $wv"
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
    ffmpeg -v error -nostdin -f s32le -ar "$rate" -ch_layout 12c -i - \
        -af "channelmap=map=0|1|2|3|6|7|4|5|8|9|10|11:channel_layout=7.1.4" \
        -c:a wavpack -sample_fmt s32p -bits_per_raw_sample 24 -f wv -y "$wv.part"
    mv "$wv.part" "$wv"
    echo "atmos2wav: decoded in $(( $(date +%s) - t0 )) s"
fi

# --- step 2: cue sheet and split at chapters ---------------------------------------------
# Chapter starts (seconds, container time) -> sample positions relative to the audio start.
chapters=$(ffprobe -v error -show_entries chapter=start_time:chapter_tags=title -of csv=p=0 "$in")
[ -n "$chapters" ] || die "no chapters in $in"
album=$(ffprobe -v error -show_entries format_tags=title -of csv=p=0 "$in" | tr '"' "'")
cue="$outdir/$name.7.1.4.cue"
{
    [ -n "$album" ] && echo "TITLE \"$album\""
    echo "FILE \"$(basename "$wv")\" WAVE"
} >"$cue"
cuts=""; n=0
while IFS=, read -r s title; do
    n=$((n + 1))
    pos=0
    [ $n -gt 1 ] && pos=$(awk -v s="$s" -v a="$astart" -v r="$rate" 'BEGIN { p = (s - a) * r; printf "%d", (p > 0 ? p + 0.5 : 0) }')
    [ $n -gt 1 ] && cuts="$cuts${cuts:+|}$pos"    # track 1 starts at the first sample
    # Cue times are mm:ss:ff with 75 frames per second (to the nearest frame, <= 6.7 ms off).
    idx=$(awk -v p="$pos" -v r="$rate" 'BEGIN { f = int(p * 75 / r + 0.5); printf "%02d:%02d:%02d", int(f / 4500), int(f / 75) % 60, f % 75 }')
    printf '  TRACK %02d AUDIO\n    TITLE "%s"\n    INDEX 01 %s\n' "$n" "$(printf %s "${title:-Track $n}" | tr '"' "'")" "$idx" >>"$cue"
done <<<"$chapters"
echo "atmos2wav: wrote $cue"

labels=""; maps=()
for i in $(seq 1 $n); do
    labels="$labels[t$i]"
    maps+=(-map "[t$i]" -c:a pcm_s24le -metadata "track=$i/$n" -y "$outdir/$(printf %02d "$i").wav")
done
if [ $n -eq 1 ]; then graph="[0:a]anull[t1]"; else graph="[0:a]asegment=samples=$cuts$labels"; fi
echo "atmos2wav: writing $n tracks to $outdir"
ffmpeg -v error -nostdin -i "$wv" -filter_complex "$graph" "${maps[@]}"
echo "atmos2wav: done"
