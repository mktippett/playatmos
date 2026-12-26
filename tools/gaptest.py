#!/usr/bin/env python3
"""Checks timing and completeness of what is served for awkward files.

  tools/gaptest.py                       synthetic files (made once, in build/gaptest/files)
  tools/gaptest.py --truehd FILE.mkv     a hole in TrueHD Atmos (needs the Dolby Reference Player)
  tools/gaptest.py --sound FILE...       decoded audio of real files (DTS, FLAC, PCM; up to 5.1), first
                                         2 minutes, bit for bit against FFmpeg's continuous decode

The synthetic files: audio that starts late, ends early, has holes or lost frames; MPEG-TS; files that
start before or after 0; a damaged keyframe in converted video; uneven frame sizes; a sample format that
changes midway; a timestamp an hour ahead.  For each, the segments are joined and compared with the
source: all pictures, sound from the first picture to the last, silence where the source has none, and
the rest at the right place relative to the picture.

Offline and silent.  ATMOSTEST=<path> tests another build.  Needs ffmpeg/ffprobe and NumPy."""
import concurrent.futures as cf
import os
import random
import re
import shutil
import subprocess
import sys

import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.abspath(os.environ.get('ATMOSTEST', ROOT + '/build/atmostest'))
WORK = ROOT + '/build/gaptest'
FILES = WORK + '/files'
OUT = f'{WORK}/out-{os.getpid()}'   # several runs can go on at once
SR = 48000
VIDEO = 'testsrc2=s=320x180:r=24'
NOISE = 'anoisesrc=r=48000:a=0.1:seed=5'
X264 = '-c:v libx264 -preset veryfast -b:v 500k -pix_fmt yuv420p -g 48 -sc_threshold 0'.split()


def ff(*args):
    r = subprocess.run(['ffmpeg', '-v', 'error', '-y', *map(str, args)], cwd=FILES, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f'making a test file failed: {" ".join(map(str, args))}\n{r.stderr[-600:]}')


def packets(path, stream):
    """(time, duration, size) of a stream's packets, by time."""
    o = subprocess.run(['ffprobe', '-v', 'quiet', '-select_streams', stream, '-show_entries',
                        'packet=pts_time,duration_time,size', '-of', 'csv=p=0', path], capture_output=True, text=True).stdout
    num = lambda x: float(x) if x and x != 'N/A' else 0.0
    rows = [l.split(',') for l in o.split()]
    return sorted((float(r[0]), num(r[1]), int(r[2])) for r in rows if r[0] != 'N/A')


# --- test files --------------------------------------------------------------------------------
def make_files():
    done = FILES + '/.done'
    if os.path.exists(done):
        return
    print('making the test files (once)...')
    shutil.rmtree(FILES, ignore_errors=True)
    os.makedirs(FILES)
    video = lambda d: ['-f', 'lavfi', '-i', f'{VIDEO}:d={d}']
    noise = lambda d: ['-f', 'lavfi', '-i', f'{NOISE}:d={d}']
    dts = ['-ac', 6, '-c:a', 'dca', '-strict', -2]
    jobs = []
    for c in ('aac', 'flac', 'eac3'):
        jobs += [[*video(40), '-itsoffset', 15, *noise(25), *X264, '-c:a', c, f'late_{c}.mkv'],
                 [*video(40), *noise(25), *X264, '-c:a', c, f'early_{c}.mkv'],
                 [*video(40), *noise(40), *X264, '-c:a', c, f'whole_{c}.mkv']]
    jobs += [[*video(40), *noise(40), *X264, *dts, 'whole_dts.mkv'],
             [*video(170), '-itsoffset', 150, *noise(20), *X264, '-c:a', 'eac3', 'late150_eac3.mkv'],
             [*video(40), *noise(40), *X264, '-c:a', 'aac', 'h264_aac.ts'],
             [*video(40), *noise(40), '-c:v', 'libx265', '-preset', 'ultrafast', '-x265-params', 'log-level=none',
              '-pix_fmt', 'yuv420p', '-g', 48, '-c:a', 'ac3', 'hevc_ac3.ts'],
             [*video(40), *noise(40), *X264, '-c:a', 'aac', 'src.mp4'],
             [*video(40), *noise(40), '-c:v', 'mpeg2video', '-b:v', '2M', '-g', 12, '-c:a', 'ac3', 'mpeg2.mkv']]
    with cf.ThreadPoolExecutor(4) as ex:
        list(ex.map(lambda a: ff(*a), jobs))
    # Holes and lost frames: whole packets left out, everything else as it was.
    for c in ('aac', 'flac', 'dts', 'eac3'):
        ff('-i', f'whole_{c}.mkv', '-c', 'copy', '-bsf:a', r'noise=drop=between(pts*tb\,8\,9)', f'gap_{c}.mkv')
    ff('-i', 'whole_aac.mkv', '-c', 'copy', '-bsf:a', r'noise=drop=between(n\,300\,560)*not(mod(n\,10))', 'lost_aac.mkv')
    ff('-ss', 3.3, '-i', 'src.mp4', '-c', 'copy', 'negative.mp4')
    ff('-itsoffset', 10, '-i', 'whole_eac3.mkv', '-c', 'copy', '-copyts', 'start10.mkv')
    damage_keyframe()
    hour_ahead()
    uneven()
    # 5.1, then stereo, then 5.1 in one DTS stream.
    for n, ch in ((1, 6), (2, 2)):
        ff('-f', 'lavfi', '-i', 'sine=440:r=48000:d=14', '-af', 'volume=0.3', '-ac', ch, *dts[2:], f'x{n}.dts')
    a, b = (open(f'{FILES}/x{n}.dts', 'rb').read() for n in (1, 2))
    open(FILES + '/x.dts', 'wb').write(a + b + a)
    ff(*video(42), '-i', 'x.dts', '-map', '0:v', '-map', '1:a', *X264, '-c:a', 'copy', 'format.mkv')
    open(done, 'w').close()


