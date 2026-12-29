#!/usr/bin/env python3
"""Checks how .dsf files are played, one by one and as albums (offline, silent, needs NumPy and ffmpeg).

    tools/dsftest.py [<atmostest>]

As in sacdtest.py, whose helpers it uses, the audio is random bits.  An album is one stretch of bits cut into tracks
at odd places, and must give the same samples as the uncut file.
"""
import os, struct, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
import numpy as np
from sacdtest import TOOL, run, served, expected, low, db

BLOCK = 4096
CHANNELS = {1: 1, 2: 2, 3: 3, 4: 4, 5: 4, 6: 5, 7: 6}
# Where each channel goes in what is served (5.1: FL FR FC LFE BL BR).
PLACE = {1: [0], 2: [0, 1], 3: [0, 1, 2], 4: [0, 1, 4, 5], 5: [0, 1, 2, 3], 6: [0, 1, 2, 4, 5], 7: range(6)}
NAME = {1: 'Mono', 2: 'Stereo', 3: '3.0', 4: 'Quad', 5: '3.1', 6: '5.0', 7: '5.1'}


def dsf(path, data, kind, rate=2822400, msb=False):
    """data: bytes x channels, first bit highest."""
    n, nch = data.shape
    if not msb: data = np.packbits(np.unpackbits(data, axis=0), axis=0, bitorder='little')
    blocks = -(-n // BLOCK)
    pad = np.zeros((blocks * BLOCK, nch), np.uint8); pad[:n] = data
    body = pad.reshape(blocks, BLOCK, nch).transpose(0, 2, 1).tobytes()
    h = b'DSD ' + struct.pack('<QQQ', 28, 92 + len(body), 0)
    h += b'fmt ' + struct.pack('<QIIIIIIQII', 52, 1, 0, kind, nch, rate, 8 if msb else 1, n * 8, BLOCK, 0)
    h += b'data' + struct.pack('<Q', 12 + len(body))
    with open(path, 'wb') as f: f.write(h + body)


def noise(kind, seconds, rate):
    return np.random.default_rng(1).integers(0, 256, (int(seconds * rate / 8), CHANNELS[kind]), np.uint8)


def sound(tmp, name, kind, mult, msb):
    rate = 44100 * mult; per = mult // 2; bad = []
    data = noise(kind, 40 / 3, rate)   # a length that FFTs like
    whole = f'{tmp}/{name}.dsf'; dsf(whole, data, kind, rate, msb)
    y, log = served(whole, f'{tmp}/{name}')
    if y is None: return [log.strip()]
    out = CHANNELS[kind] if kind < 3 else 6
    y = y.reshape(-1, out)
    if len(y) != len(data) * 8 // per: bad.append(f'{len(y)} samples, not {len(data) * 8 // per}')
    if 'could not be' in log: bad.append(log.strip().splitlines()[-1])
    for c, o in enumerate(PLACE[kind]):
        e = expected(np.unpackbits(data[:, c]), per)[:len(y)]
        d = (low(y[:, o]) - e)[1000:-1000]
        if db(d) - db(e) > -80: bad.append(f'channel {c}: {db(d) - db(e):.1f} dB off')
    for o in set(range(out)) - set(PLACE[kind]):
        if np.any(y[:, o]): bad.append(f'something in channel {o}, which the file does not have')
    one = served(whole, f'{tmp}/{name}-1', 1, 1)[0].reshape(-1, out)   # cold, in the middle
    if not np.array_equal(one, y[6 * 88200:][:len(one)]): bad.append('a segment by itself is different')
    want = f'{NAME[kind]} · DSD{mult}'
    if want not in run('info', whole)[1]: bad.append(f'missing: {want!r}')

    # Cut into tracks of odd lengths, some shorter than the filter and one beside a segment's border.
    B = rate // 8; cuts = sorted({0, 1001, 1002 + 4 * per, B + 77, B + 350, 5 * B + 4096, 6 * B - 3, 6 * B + 40, 9 * B + 12289, len(data)})
    folder = f'{tmp}/{name}-album'; os.mkdir(folder)
    for i, (a, b) in enumerate(zip(cuts, cuts[1:])): dsf(f'{folder}/{i + 1:02} Piece {i + 1}.dsf', data[a:b], kind, rate, msb)
    z, log = served(folder, f'{tmp}/{name}-a')
    if z is None: return bad + [log.strip()]
    if not np.array_equal(z.reshape(-1, out), y): bad.append('the album differs from the uncut file')
    t = run('tracks', folder)[1]
    for i, a in enumerate(cuts[:-1]):
        w = f'{a / B:.3f}  Piece {i + 1}'
        if w not in t: bad.append(f'missing: {w!r}')
    return bad


def damaged(tmp):
    bad = []; data = noise(2, 13, 2822400)
    good = f'{tmp}/d.dsf'; dsf(good, data, 2)
    raw = open(good, 'rb').read(); ref = served(good, f'{tmp}/d')[0]
    def write(n, b):
        with open(f'{tmp}/{n}.dsf', 'wb') as f: f.write(b)
        return f'{tmp}/{n}.dsf'
    y, log = served(write('cut', raw[:len(raw) * 2 // 3]), f'{tmp}/cut')
    if y is None or len(y) != len(ref) or 'could not be read' not in log: bad.append('cut short: ' + log[-200:])
    elif not np.array_equal(y[:len(y) // 3], ref[:len(y) // 3]) or np.max(np.abs(y[-1000:])) > 1e-3: bad.append('cut short: wrong sound')
    for n, b in (('empty', b''), ('zeros', bytes(1 << 20)), ('header', raw[:92]), ('wav', b'RIFF' + raw[4:])):
        rc, log = run('info', write(n, b))
        if n != 'header' and (rc != 1 or 'open failed: ' not in log) or rc not in (0, 1): bad.append(f'{n}: {rc} {log[-200:]}')
    # Two kinds of DSD in one folder: refused, naming both.
    os.mkdir(f'{tmp}/mixed')
    dsf(f'{tmp}/mixed/1.dsf', data[:40960], 2); dsf(f'{tmp}/mixed/2.dsf', data[:40960], 2, 5644800)
    log = run('info', f'{tmp}/mixed')[1]
    if "Stereo DSD64 and Stereo DSD128 can't" not in log: bad.append('mixed: ' + log[-200:])
    def wild(i):
        r = np.random.default_rng(i); b = bytearray(raw)
        for _ in range(r.integers(1, 6)): b[int(r.integers(92))] = int(r.integers(256))
        rc, log = run('check', write(f'w{i}', b), '-')
        return [] if rc in (0, 1) and 'Sanitizer' not in log and 'runtime error' not in log else [f'random {i}: {rc} {log[-300:]}']
    with ThreadPoolExecutor(4) as ex:
        for r in ex.map(wild, range(24)): bad += r
    return bad


def main():
    kinds = (('stereo', 2, 64, False), ('5.0', 6, 64, False), ('5.1', 7, 64, False), ('5.0 DSD128', 6, 128, False), ('stereo DSD256', 2, 256, False),
             ('stereo, highest bit first', 2, 64, True), ('mono', 1, 64, False), ('3.0', 3, 64, False), ('quad', 4, 64, False), ('3.1', 5, 64, False))
    with tempfile.TemporaryDirectory() as tmp, ThreadPoolExecutor(4) as ex:
        jobs = [('damaged files', ex.submit(damaged, tmp))]
        jobs += [(n, ex.submit(sound, tmp, f's{i}', k, m, b)) for i, (n, k, m, b) in enumerate(kinds)]
        fails = 0
        for n, j in jobs:
            r = j.result(); fails += bool(r)
            print(f'{"FAIL" if r else "ok  "}  {n}' + ''.join(f'\n        {x}' for x in r), flush=True)
    sys.exit(fails > 0)


if __name__ == '__main__': main()
