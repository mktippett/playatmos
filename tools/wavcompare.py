#!/usr/bin/env python3
"""Compares a converted album (.wv + .cue, from atmos2wav.sh) with an older set of 7.1.4 WAVs, one per track.

  tools/wavcompare.py [-s N] <album folder> <folder with the old WAVs>

For every track it takes 8 s from the old WAV, finds the same place in the .wv (cuts may differ by up to
3.5 s: some old ones ignored that the audio starts after the video) and compares the samples, with the channels in the same order and with sides and rears
swapped (some older conversions hold film order under a standard header).  Verdicts:

  same             the same audio in the same channel order
  SWAPPED          the same audio, but the old WAV has sides and rears swapped
  same (order ?)   the same audio; sides and rears are too alike or silent to tell the order
  silent           nothing to compare in the places tried
  DIFFERENT        other audio, or changed by more than its level

"gain" is the old file's level against the new one; "max" and "rms" are the differences left after that, in
24-bit steps (an rms of up to 4, about -126 dBFS, counts as the same).  Files are matched by the number in their names; -s N if the old ones
count N higher (a chapter at the start that was left out).  Only samples of each track are read, so a fault
elsewhere in a file isn't found.  Exit status 1 if a track is DIFFERENT or missing.  Needs numpy and ffmpeg.
"""
import argparse, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
import numpy as np

RATE = 48000
LEN, PAD = 8.0, 3.5          # seconds compared, and searched on either side
SWAP = [0, 1, 2, 3, 6, 7, 4, 5, 8, 9, 10, 11]


def read(path, start, length):
    r = subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-ss", f"{max(start, 0):.6f}", "-t", f"{length:.6f}",
                        "-i", path, "-map", "0:a:0", "-f", "s32le", "-c:a", "pcm_s32le", "-"], capture_output=True)
    if r.returncode:
        raise RuntimeError(r.stderr.decode(errors="replace").strip()[:200])
    return (np.frombuffer(r.stdout, "<i4").reshape(-1, 12) >> 8).astype(float)


def probe(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "a:0", "-show_entries",
                          "stream=channels,sample_rate:format=duration", "-of", "default=nw=1", path],
                         capture_output=True, text=True).stdout
    d = dict(line.split("=", 1) for line in out.split())
    if d.get("channels") != "12" or d.get("sample_rate") != str(RATE):
        sys.exit(f"wavcompare: not 12 channels at {RATE} Hz: {path}")
    return float(d["duration"])


def fit(new, old):
    """Level of old against new, and the largest and rms difference after it."""
    e = (new * new).sum()
    g = (new * old).sum() / e if e else 0.0
    d = np.abs(g * new - old)
    return g, d.max(), np.sqrt((d * d).mean())


def compare(wv, start, wav, length):
    dur = probe(wav)
    span = min(LEN, dur / 2, length / 2)
    old = None
    for part in (0.5, 0.25, 0.75):                      # the first place that isn't silent
        at = min(dur, length) * part - span / 2
        o = read(wav, at, span)
        if len(o) and np.abs(o[:, :3]).max() > 200:     # about -92 dBFS
            old = o
            break
    if old is None:
        return "silent", ""
    begin = max(start + at - PAD, 0)
    new = read(wv, begin, span + 2 * PAD)
    if len(new) < len(old):
        return "DIFFERENT", "the new file is too short here"
    a, b = new[:, :3].sum(1), old[:, :3].sum(1)
    n = len(a) + len(b)
    x = np.fft.irfft(np.fft.rfft(a, n) * np.conj(np.fft.rfft(b, n)), n)[:len(new) - len(old) + 1]
    k = int(np.argmax(x))
    m = new[k:k + len(old)]
    straight, swapped = fit(m, old), fit(m[:, SWAP], old)
    good = [f[0] > 0 and f[2] <= 4 for f in (straight, swapped)]
    g, top, rms = min(straight, swapped, key=lambda f: f[2])
    verdict = ("same (order ?)" if all(good) else "same" if good[0] else "SWAPPED" if good[1] else "DIFFERENT")
    lag = (begin + k / RATE - start - at) * 1000
    db = 20 * np.log10(g) if g > 0 else float("-inf")
    return verdict, f"cut {lag:+6.1f} ms  gain {db:+.2f} dB  max {top:.0f}  rms {rms:.2f}"


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("-s", type=int, default=0, metavar="N", help="the old files count N higher")
    ap.add_argument("album")
    ap.add_argument("old")
    a = ap.parse_args()
    names = sorted(os.listdir(a.album))
    cues = [f for f in names if f.endswith(".cue") and not f.startswith(".")]
    wvs = [f for f in names if f.endswith(".wv") and not f.startswith(".")]
    if len(cues) != 1 or len(wvs) != 1:
        sys.exit(f"wavcompare: need one .wv and one .cue in {a.album}")
    wv = os.path.join(a.album, wvs[0])
    with open(os.path.join(a.album, cues[0]), encoding="utf-8") as f:
        cue = f.read()
    titles = re.findall(r'^  TRACK \d+ AUDIO\n    TITLE "(.*)"', cue, re.M)
    starts = [int(m) * 60 + int(s) + int(fr) / 75 for m, s, fr in re.findall(r"INDEX 01 (\d+):(\d+):(\d+)", cue)]
    ends = starts[1:] + [probe(wv)]
    old = {}
    for f in sorted(os.listdir(a.old)):
        m = re.match(r"(?:\D*-)?(\d+)", f)
        if f.lower().endswith(".wav") and not f.startswith(".") and m:
            i = int(m.group(1)) - a.s
            if i in old:
                sys.exit(f"wavcompare: two old files have the number {i + a.s}")
            old[i] = os.path.join(a.old, f)

    def one(i):
        if i + 1 not in old:
            return "MISSING", "no old WAV with this number"
        try:
            return compare(wv, starts[i], old[i + 1], ends[i] - starts[i])
        except RuntimeError as e:
            return "DIFFERENT", f"can't read: {e}"

    with ThreadPoolExecutor(4) as pool:
        results = list(pool.map(one, range(len(starts))))
    count = {}
    for i, (verdict, note) in enumerate(results):
        count[verdict] = count.get(verdict, 0) + 1
        print(f"{i + 1:02d} {verdict:14s} {note}  {titles[i]}")
    extra = sorted(set(old) - set(range(1, len(starts) + 1)))
    if extra:
        print("old WAVs without a track:", ", ".join(os.path.basename(old[i]) for i in extra))
    print(f"wavcompare: {os.path.basename(os.path.normpath(a.album))}: "
          + ", ".join(f"{n} {v}" for v, n in sorted(count.items())))
    return 1 if count.keys() & {"DIFFERENT", "MISSING"} else 0


if __name__ == "__main__":
    sys.exit(main())
