#!/usr/bin/env python3
"""adm2wv.py: turn ADM BWF downloads that hold a plain 7.1.4 mix into tagged 7.1.4 WavPack.

    tools/adm2wv.py [-m album.txt] [-w] [-n] <dir or .wav files…> <outdir>

    -m F   album metadata, same format as atmos2wav.sh (tools/mbalbum.sh drafts it): KEY=value
           lines (ARTIST, ALBUM, YEAR, FOLDER, others become tags) and one "NN Title" line per
           track, all discs in one sequence, in file-name order.  With ARTIST and ALBUM the
           files go into <outdir>/<Artist - Album (Year)>/ (FOLDER=… overrides the name), and F
           and a Cover.jpg next to it are copied there.  Without -m, titles come from the file
           names and the files go straight into <outdir>.
           GENRE is needed, and with GENRE=Classical a composer for every track: COMPOSER=…, or
           COMPOSER.01-05=… for each stretch of tracks if they differ.
    -w     write 24-bit WAV (WAVE_FORMAT_EXTENSIBLE) instead of WavPack
    -n     check the files only, write nothing

Many music ADM files are a 7.1.4 mix in disguise: a 7.1 bed (DirectSpeakers) plus four
objects parked for the whole track at the ceiling corners (Atmos beds stop at 7.1.2, so the
heights travel as objects).  The Dolby Atmos Renderer's 7.1.4 re-render of such a file is a
channel copy: checked on one track (2026-12-17), 10 of 12 channels bit-exact and L/R within
1 LSB of 24 bits.  This script does that copy for a whole album at once, after checking every
file's ADM metadata (axml + chna) for exactly that structure; anything else (moving or sized
objects, a 7.1.2 bed, gains, extra tracks) is reported as needing the Renderer, and nothing
is written unless every file passes.

Output order is the WAV standard FL FR FC LFE BL BR SL SR TFL TFR TBL TBR (mask 0x2D63F), the
same as atmos2wav.sh and the Renderer's own interleaved export.  Disc and track numbers come
from file names starting "DD_TT_" (as the Audite downloads do); otherwise tracks are numbered
in order as one disc.  Needs ffmpeg/ffprobe; Python standard library only.
"""
import argparse
import os
import re
import shutil
import struct
import subprocess
import sys
import xml.etree.ElementTree as ET

OUT = ["FL", "FR", "FC", "LFE", "BL", "BR", "SL", "SR", "TFL", "TFR", "TBL", "TBR"]
BED = {  # Dolby room-centric DirectSpeakers names -> output channel
    "RoomCentricLeft": "FL", "RoomCentricRight": "FR", "RoomCentricCenter": "FC",
    "RoomCentricLFE": "LFE", "RoomCentricLeftSideSurround": "SL",
    "RoomCentricRightSideSurround": "SR", "RoomCentricLeftRearSurround": "BL",
    "RoomCentricRightRearSurround": "BR",
}
CORNER = {(-1, 1): "TFL", (1, 1): "TFR", (-1, -1): "TBL", (1, -1): "TBR"}  # (X, Y) at Z = 1
OBJ_BLOCK_OK = {"cartesian", "position", "jumpPosition"}  # anything else may change the render


def die(msg):
    sys.exit(f"adm2wv: {msg}")


def read_chunks(path):
    """fmt, axml and chna of a RIFF/RF64/BW64 WAV, plus the data size in bytes."""
    with open(path, "rb") as f:
        riff, _, wave = struct.unpack("<4sI4s", f.read(12))
        if riff not in (b"RIFF", b"RF64", b"BW64") or wave != b"WAVE":
            raise ValueError("not a WAV file")
        out = {}
        big_data = None
        while True:
            h = f.read(8)
            if len(h) < 8:
                break
            cid, size = struct.unpack("<4sI", h)
            if cid == b"ds64":
                d = f.read(size)
                big_data = struct.unpack("<Q", d[8:16])[0]
                f.seek(size & 1, 1)
                continue
            if cid == b"data":
                out["data"] = big_data if size == 0xFFFFFFFF and big_data else size
                size = out["data"]
            if cid in (b"fmt ", b"axml", b"chna"):
                out[cid.decode().strip()] = f.read(size)
                f.seek(size & 1, 1)
            else:
                f.seek(size + (size & 1), 1)
    return out


