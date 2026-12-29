#!/usr/bin/env python3
"""Checks that every channel of 7.1.4, 5.1.4 and quad files goes to its own speaker, to the sample (offline, silent).

  tools/heighttest.py [<atmostest>]        default: build/atmostest

Files of noise, different in every channel, are dumped as PlayAtmos serves them and compared with the
source, bit by bit: labeled and unlabeled, several sample rates, and an album that mixes labeled and
unlabeled tracks. Exit status 1 if a check fails. Needs ffmpeg.
"""
import os, random, subprocess, sys, tempfile, wave
from concurrent.futures import ThreadPoolExecutor

exe = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'build/atmostest')
# What is served: FL FR FC LFE BL BR SL SR TFL TFR TBL TBR. For each, the source's channel (None: silent).
STANDARD = list(range(12))
FILM = [0, 1, 2, 3, 6, 7, 4, 5, 8, 9, 10, 11]
FIVE = [0, 1, 2, 3, None, None, 4, 5, 6, 7, 8, 9]


def noise(nch, n, seed):
    return random.Random(seed).randbytes(nch * n * 3)


def write(path, data, nch, rate, layout=None):
    if layout is None:
        with wave.open(path, 'wb') as w:   # a plain header, without channel labels
            w.setnchannels(nch); w.setsampwidth(3); w.setframerate(rate); w.writeframes(data)
        return
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 's24le', '-ar', str(rate), '-ch_layout', layout, '-i', '-',
                    '-c:a', 'wavpack' if path.endswith('.wv') else 'pcm_s24le', path], input=data, check=True)


def expected(data, nch, order):
    n = len(data) // 3 // nch
    out = bytearray(n * 3 * len(order))
    for o, i in enumerate(order):
        if i is not None:
            for b in range(3):
                out[o * 3 + b::3 * len(order)] = data[i * 3 + b::nch * 3]
    return bytes(out)


def served(path, d, rear=False):
    os.makedirs(d)
    r = subprocess.run([exe, 'dump', path, d, '0', '999'], capture_output=True, text=True, env={**os.environ, **({'REAR': '1'} if rear else {})})
    out = b''
    segs = sorted((f for f in os.listdir(d) if f.endswith('.m4s')), key=lambda f: int(''.join(c for c in f if c.isdigit())))
    if not segs:
        return None, r.stdout + r.stderr
    for f in segs:
        b = open(f'{d}/{f}', 'rb').read()
        p = 0
        while p < len(b):
            size, kind = int.from_bytes(b[p:p + 4], 'big'), b[p + 4:p + 8]
            if kind == b'mdat':
                out += b[p + 8:p + size]
            p += size
    return out, ''


def check(job):
    name, path, want, d, *rear = job
    got, err = served(path, d, bool(rear))
    out = 4 if rear else 12
    if got == want:
        return f'ok    {name}', 0
    return f'FAIL  {name}: ' + (err[-300:] if got is None else f'{len(got)} bytes, expected {len(want)}' if len(got) != len(want)
                                else 'different samples in channels ' + str([c + 1 for c in range(out) if any(got[c * 3 + b::3 * out] != want[c * 3 + b::3 * out] for b in range(3))])), 1


with tempfile.TemporaryDirectory(prefix='heighttest') as t:
    jobs = []
    kinds = [('7.1.4 WavPack', 'a.wv', 12, 48000, '7.1.4', STANDARD), ('7.1.4 WAV', 'b.wav', 12, 48000, '7.1.4', STANDARD),
             ('12 channels, unlabeled, 48 kHz', 'c.wav', 12, 48000, None, FILM), ('12 channels, unlabeled, 88.2 kHz', 'd.wav', 12, 88200, None, FILM),
             ('10 channels, unlabeled, 96 kHz', 'e.wav', 10, 96000, None, FIVE),
             ('5.1.4, surrounds labeled as backs', 'f.wav', 10, 48000, 'FL+FR+FC+LFE+BL+BR+TFL+TFR+TBL+TBR', FIVE),
             ('5.1.4, surrounds labeled as sides', 'g.wav', 10, 48000, 'FL+FR+FC+LFE+SL+SR+TFL+TFR+TBL+TBR', FIVE)]
    for i, (name, f, nch, rate, layout, order) in enumerate(kinds):
        data = noise(nch, rate * 13 + 77, i)
        write(f'{t}/{f}', data, nch, rate, layout)
        jobs.append((name, f'{t}/{f}', expected(data, nch, order), f'{t}/out{i}'))
    os.makedirs(f'{t}/mixed')
    want = b''
    for i, (nch, layout, order) in enumerate([(12, '7.1.4', STANDARD), (12, None, FILM), (10, None, FIVE)]):
        data = noise(nch, 48000 * 5 + 311 * i + 1, 50 + i)
        write(f'{t}/mixed/{i}.wav', data, nch, 48000, layout)
        want += expected(data, nch, order)
    jobs.append(('album of labeled and unlabeled tracks', f'{t}/mixed', want, f'{t}/outm'))
    # Quad for a device with rear speakers: the back pair is labeled as such in PCM, whatever the file calls it.
    os.makedirs(f'{t}/quads')
    want = b''
    for i, (name, f, rate, layout) in enumerate([('quad', 'q.wv', 48000, 'quad'), ('quad, back pair labeled as sides, 192 kHz', 'r.wav', 192000, 'quad(side)')]):
        data = noise(4, rate * 13 + 77, 70 + i)
        write(f'{t}/{f}', data, 4, rate, layout)
        jobs.append((name, f'{t}/{f}', expected(data, 4, range(4)), f'{t}/outq{i}', True))
        data = noise(4, 48000 * 7 + 311 * i + 1, 80 + i)
        write(f'{t}/quads/{i}.wav', data, 4, 48000, layout)
        want += expected(data, 4, range(4))
    jobs.append(('album of quad tracks', f'{t}/quads', want, f'{t}/outqs', True))
    with ThreadPoolExecutor(4) as ex:
        res = list(ex.map(check, jobs))
    for line, _ in res:
        print(line)
sys.exit(any(bad for _, bad in res))