def damage_keyframe():
    """The keyframe at 12 s, where a segment starts: headers kept, picture data destroyed."""
    o = subprocess.run(['ffprobe', '-v', 'error', '-select_streams', 'v', '-show_entries', 'packet=pts_time,size,pos,flags',
                        '-of', 'csv=p=0', FILES + '/mpeg2.mkv'], capture_output=True, text=True).stdout
    key = next(l.split(',') for l in o.split() if ',K' in l and abs(float(l.split(',')[0]) - 12) < 0.02)
    size, pos = int(key[1]), int(key[2])
    d = bytearray(open(FILES + '/mpeg2.mkv', 'rb').read())
    i = d.index(b'\0\0\1\xb3', pos)          # sequence header
    i = d.index(b'\0\0\1\0', i)              # picture header
    d[i:pos + size - 8] = b'\xff' * (pos + size - 8 - i)
    open(FILES + '/badkey.mkv', 'wb').write(d)


def hour_ahead():
    """The last Matroska cluster's timestamp moved an hour ahead (needs 4 bytes to hold it)."""
    ff('-i', 'whole_flac.mkv', '-c', 'copy', '-output_ts_offset', 70, 'x_hour.mkv')
    d = bytearray(open(FILES + '/x_hour.mkv', 'rb').read())
    i = d.rindex(b'\x1f\x43\xb6\x75')
    j = d.index(b'\xe7', i + 4)
    n = d[j + 1] & 0x7f
    t = int.from_bytes(d[j + 2:j + 2 + n], 'big') + 3600000
    assert n >= 3 and t < 1 << 8 * n, 'cluster timestamp field'
    d[j + 2:j + 2 + n] = t.to_bytes(n, 'big')
    open(FILES + '/hour.mkv', 'wb').write(d)


def uneven():
    """PCM in frames of 300 to 4000 samples with 1 ms timestamps (like Vorbis)."""
    rnd, cuts = random.Random(2), [0]
    while cuts[-1] < 39 * SR:
        cuts.append(cuts[-1] + rnd.randint(300, 4000))
    n = len(cuts)
    g = '[1:a]asegment=samples=' + '|'.join(map(str, cuts[1:])) + ''.join(f'[p{i}]' for i in range(n)) + ';'
    g += ''.join(f'[p{i}]asetpts=PTS-STARTPTS[q{i}];' for i in range(n))
    g += ''.join(f'[q{i}]' for i in range(n)) + f'concat=n={n}:v=0:a=1[a]'
    open(FILES + '/uneven.txt', 'w').write(g)
    ff('-f', 'lavfi', '-i', f'{VIDEO}:d=40', '-f', 'lavfi', '-i', f'{NOISE}:d=40', '-/filter_complex', 'uneven.txt',
       '-map', '0:v', '-map', '[a]', *X264, '-c:a', 'pcm_s16le', 'uneven.mkv')