def local(tag):
    return tag.rsplit("}", 1)[-1]


def channel_map(path):
    """Source track index (0-based) for each output channel, or raise ValueError with why not."""
    c = read_chunks(path)
    for k in ("fmt", "axml", "chna", "data"):
        if k not in c:
            raise ValueError(f"no {k} chunk: not an ADM BWF")
    fmt_tag, nch, rate, _, _, bits = struct.unpack("<HHIIHH", c["fmt"][:16])
    if fmt_tag not in (1, 0xFFFE):
        raise ValueError(f"WAV format tag {fmt_tag:#x}, not PCM")
    root = ET.fromstring(c["axml"])
    els = {}
    for e in root.iter():
        for a in ("audioChannelFormatID", "audioPackFormatID", "audioObjectID"):
            if a in e.attrib and local(e.tag) == a[:-2]:
                els[e.attrib[a]] = e
    # Objects that carry each track (ADM object-level gain/mute would change the render).
    for e in root.iter():
        if local(e.tag) == "audioObject":
            for sub in e:
                if local(sub.tag) in ("gain", "mute", "headLocked", "positionOffset"):
                    raise ValueError(f"object {e.get('audioObjectName')}: has <{local(sub.tag)}>")
            if e.get("start", "00:00:00.00000") not in ("00:00:00.00000", "00:00:00.00000S48000"):
                raise ValueError(f"object {e.get('audioObjectName')} starts at {e.get('start')}")

    n_used, n_rec = struct.unpack("<HH", c["chna"][:4])
    dest = {}
    for i in range(n_rec):
        rec = c["chna"][4 + 40 * i: 4 + 40 * (i + 1)]
        trk = struct.unpack("<H", rec[:2])[0]
        if trk == 0:
            continue
        tf = rec[14:28].decode("ascii", "replace")          # AT_xxxxxxxx_nn
        acid = "AC_" + tf[3:11]
        cf = next((e for k, e in els.items() if k.upper() == acid.upper()), None)
        if cf is None:
            raise ValueError(f"track {trk}: channel format {acid} not in axml")
        name, kind = cf.get("audioChannelFormatName"), cf.get("typeDefinition")
        blocks = [b for b in cf if local(b.tag) == "audioBlockFormat"]
        if kind == "DirectSpeakers":
            if name not in BED:
                raise ValueError(f"track {trk}: bed channel {name} is not part of a 7.1 bed")
            ch = BED[name]
        elif kind == "Objects":
            if len(blocks) != 1:
                raise ValueError(f"track {trk} ({name}): object moves ({len(blocks)} blocks)")
            b = blocks[0]
            extra = {local(x.tag) for x in b} - OBJ_BLOCK_OK
            if extra:
                raise ValueError(f"track {trk} ({name}): object has {', '.join(sorted(extra))}")
            if b.findtext("{*}cartesian", b.findtext("cartesian", "0")).strip() != "1":
                raise ValueError(f"track {trk} ({name}): object position not cartesian")
            pos = {p.get("coordinate"): float(p.text) for p in b if local(p.tag) == "position"}
            key = (pos.get("X"), pos.get("Y"))
            if pos.get("Z") != 1.0 or key not in CORNER:
                raise ValueError(f"track {trk} ({name}): object at {pos}, not a ceiling corner")
            ch = CORNER[key]
        else:
            raise ValueError(f"track {trk} ({name}): type {kind}")
        if ch in dest:
            raise ValueError(f"tracks {dest[ch] + 1} and {trk} both feed {ch}")
        dest[ch] = trk - 1
    missing = [ch for ch in OUT if ch not in dest]
    if missing:
        raise ValueError(f"no track for {' '.join(missing)}")
    if nch != 12 or len(dest) != 12:
        raise ValueError(f"{nch} tracks in the file, 12 expected")
    dur = c["data"] / (nch * bits // 8) / rate
    return [dest[ch] for ch in OUT], rate, bits, dur


def read_album(path):
    keys, titles, composers = {}, {}, {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\r\n")
            if not line.strip() or line.startswith("#"):
                continue
            m = re.match(r"(\d+) (.*)", line)
            if m:
                titles[int(m.group(1))] = m.group(2)
            elif m := re.match(r"COMPOSER\.(\d+)(?:-(\d+))?=(.+)", line):
                for i in range(int(m[1]), int(m[2] or m[1]) + 1):
                    composers[i] = m[3]
            elif re.match(r"[A-Za-z][A-Za-z0-9_]*=", line):
                k, v = line.split("=", 1)
                keys[k] = v
            else:
                die(f"{path}: can't read line: {line}")
    return keys, titles, composers


def check_composers(path, keys, composers, count):
    """Classical music needs to say who wrote each track; a list for the album doesn't."""
    if not keys.get("GENRE"):
        die(f"{path}: GENRE is missing (GENRE=Classical needs composers; any other genre doesn't)")
    if composers and max(composers) > count:
        die(f"{path}: a composer for track {max(composers)}, there are {count} files")
    album = keys.get("COMPOSER", "")
    missing = [str(i) for i in range(1, count + 1) if not composers.get(i) and (not album or ";" in album)]
    if "classical" in keys["GENRE"].lower() and missing:
        die(f"{path}: classical music needs a composer for every track (COMPOSER=… or "
            f"COMPOSER.01-04=…); missing for: {' '.join(missing)}")


def safe(s):  # file names: "Work: Movement" -> "Work - Movement" (tags keep the colon)
    return s.replace(": ", " - ").replace("/", "-").replace(":", "-")


def main():
    ap = argparse.ArgumentParser(usage="%(prog)s [-m album.txt] [-w] [-n] <dir or .wav files…> <outdir>")
    ap.add_argument("-m", dest="meta")
    ap.add_argument("-w", dest="wav", action="store_true")
    ap.add_argument("-n", dest="dry", action="store_true")
    ap.add_argument("inputs", nargs="+")
    a = ap.parse_args()
    if len(a.inputs) < 2:
        ap.error("need inputs and an outdir")
    *ins, outdir = a.inputs
    files = []
    for p in ins:
        if os.path.isdir(p):
            files += [os.path.join(p, f) for f in os.listdir(p)
                      if f.lower().endswith(".wav") and not f.startswith(".")]
        elif os.path.isfile(p):
            files.append(p)
        else:
            die(f"no such file or folder: {p}")
    files.sort(key=lambda p: os.path.basename(p))
    if not files:
        die("no .wav files")
    for tool in ("ffmpeg", "ffprobe"):
        if not shutil.which(tool):
            die(f"{tool} not found")

    # --- check every file before writing anything --------------------------------------
    maps, bad = [], []
    for p in files:
        try:
            maps.append(channel_map(p))
        except (ValueError, ET.ParseError, struct.error) as e:
            bad.append(f"  {os.path.basename(p)}: {e}")
    if bad:
        die(f"{len(bad)} of {len(files)} files are not a plain 7.1.4 mix; use the Dolby Atmos "
            "Renderer for those:\n" + "\n".join(bad))
    print(f"adm2wv: {len(files)} files are 7.1 bed + 4 ceiling-corner objects (plain 7.1.4)")

    # --- track numbers, titles, tags -----------------------------------------------------
    keys, titles, composers = read_album(a.meta) if a.meta else ({}, {}, {})
    if a.meta:
        check_composers(a.meta, keys, composers, len(files))
    if titles:
        if sorted(titles) != list(range(1, len(files) + 1)):
            die(f"{a.meta} has titles {min(titles)}..{max(titles)} ({len(titles)}), "
                f"there are {len(files)} files")
    dt = []
    for p in files:
        m = re.match(r"(\d+)_(\d+)_", os.path.basename(p))
        dt.append((int(m.group(1)), int(m.group(2))) if m else None)
    if any(x is None for x in dt):
        dt = [(1, i + 1) for i in range(len(files))]
    discs = sorted({d for d, _ in dt})
    per_disc = {d: sum(1 for x, _ in dt if x == d) for d in discs}

    artist, album, year = keys.pop("ARTIST", ""), keys.pop("ALBUM", ""), keys.pop("YEAR", "")
    folder = keys.pop("FOLDER", "")
    if artist and album:
        outdir = os.path.join(outdir, safe(folder or f"{artist.replace(';', ',')} - {album}" + (f" ({year})" if year else "")))
    common = ["-map_metadata", "-1"]
    if artist:
        common += ["-metadata", f"artist={artist}", "-metadata", f"album_artist={artist}"]
    if album:
        common += ["-metadata", f"album={album}"]
    if year:
        common += ["-metadata", f"date={year}"]
    for k, v in keys.items():
        common += ["-metadata", f"{k}={v}"]

    jobs = []
    for i, (p, (order, rate, bits, dur), (d, t)) in enumerate(zip(files, maps, dt), 1):
        if titles:
            title = titles[i]
        else:
            title = re.sub(r"^\d+_\d+_", "", os.path.splitext(os.path.basename(p))[0]).replace("_", " ")
        num = f"{d}-{t:02d}" if len(discs) > 1 else f"{t:02d}"
        out = os.path.join(outdir, safe(f"{num} {title}") + (".wav" if a.wav else ".wv"))
        jobs.append((p, order, dur, d, t, title, out))
    for p, order, dur, d, t, title, out in jobs:
        print(f"  {os.path.basename(p)} -> {os.path.basename(out)}  ({dur:.1f} s)")
    if a.dry:
        print(f"adm2wv: -n: would write {len(jobs)} files to {outdir}")
        return

    os.makedirs(outdir, exist_ok=True)
    if a.meta and artist and album:
        dst = os.path.join(outdir, "album.txt")
        if not (os.path.exists(dst) and os.path.samefile(a.meta, dst)):
            shutil.copyfile(a.meta, dst)
        cov = os.path.join(os.path.dirname(os.path.abspath(a.meta)), "Cover.jpg")
        cdst = os.path.join(outdir, "Cover.jpg")
        if os.path.isfile(cov) and not (os.path.exists(cdst) and os.path.samefile(cov, cdst)):
            shutil.copyfile(cov, cdst)

    codec = ["-c:a", "pcm_s24le", "-f", "wav"] if a.wav else \
            ["-c:a", "wavpack", "-sample_fmt", "s32p", "-bits_per_raw_sample", "24", "-f", "wv"]
    for n, (p, order, dur, d, t, title, out) in enumerate(jobs, 1):
        tags = common + ["-metadata", f"title={title}", "-metadata", f"track={t}/{per_disc[d]}"]
        if composers.get(n):
            tags += ["-metadata", f"composer={composers[n]}"]
        if len(discs) > 1:
            tags += ["-metadata", f"disc={d}/{len(discs)}"]
        cmap = "channelmap=map=" + "|".join(map(str, order)) + ":channel_layout=7.1.4"
        part = out + ".part"
        subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-i", p, "-map", "0:a:0", "-af", cmap,
                        *codec, *tags, "-y", part], check=True)
        got = float(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                                    "-of", "csv=p=0", part], capture_output=True, text=True,
                                   check=True).stdout)
        if abs(got - dur) > 0.001:
            os.remove(part)
            die(f"{out}: lasts {got:.4f} s, source {dur:.4f} s")
        os.replace(part, out)
        print(f"adm2wv: wrote {out}")
    print("adm2wv: done")


if __name__ == "__main__":
    main()
