#!/usr/bin/env python3
"""auditealbum.py: draft an album.txt (and Cover.jpg) from an audite.de album XML.

    tools/auditealbum.py [-f] <XML URL or file> <dir> [ADM folder]

audite.de publishes one XML per album (https://audite.de/en/download/xml/<EAN>.xml, linked
from the download page).  This writes <dir>/album.txt for `adm2wv.py -m` (or `atmos2wav.sh -m`):
ARTIST (the main performers), ALBUM, YEAR (release date), GENRE=Classical, COMPOSER (or
COMPOSER.NN-NN for each stretch of tracks if they differ),
LABEL, CATALOGNUMBER, BARCODE, and one "NN Work: Movement" line per track, all discs in one
sequence; and <dir>/Cover.jpg (the largest front-cover image) if <dir> has none yet.  The file
is a draft: check it before use.

With an ADM folder it compares the track count and each length (XML, whole seconds) with the
WAV files there, sorted by name, and flags differences over 2 s.

    -f   overwrite an existing album.txt
"""
import argparse
import os
import struct
import sys
import urllib.request
import xml.etree.ElementTree as ET

UA = "playatmos-auditealbum/1.0"


def die(msg):
    sys.exit(f"auditealbum: {msg}")


def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read()


def name(p):
    return " ".join(x for x in (p.findtext("Firstname"), p.findtext("Surname")) if x)


def wav_seconds(path):
    with open(path, "rb") as f:
        riff, _, _ = struct.unpack("<4sI4s", f.read(12))
        rate = bpf = data = big = None
        while True:
            h = f.read(8)
            if len(h) < 8:
                break
            cid, size = struct.unpack("<4sI", h)
            if cid == b"ds64":
                big = struct.unpack("<Q", f.read(size)[8:16])[0]
                f.seek(size & 1, 1)
                continue
            if cid == b"fmt ":
                d = f.read(size)
                _, _, rate, _, bpf, _ = struct.unpack("<HHIIHH", d[:16])
                f.seek(size & 1, 1)
                continue
            if cid == b"data":
                data = big if size == 0xFFFFFFFF and big else size
                size = data
            f.seek(size + (size & 1), 1)
    return data / bpf / rate


def main():
    ap = argparse.ArgumentParser(usage="%(prog)s [-f] <XML URL or file> <dir> [ADM folder]")
    ap.add_argument("-f", dest="force", action="store_true")
    ap.add_argument("src")
    ap.add_argument("dir")
    ap.add_argument("adm", nargs="?")
    a = ap.parse_args()
    out = os.path.join(a.dir, "album.txt")
    if os.path.exists(out) and not a.force:
        die(f"{out} exists (-f overwrites it)")
    data = fetch(a.src) if a.src.startswith(("http://", "https://")) else open(a.src, "rb").read()
    root = ET.fromstring(data)
    if root.tag != "SoundCarrier":
        die("not an audite album XML (no SoundCarrier)")

    tracks = list(root.iter("Track"))
    if not tracks:
        die("no tracks")
    artists, composers, by = [], [], []   # by: of each track
    for t in tracks:
        for x in t.iter("Artist"):
            if x.get("maintype", "main") == "main" and name(x) not in artists:
                artists.append(name(x))
        by.append("; ".join(dict.fromkeys(name(x) for x in t.iter("Composer") if name(x))))
        for x in t.iter("Composer"):
            if name(x) not in composers:
                composers.append(name(x))
    rel = (root.findtext("ReleaseDate") or "").replace(".", "-")
    lines = [
        f"# Draft from audite.de: {root.findtext('Url') or a.src}: check before use",
        f"# {root.get('medium', '?')} | released {rel or '?'} | composers: {', '.join(composers)}",
        f"ARTIST={', '.join(artists)}",
        f"ALBUM={root.findtext('Title', '').strip()}",
        f"YEAR={rel[:4]}",
    ]
    lines.append("GENRE=Classical")
    if by[0] and len(set(by)) == 1 and ";" not in by[0]:   # several names for the album don't say who wrote what
        lines.append(f"COMPOSER={by[0]}")
    else:
        i = 0
        while i < len(by):
            j = i
            while j + 1 < len(by) and by[j + 1] == by[i]:
                j += 1
            nr = f"{i + 1:02d}" + (f"-{j + 1:02d}" if j > i else "")
            lines.append(f"COMPOSER.{nr}={by[i]}" if by[i] else f"# No composer in the XML for {nr}: add COMPOSER.{nr}=...")
            i = j + 1
    lines += ["LABEL=audite", f"CATALOGNUMBER={root.findtext('LabelProductId', '')}",
              f"BARCODE={root.findtext('EANCode', '')}"]
    lengths = []
    for i, t in enumerate(tracks, 1):
        work, mvt = (t.findtext("CompleteWork") or "").strip(), (t.findtext("Title") or "").strip()
        title = f"{work}: {mvt}" if work and mvt and work != mvt else (mvt or work)
        lines.append(f"{i:02d} {title}")
        h, m, s = (int(x) for x in (t.get("length") or "0:0:0").split(":"))
        lengths.append(3600 * h + 60 * m + s)

    os.makedirs(a.dir, exist_ok=True)
    with open(out + ".part", "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(out + ".part", out)
    print(f"auditealbum: wrote {out} ({len(tracks)} tracks)")

    cover = os.path.join(a.dir, "Cover.jpg")
    covers = [c for c in root.iter("Cover") if c.get("type") == "cover"]
    if covers and not os.path.exists(cover):
        best = max(covers, key=lambda c: int(c.get("width") or 0))
        img = fetch(best.get("url"))
        with open(cover, "wb") as f:
            f.write(img)
        print(f"auditealbum: wrote {cover} ({best.get('width')}x{best.get('height')}, {len(img) // 1024} KiB)")

    if a.adm:
        wavs = sorted(f for f in os.listdir(a.adm) if f.lower().endswith(".wav") and not f.startswith("."))
        if len(wavs) != len(tracks):
            print(f"auditealbum: warning: {len(wavs)} WAVs in {a.adm}, {len(tracks)} tracks in the XML")
        bad = 0
        for i, (w, L) in enumerate(zip(wavs, lengths), 1):
            d = wav_seconds(os.path.join(a.adm, w))
            if abs(d - L) > 2:
                bad += 1
                print(f"  {i:02d} {w}: {d:.1f} s, XML {L} s")
        print(f"auditealbum: lengths checked, {bad} differ by more than 2 s")


if __name__ == "__main__":
    main()
