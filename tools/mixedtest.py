#!/usr/bin/env python3
"""Checks albums whose tracks have different sample rates or layouts (offline, silent, a few seconds).

  tools/mixedtest.py [<atmostest>]        default: build/atmostest

Folders of noise are dumped as PlayAtmos serves them. Every stretch of one format must come out as the
source, bit by bit, from sample 0 on, with an init segment of its own after a discontinuity, and the tracks
must start where the playlist's lengths put them. Folders that are no album must be refused.
Exit status 1 if a check fails. Needs ffmpeg.
"""
import os, random, re, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

exe = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'build/atmostest')
CH = {'stereo': 2, '5.1': 6, '5.1(side)': 6, '7.1.4': 12}


def track(folder, k, rate, layout, n, album='A', number=None):
    """One track of n samples; returns its samples (24-bit)."""
    data = random.Random(f'{folder}{k}').randbytes(CH[layout] * n * 3)
    ext = 'wv' if layout == '7.1.4' else 'flac'
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 's24le', '-ar', str(rate), '-ch_layout', layout, '-i', '-', '-c:a', {'wv': 'wavpack', 'flac': 'flac'}[ext],
                    *(['-sample_fmt', 's32', '-bits_per_raw_sample', '24'] if ext == 'flac' else []), '-metadata', f'title=T{k}', '-metadata', f'album={album}',
                    '-metadata', f'track={number or k}', f'{folder}/{k:02d}.{ext}'], input=data, check=True)
    return data


def album(tmp, name, spec):
    """spec: (rate, layout, samples) for each track."""
    folder, out, bad = f'{tmp}/{name}', f'{tmp}/{name}.out', []
    os.mkdir(folder)
    stretches = []   # [rate, layout, samples]
    starts, at = [], 0
    for k, (rate, layout, n) in enumerate(spec, 1):
        data = track(folder, k, rate, layout, n)
        starts.append(at); at += n / rate
        if stretches and stretches[-1][0] == rate and CH[stretches[-1][1]] == CH[layout]: stretches[-1][2] += data
        else: stretches.append([rate, layout, data])
    r = subprocess.run([exe, 'dump', folder, out, '0', '999'], capture_output=True, text=True)
    if r.returncode: return [r.stderr.strip()]
    text = open(f'{out}/index.m3u8').read()
    parts = text.split('#EXT-X-DISCONTINUITY\n')
    if len(parts) != len(stretches): return [f'{len(parts)} stretches instead of {len(stretches)}']
    names = re.findall(r'seg\d+\.m4s', text)
    if names != [f'seg{i}.m4s' for i in range(len(names))]: bad.append('segments out of order')
    for i, (part, (rate, layout, want)) in enumerate(zip(parts, stretches)):
        init = re.search(r'URI="(.*?)"', part)[1]
        segs = re.findall(r'seg\d+\.m4s', part)
        secs, n = sum(float(x) for x in re.findall(r'EXTINF:([\d.]+)', part)), len(want) // 3 // CH[layout]
        if abs(secs - n / rate) > 1e-5: bad.append(f'stretch {i}: {secs} s in the playlist, {n / rate} in the files')
        with open(f'{out}/{i}.mp4', 'wb') as f:
            for x in [init] + segs: f.write(open(f'{out}/{x}', 'rb').read())
        if layout == '7.1.4':   # PCM: FFmpeg would have to know its 'chnl' box
            got = b''
            for x in segs:
                b = open(f'{out}/{x}', 'rb').read(); p = 0
                while p < len(b):
                    size = int.from_bytes(b[p:p + 4], 'big')
                    if b[p + 4:p + 8] == b'mdat': got += b[p + 8:p + size]
                    p += size
        else:
            got = subprocess.run(['ffmpeg', '-v', 'error', '-i', f'{out}/{i}.mp4', '-f', 's24le', '-'], capture_output=True).stdout
            info = subprocess.run(['ffprobe', '-v', 'error', '-show_entries', 'stream=sample_rate,channels', '-of', 'csv=p=0', f'{out}/{i}.mp4'], capture_output=True, text=True).stdout.strip()
            if info != f'{rate},{CH[layout]}': bad.append(f'stretch {i}: served as {info}')
        if got != want: bad.append(f'stretch {i} ({rate} Hz, {layout}): {len(got)} bytes, {len(want)} in the files, or other samples')
    listed = [float(x.split()[1]) for x in subprocess.run([exe, 'tracks', folder], capture_output=True, text=True).stdout.splitlines()[1:]]
    if len(listed) != len(starts) or any(abs(a - b) > 0.0011 for a, b in zip(listed, starts)): bad.append(f'tracks at {listed}, not {starts}')
    return bad


def refused(tmp, name, tracks):
    os.mkdir(f'{tmp}/{name}')
    for k, (rate, title, number) in enumerate(tracks, 1): track(f'{tmp}/{name}', k, rate, 'stereo', rate, title, number)
    r = subprocess.run([exe, 'tracks', f'{tmp}/{name}'], capture_output=True, text=True)
    return [] if r.returncode and "can't be played as one album" in r.stderr else ['was not refused: ' + r.stdout + r.stderr]


with tempfile.TemporaryDirectory() as tmp, ThreadPoolExecutor(4) as ex:
    jobs = {
        'two rates, odd lengths': (album, 'two', [(44100, '5.1', 300001), (44100, '5.1(side)', 270003), (96000, '5.1', 700007), (96000, '5.1', 5)]),
        'there and back': (album, 'back', [(96000, 'stereo', 96001), (44100, 'stereo', 44099), (88200, 'stereo', 700001), (96000, 'stereo', 100)]),
        'layouts': (album, 'layouts', [(96000, '5.1', 130001), (96000, 'stereo', 700003), (96000, '5.1', 96000)]),
        '7.1.4': (album, 'heights', [(48000, '7.1.4', 330001), (96000, '7.1.4', 96007)]),
        'one format': (album, 'one', [(48000, '5.1', 100001), (48000, '5.1', 300001)]),
        'different albums': (refused, 'albums', [(44100, 'A', 1), (96000, 'B', 2)]),
        'the same tracks twice': (refused, 'twice', [(44100, 'A', 1), (96000, 'A', 1)]),
        'no album tag': (refused, 'none', [(44100, '', 1), (96000, '', 2)]),
    }
    res = {k: ex.submit(v[0], tmp, *v[1:]) for k, v in jobs.items()}
    failed = 0
    for k, f in res.items():
        bad = f.result(); failed += bool(bad)
        print(('FAIL  ' if bad else 'ok    ') + k + ''.join('\n        ' + b for b in bad))
sys.exit(failed > 0)