# --- what the build serves ---------------------------------------------------------------------
class Failed(Exception):
    pass


def serve(path, name, count=1000, drp='0'):
    """Dumps the segments and joins them into one MP4; returns its path, the folder and the peak memory (MB)."""
    out = f'{OUT}/{name}'
    shutil.rmtree(out, ignore_errors=True)
    os.makedirs(out)
    r = subprocess.run(['/usr/bin/time', '-l', BIN, 'dump', path, out, '0', str(count)], capture_output=True, text=True,
                       timeout=300, errors='replace', env={**os.environ, 'PLAYATMOS_DRP': drp} if drp else None)
    if r.returncode:
        lines = [l for l in (r.stdout + r.stderr).split('\n') if 'failed' in l]
        raise Failed(f'not served (exit {r.returncode}) ' + ' '.join(lines)[:120])
    n = len([f for f in os.listdir(out) if f.startswith('seg')])
    with open(out + '.mp4', 'wb') as f:
        for part in ['init.mp4'] + [f'seg{k}.m4s' for k in range(n)]:
            f.write(open(f'{out}/{part}', 'rb').read())
    mem = re.search(r'(\d+)\s+maximum resident', r.stderr)
    return out + '.mp4', out, int(mem.group(1)) / 1e6 if mem else 0


def timeline(path):
    """Mono sound at 48 kHz, sample 0 at the file's time 0, gaps as silence."""
    raw = subprocess.run(['ffmpeg', '-v', 'quiet', '-copyts', '-i', path, '-map', '0:a:0', '-af',
                          f'aresample={SR}:async=1:min_hard_comp=0.01:first_pts=0', '-ac', '1', '-f', 'f32le', '-'],
                         capture_output=True).stdout
    return np.frombuffer(raw, np.float32)


