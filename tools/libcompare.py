#!/usr/bin/env python3
"""Compares two builds over a media folder: what `check` reports, and the playlists.

  tools/libcompare.py <old atmostest> <new atmostest> <folder or file>...

Prints every file whose playlist, tracks or segment sizes differ, or whose playlist has a segment
length <= 0 (`check` doesn't look at that).  Files whose last segment alone differs are only counted.
Read-only, offline and silent; four files at a time (JOBS=<n>).  Both builds run under the same
conditions, one after the other.  Re-encoded films vary with the hardware encoder's load: compare
those again with JOBS=1 before suspecting a change.  To keep a build for later: cp build/atmostest ..."""
import collections
import concurrent.futures as cf
import os
import re
import subprocess
import sys
import tempfile

VIDEO = ('.mkv', '.mka', '.mp4', '.m4v', '.mov', '.avi', '.ts', '.m2ts')


def look(build, path):
    """(check's line, segment lengths) of one file."""
    try:
        o = subprocess.run([build, 'check', path, '-'], capture_output=True, text=True, errors='replace', timeout=200).stdout
        with tempfile.TemporaryDirectory() as d:
            subprocess.run([build, 'dump', path, d, '0', '1'], capture_output=True, timeout=200)
            pl = d + '/index.m3u8'
            lengths = [float(x) for x in re.findall(r'#EXTINF:([-\d.]+)', open(pl).read())] if os.path.exists(pl) else []
        return o.replace('\n', ' '), lengths
    except subprocess.TimeoutExpired:
        return 'TIMEOUT', []


def main():
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    old, new = map(os.path.abspath, sys.argv[1:3])
    files = []
    for a in sys.argv[3:]:
        files += [a] if os.path.isfile(a) else [os.path.join(d, f) for d, _, fs in os.walk(a) for f in fs
                                                if f.lower().endswith(VIDEO) and not f.startswith('.')]
    if not files:
        sys.exit('no media files found')
    count, ok, times = collections.Counter(), [0, 0], [[], []]
    with cf.ThreadPoolExecutor(int(os.environ.get('JOBS', 4))) as ex:
        for f, ((a, la), (b, lb)) in zip(files, ex.map(lambda f: (look(old, f), look(new, f)), files)):
            for i, o in enumerate((a, b)):
                ok[i] += o.startswith('OK')
                times[i] += [float(x) for x in re.findall(r'(?:open=|KB/)([\d.]+)s', o)]
            say = []
            if a.startswith('OK') != b.startswith('OK'):
                say.append(f'{a.split(chr(9))[0][:8]} -> {b.split(chr(9))[0][:8]}')
            if lb and min(lb) <= 0:
                say.append(f'SEGMENT LENGTH {min(lb)}')
            if la != lb:
                i = next((i for i, (x, y) in enumerate(zip(la, lb)) if x != y), min(len(la), len(lb)))
                say.append(f'playlist: {len(la)} -> {len(lb)} segments, first change at {i}: {la[i:i + 1]} -> {lb[i:i + 1]}')
            ta, tb = (re.findall(r'(?:video|audio)=[^\t]*', o) for o in (a, b))
            say += [f'{x} -> {y}' for x, y in zip(ta, tb) if x != y]
            sa, sb = (re.findall(r'(\d+):(\d+)KB', o) for o in (a, b))
            diff = [i for i, (x, y) in enumerate(zip(sa, sb)) if x != y]
            if 'hardware' in b:
                count['re-encoded (sizes not compared)'] += 1
            elif diff and diff != [2]:
                say.append(f'sizes (KB): {[x[1] for x in sa]} -> {[x[1] for x in sb]}')
            elif diff:
                count['last segment only'] += 1
            elif not say:
                count['same'] += 1
            if say:
                count['listed above'] += 1
                print(f'{os.path.basename(f)}\n    ' + '\n    '.join(say), flush=True)
    print(f'{len(files)} files; OK: {ok[0]} -> {ok[1]}; ' + ', '.join(f'{k}: {v}' for k, v in count.items()))
    if all(times):
        print(f'slowest opening or segment: {max(times[0]):.2f} -> {max(times[1]):.2f} s; all: {sum(times[0]):.0f} -> {sum(times[1]):.0f} s')


if __name__ == '__main__':
    main()