def check(name, lag=5, hole=30, lost_pictures=0, silent=(), skip=()):
    """`lag`, `hole`: allowed (ms).  `silent`, `skip`: spans of source time (from the first picture) without sound / not looked at."""
    src = f'{FILES}/{name}'
    joined, out, mem = serve(src, name)
    v0, v, a = packets(src, 'v'), packets(joined, 'v'), packets(joined, 'a')
    bad = []
    if len(v) < len(v0) - lost_pictures:
        bad.append(f'{len(v)} of {len(v0)} pictures')
    errors = subprocess.run(['ffmpeg', '-v', 'error', '-i', joined, '-map', '0:v', '-f', 'null', '-'],
                            capture_output=True, text=True, errors='replace').stderr
    if errors.strip():
        bad.append('pictures not decodable: ' + errors.strip().split('\n')[0][:80])
    if min(float(x) for x in re.findall(r'#EXTINF:([-\d.]+)', open(out + '/index.m3u8').read())) <= 0:
        bad.append('a segment length <= 0 in the playlist')
    first, last = v[0][0], v[-1][0] + v[-1][1]
    if not a or a[0][0] > first + 0.06 or a[-1][0] + a[-1][1] < last - 0.06:
        bad.append(f'sound {a[0][0]:.2f}-{a[-1][0] + a[-1][1]:.2f} s, pictures {first:.2f}-{last:.2f} s' if a else 'no sound')
    holes = [f'{p[0] + p[1]:.2f}-{q[0]:.2f}' for p, q in zip(a, a[1:]) if q[0] - p[0] - p[1] > hole / 1000]
    if holes:
        bad.append('holes in the sound: ' + ', '.join(holes[:3]))
    x, y = timeline(src), timeline(joined)
    worst, shift = 0.0, first - v0[0][0]
    for t in np.arange(1.3, last - first - 1, 1.7):
        if any(p - 0.4 < t < q + 0.1 for p, q in skip):
            continue
        i = int((t + v0[0][0]) * SR)
        j = int((t + v0[0][0] + shift) * SR)
        if any(p <= t and t + 0.25 <= q for p, q in silent):
            if np.abs(y[j:j + SR // 4]).max(initial=0) > 1e-3:
                bad.append(f'sound at {t:.1f} s, where the source has none')
            continue
        if any(p - 0.4 < t < q + 0.1 for p, q in silent) or i < 0:
            continue
        w, lo = x[i:i + SR // 4], max(0, j - SR)
        z = y[lo:j + SR + SR // 4]
        if len(w) < SR // 4 or len(z) < len(w):
            bad.append(f'sound missing at {t:.1f} s')
            continue
        n = 1 << 18
        c = np.fft.irfft(np.fft.rfft(z, n) * np.conj(np.fft.rfft(w, n)), n)[:len(z) - len(w)]
        k = int(c.argmax())
        if c[k] < 0.5 * np.sqrt((w ** 2).sum() * (z[k:k + len(w)] ** 2).sum()) or not c[k]:
            bad.append(f'other sound at {t:.1f} s')
            continue
        worst = max(worst, abs(lo + k - j) / SR * 1000, key=abs)
    if worst > lag:
        bad.append(f'sound up to {worst:.0f} ms off')
    return bad, f'{len(v)} pictures, sound within {worst:.1f} ms'


def exact(name):
    """Every sample where it belongs."""
    src = f'{FILES}/{name}'
    joined, _, _ = serve(src, name)
    pcm = lambda p: np.frombuffer(subprocess.run(['ffmpeg', '-v', 'error', '-i', p, '-map', '0:a', '-f', 's16le', '-'],
                                                 capture_output=True).stdout, np.int16)
    a, b = pcm(src), pcm(joined)
    n = min(len(a), len(b))
    wrong = int((a[:n] != b[:n]).sum()) + max(0, len(a) - len(b))
    return [f'{wrong} of {len(a)} samples differ'] if wrong else [], f'all {len(a)} samples in place'


def levels(name):
    """The tone goes on through the changes of format."""
    joined, _, _ = serve(f'{FILES}/{name}', name)
    y = timeline(joined)
    peak = [float(np.abs(y[int(t * SR):int((t + 2) * SR)]).max(initial=0)) for t in (5, 19, 33)]
    ok = all(0.005 < p < 0.35 for p in peak)
    return [] if ok else [f'peaks {np.round(peak, 3)}'], 'tone throughout'


def memory(name):
    """A timestamp an hour ahead mustn't be filled up with an hour of silence."""
    _, out, mem = serve(f'{FILES}/{name}', name)
    size = max(os.path.getsize(f'{out}/{f}') for f in os.listdir(out)) / 1e6
    return [f'{mem:.0f} MB of memory, largest segment {size:.0f} MB'] if mem > 300 or size > 20 else [], f'{mem:.0f} MB of memory'


CASES = {f'late_{c}.mkv': lambda n: check(n, silent=[(0, 15)]) for c in ('aac', 'flac', 'eac3')}
CASES.update({f'early_{c}.mkv': lambda n: check(n, silent=[(25.1, 40)]) for c in ('aac', 'flac', 'eac3')})
CASES.update({f'gap_{c}.mkv': lambda n: check(n, silent=[(8.1, 8.9)], skip=[(7.9, 9.2)]) for c in ('aac', 'flac', 'dts', 'eac3')})
CASES.update({f'whole_{c}.mkv': check for c in ('aac', 'flac', 'dts', 'eac3')})
CASES.update({'late150_eac3.mkv': lambda n: check(n, silent=[(0, 150)]), 'h264_aac.ts': check, 'hevc_ac3.ts': check,
              'negative.mp4': check, 'start10.mkv': check, 'mpeg2.mkv': check,
              'lost_aac.mkv': lambda n: check(n, lag=110, hole=100), 'badkey.mkv': lambda n: check(n, lost_pictures=2),
              'uneven.mkv': exact, 'format.mkv': levels, 'hour.mkv': memory})


# --- real files --------------------------------------------------------------------------------
def truehd(path):
    """1 s of access units missing at 30 s: the Atmos after it must be where it is without the hole."""
    os.makedirs(FILES, exist_ok=True)
    ff('-i', os.path.abspath(path), '-t', 90, '-map', '0:a:0', '-c', 'copy', 'thd.mkv')
    ff('-i', 'thd.mkv', '-c', 'copy', '-bsf:a', r'noise=drop=between(n\,36000\,37199)', 'thd_hole.mkv')
    pcm = {}
    for n in ('thd.mkv', 'thd_hole.mkv'):
        joined, _, _ = serve(f'{FILES}/{n}', n, drp=os.environ.get('PLAYATMOS_DRP', ''))
        raw = subprocess.run(['ffmpeg', '-v', 'error', '-i', joined, '-map', '0:a', '-f', 's32le', '-'], capture_output=True).stdout
        probe = subprocess.run(['ffprobe', '-v', 'error', '-select_streams', 'a', '-show_entries', 'stream=channels', '-of', 'csv=p=0', joined],
                               capture_output=True, text=True).stdout.strip()
        if probe != '12':
            return ['not rendered to 7.1.4: is the Dolby Reference Player installed?'], ''
        pcm[n] = np.frombuffer(raw, np.int32).reshape(-1, 12)
    a, b = pcm['thd.mkv'], pcm['thd_hole.mkv']
    off = []
    for t in range(3, 85, 3):
        i = t * SR + 7000
        if 29 < t < 34 or not a[i:i + 300].any():
            continue
        off.append(next((d for d in sorted(range(-2000, 2001), key=abs) if np.array_equal(a[i:i + 300], b[i + d:i + d + 300])), None))
    ok = off and all(d is not None and abs(d) <= 80 for d in off)
    return [] if ok else [f'samples off, every 3 s: {off}'], f'at most {max(map(abs, off)) if ok else 0} samples off'


def sound(path):
    pcm = lambda p, *o: np.frombuffer(subprocess.run(['ffmpeg', '-v', 'error', '-i', p, *o, '-map', '0:a:0', '-ac', '6', '-f', 's32le', '-'],
                                                     capture_output=True).stdout, np.int32).reshape(-1, 6) >> 8
    joined, _, _ = serve(os.path.abspath(path), 'sound_' + re.sub(r'\W', '_', os.path.basename(path)), count=20)
    a, b = pcm(path, '-t', '125'), pcm(joined)
    shifts, wrong = [], 0
    for i in range(2 * SR, min(len(a), len(b)) - 10000, 3 * SR):
        w = a[i:i + 1000]
        if len(np.unique(w[:, :2])) < 50:   # silence fits anywhere
            continue
        lo = max(0, i - 6000)
        first = np.where((np.abs(b[lo:i + 6000] - w[0]) <= 1).all(1))[0] + lo
        d = next((int(k) - i for k in sorted(first, key=lambda k: abs(k - i))
                  if len(b) >= k + 1000 and np.abs(b[k:k + 1000] - w).max() <= 1), None)
        wrong += d is None
        shifts += [] if d is None else [d]
    jumps = sum(p != q for p, q in zip(shifts, shifts[1:]))
    if not shifts and not wrong:
        return ['nothing but silence'], ''
    return [f'{wrong} of {wrong + len(shifts)} places differ from the source'] if wrong else [], \
        f'{len(shifts)} places bit-exact, {jumps} changes of position between them'


def main():
    if '-h' in sys.argv or '--help' in sys.argv:
        sys.exit(print(__doc__))
    if not os.path.exists(BIN):
        sys.exit(f'{BIN} not found: run ./build.sh')
    args = sys.argv[1:]
    if args and args[0] == '--truehd' and len(args) == 2:
        todo = [(os.path.basename(args[1]), lambda f=args[1]: truehd(f))]
    elif args and args[0] == '--sound' and len(args) > 1:
        todo = [(os.path.basename(f), lambda f=f: sound(f)) for f in args[1:]]
    elif args:
        sys.exit(__doc__)
    else:
        make_files()
        todo = [(n, lambda n=n, f=f: f(n)) for n, f in CASES.items()]

    def run(item):
        try:
            return item[0], *item[1]()
        except (Failed, subprocess.TimeoutExpired) as e:
            return item[0], [str(e)[:200]], ''

    failed = 0
    with cf.ThreadPoolExecutor(4) as ex:
        for name, bad, note in ex.map(run, todo):
            failed += bool(bad)
            print(f'{"BAD " if bad else "ok  "} {name:18s} {"; ".join(bad[:3]) if bad else note}', flush=True)
    print(f'{len(todo) - failed} ok, {failed} bad')
    shutil.rmtree(OUT, ignore_errors=True)
    sys.exit(failed > 0)


if __name__ == '__main__':
    main()
