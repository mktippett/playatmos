#!/usr/bin/env python3
"""Checks how SACD disc images are read, with made-up ones (offline, silent, needs NumPy and ffmpeg).

    tools/sacdtest.py [<atmostest>]

The audio is random bits, different in each channel, so any shift, swap or bad join between segments shows.
What PlayAtmos serves is compared with the band below 20 kHz taken from the bits themselves.
"""
import os, struct, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor
import numpy as np

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOL = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else f'{ROOT}/build/atmostest'
SEC, FB = 2048, 4704              # sector; one channel's bytes in a frame of 1/75 s
LEAD, TAIL = 100, 20              # frames before the first and after the last track
TRACKS = [(0, 201), (201, 270), (490, 143)]   # start, length; a pause of 19 frames before the third
TOTAL = TRACKS[-1][0] + TRACKS[-1][1]
be16, be32 = lambda v: struct.pack('>H', v), lambda v: struct.pack('>I', v)
msf = lambda f: bytes([f // 4500, f // 75 % 60, f % 75])


def put(b, at, data): b[at:at + len(data)] = data


def sectors(frames, dst):
    """Frames packed into sectors as on a disc: packets that run on over sector borders."""
    out, cur, size = [], [], 0      # cur: (starts a frame, data, time)
    def flush():
        nonlocal cur, size
        st = [c for c in cur if c[0]]
        s = bytes([len(cur) << 5 | len(st) << 2 | dst])
        s += b''.join(be16(c[0] << 15 | 2 << 11 | len(c[1])) for c in cur)
        s += b''.join(msf(c[2]) + (b'\0' if dst else b'') for c in st)
        s += b''.join(c[1] for c in cur)
        assert len(s) <= SEC
        out.append(s.ljust(SEC, b'\0')); cur, size = [], 0
    for t, f in enumerate(frames):
        at = 0
        while at < len(f):
            room = SEC - 1 - size - 2 - (0 if at else 4)
            if room < 1 or len(cur) == 7: flush(); continue
            d = f[at:at + room]
            cur.append((at == 0, d, t)); size += len(d) + 2 + (0 if at else 4); at += len(d)
    flush()
    return out


def packed(stored, nch):
    """A DST frame that isn't compressed as one that is, like compressedFrame in SACD.m."""
    d = np.unpackbits(np.frombuffer(stored[1:], np.uint8).reshape(-1, nch), axis=0).ravel().tolist()
    out = [1] * 6 + [0] * nch + [0] * 17 + [0] * 7 + [1] * 7 + [0]
    a, low = 4095, 0
    for i, b in enumerate([1] + d):
        q = (a >> 8 | a >> 7 & 1) * (128 if i else 1)
        if b: a -= q
        else:
            low += a - q; a = q
            if low > 4095:
                low &= 4095; k = len(out) - 1
                while out[k]: out[k] = 0; k -= 1
                out[k] = 1
        while a < 2048: out.append(low >> 11 & 1); low = low << 1 & 4095; a <<= 1
    out += [low >> k & 1 for k in range(11, -1, -1)]
    return np.packbits(out).tobytes()


def area(kind, nch, bits, dst, at, pack=()):
    data = np.packbits(bits, axis=0).reshape(-1, nch)      # bytes, channels side by side
    fr = data.reshape(-1, FB * nch)
    fr = [(b'\0' if dst else b'') + f.tobytes() for f in fr]                 # 0: a DST frame that isn't compressed
    for i in pack: fr[i] = packed(fr[i], nch)
    au = sectors(fr, dst)
    toc = bytearray(8 * SEC)
    put(toc, 0, kind); toc[20] = 4; toc[21] = 0 if dst else 3; toc[32] = nch
    toc[69] = len(TRACKS)
    put(toc, 72, be32(at + 8) + be32(at + 8 + len(au) - 1))
    toc[80] = 2; put(toc, 88, b'ja\x03\0en\x02\0')
    put(toc, SEC, b'SACDTRL1'); put(toc, 2 * SEC, b'SACDTRL2')
    for i, (s, n) in enumerate(TRACKS):
        put(toc, 2 * SEC + 8 + 4 * i, msf(LEAD + s)); put(toc, 2 * SEC + 1028 + 4 * i, msf(n))
    for k, (o, enc) in enumerate(((3, 'shift_jis'), (5, 'latin-1'))):
        b = bytearray(2 * SEC); put(b, 0, b'SACDTTxt'); p = 0x7f0   # texts across a sector border
        for i in range(len(TRACKS)):
            if i == 2: continue                            # the last track has none
            put(b, 8 + 2 * i, be16(p)); put(b, p, b'\x03\0\0\0'); p += 4
            for t, s in ((1, 'タイトル' if not k else f'Motet à {i + 1}'), (2, 'Someone'), (4, 'Zoë B')):
                d = bytes([t, 32]) + s.encode(enc, 'replace') + b'\0'; d += b'\0' * (-len(d) % 4)
                put(b, p, d); p += len(d)
        put(toc, o * SEC, b)
    return bytes(toc) + b''.join(au)


def image(path, areas):
    m, text, at, body = bytearray(SEC), bytearray(SEC), 544, b''
    put(m, 0, b'SACDMTOC'); put(m, 120, be16(2004)); m[128] = 1; put(m, 136, b'en\x02\0')
    put(text, 0, b'SACDText'); put(text, 16, be16(64) + be16(100)); put(text, 64, 'Früh\0'.encode('latin-1')); put(text, 100, b'Someone\0')
    for kind, nch, bits, *how in areas:
        a = area(kind, nch, bits, how[0], at, *how[1:])
        put(m, 64 if kind == b'TWOCHTOC' else 72, be32(at)); put(m, 84 if kind == b'TWOCHTOC' else 86, be16(8))
        body += a; at += len(a) // SEC
    with open(path, 'wb') as f:
        f.write(bytes(510 * SEC) + bytes(m) + bytes(text)); f.write(bytes(544 * SEC - f.tell())); f.write(body)


def run(*a):
    r = subprocess.run([TOOL, *map(str, a)], capture_output=True, text=True, timeout=300)
    return r.returncode, r.stdout + r.stderr


def served(iso, d, first=0, n=99):
    rc, log = run('dump', iso, d, first, n)
    if rc: return None, log
    r = subprocess.run(['ffmpeg', '-v', 'error', '-allowed_extensions', 'ALL', '-i', f'{d}/index.m3u8', '-f', 'f64le', '-c:a', 'pcm_f64le', '-'], capture_output=True)
    return np.frombuffer(r.stdout), log


def band(f):
    """1 up to 15 kHz, smoothly down to 0 at 20 kHz, so that cut ends don't ring for long."""
    return np.cos(np.clip((f - 15000) / 5000, 0, 1) * np.pi / 2) ** 2


def expected(bits, per=32):
    """Below 20 kHz, at 88.2 kHz: sample n lies on the border before bit 32 n of the album (per: 64 for DSD128)."""
    x = bits.astype(np.float32) * 2 - 1
    N = len(x); f = np.arange(N // per // 2 + 1) * 88200 * per / N
    X = np.fft.rfft(x)[:len(f)] * np.exp(-1j * np.pi * np.arange(len(f)) / N) * band(f)   # half a bit
    return np.fft.irfft(X, N // per) / per


def low(y): return np.fft.irfft(np.fft.rfft(y) * band(np.arange(len(y) // 2 + 1) * 88200 / len(y)), len(y))


db = lambda x: 20 * np.log10(np.sqrt(np.mean(np.square(x))) + 1e-20)


def sound(tmp, name, nch, dst):
    rng = np.random.default_rng(nch)
    nfr = LEAD + TOTAL + TAIL
    bits = rng.integers(0, 2, (nfr * FB * 8, nch), np.uint8)
    areas = [(b'MULCHTOC' if nch > 2 else b'TWOCHTOC', nch, bits, dst)]
    if nch == 6: areas.insert(0, (b'TWOCHTOC', 2, bits[:, :2] ^ 1, dst))      # not to be played
    iso = f'{tmp}/{name}.iso'; image(iso, areas)
    y, log = served(iso, f'{tmp}/{name}')
    if y is None: return [log.strip()]
    out = 2 if nch == 2 else 6
    y = y.reshape(-1, out); bad = []
    if len(y) != TOTAL * 1176: bad.append(f'{len(y)} samples, not {TOTAL * 1176}')
    if 'could not be read' in log: bad.append(log.strip().splitlines()[-1])
    place = {2: [0, 1], 5: [0, 1, 2, 4, 5], 6: range(6)}[nch]
    for c, o in enumerate(place):
        e = expected(bits[:, c])[LEAD * 1176:][:len(y)]
        d = (low(y[:, o]) - e)[1000:-1000]          # not the ends: what is served stops there
        if db(d) - db(e) > -80: bad.append(f'channel {c}: {db(d) - db(e):.1f} dB off')
    if nch == 5 and np.any(y[:, 3]): bad.append('something in the LFE')
    one, _ = served(iso, f'{tmp}/{name}-1', 1, 1)   # cold, in the middle
    one = one.reshape(-1, out)
    if not np.array_equal(one, y[6 * 88200:][:len(one)]): bad.append('a segment by itself is different')
    return bad


def tracks(tmp):
    bits = np.zeros(((LEAD + TOTAL + TAIL) * FB * 8, 2), np.uint8)
    image(f'{tmp}/t.iso', [(b'TWOCHTOC', 2, bits, 0)])
    out = run('tracks', f'{tmp}/t.iso')[1] + run('info', f'{tmp}/t.iso')[1]
    want = ['1       0.000  Motet à 1  composer: Zoë B', '2       2.680  Motet à 2  composer: Zoë B', '3       6.533  Track 3\n', 'Album      Früh', 'Artist     Someone', 'Year       2004', 'Stereo · SACD · DSD64']
    return [f'missing: {w!r}' for w in want if w not in out]


def sheet(tmp):
    """A cue sheet beside the image: its names, the disc's times, and the disc's text where it says nothing."""
    d = f'{tmp}/Someone - Früh (1999)'; os.mkdir(d); bad = []
    bits = np.zeros(((LEAD + TOTAL + TAIL) * FB * 8, 2), np.uint8)
    image(f'{d}/a.iso', [(b'TWOCHTOC', 2, bits, 0)])
    def cue(name, text):
        with open(f'{d}/{name}', 'w') as f: f.write(text)
    def check(what, path, want, no=()):
        out = run('tracks', path)[1] + run('info', path)[1]
        bad.extend(f'{what}: missing {w!r}' for w in want if w not in out)
        bad.extend(f'{what}: has {w!r}' for w in no if w in out)
    top = 'REM DATE 1984\nPERFORMER "Quartet;Singer"\nTITLE "Late"\nFILE "a.iso" BINARY\n'
    # Times out of order or malformed, no title for track 2, no composer for track 1.
    cue('a.cue', top + '  TRACK 01 AUDIO\n    TITLE "W: I"\n    INDEX 01 05:00:00\n  TRACK 02 AUDIO\n    PERFORMER "Guest"\n    SONGWRITER "Bach"\n    INDEX 01 00:01:00\n'
                 '  TRACK 03 AUDIO\n    TITLE "Last"\n    SONGWRITER "Haydn"\n    INDEX 01 xx\n')
    want = ['1       0.000  W: I  composer: Zoë B', '2       2.680  Motet à 2  — Guest  composer: Bach', '3       6.533  Last  composer: Haydn',
            'Album      Late', 'Artist     Quartet; Singer', 'Year       1984', 'Names      a.cue\n']
    for what, p in (('image', f'{d}/a.iso'), ('sheet', f'{d}/a.cue'), ('folder', d)): check(what, p, want, ['Someone\n'])
    os.rename(f'{d}/a.cue', f'{d}/other.cue')
    check('sheet of another name', f'{d}/other.cue', want[:-1] + ['Names      other.cue\n'])
    check('no sheet of the same name', f'{d}/a.iso', ['Motet à 1', 'Album      Früh', 'Year       1999'], ['Names  '])
    cue('a.cue', 'SONGWRITER "Bach"\nFILE "a.iso" BINARY\n  TRACK 01 AUDIO\n    INDEX 01 00:00:00\n')
    check('short sheet', f'{d}/a.iso', ['1       0.000  Motet à 1\n', 'Motet à 2  composer: Zoë B', 'Artist     Someone', '(1 tracks, the disc has 3)', 'Motet à 1 — Bach'])
    # A list of composers doesn't say who wrote what: the disc's stay. A single one is for all tracks of the sheet.
    listed = 'FILE "a.iso" BINARY\n' + ''.join(f'  TRACK 0{n} AUDIO\n    INDEX 01 00:0{n}:00\n' for n in (1, 2, 3))
    cue('a.cue', 'SONGWRITER "Bach; Haydn"\n' + listed)
    check('list of composers', f'{d}/a.iso', ['Motet à 1  composer: Zoë B', 'Motet à 2  composer: Zoë B'])
    cue('a.cue', 'SONGWRITER "Bach"\n' + listed)
    check('one composer', f'{d}/a.iso', ['Composer   Bach'], ['Zoë'])
    # Only the album's names.
    cue('a.cue', 'SONGWRITER "Bach"\n' + top)
    for p in (f'{d}/a.iso', f'{d}/a.cue', d):
        check('sheet without tracks', p, ['Motet à 1\n', '3       6.533  Track 3', 'Album      Late', 'Artist     Quartet; Singer', 'Year       1984', 'Composer   Bach', 'Names      a.cue'], ['Zoë', 'Someone\n'])
    cue('a.cue', 'nonsense')
    check('unreadable sheet', f'{d}/a.iso', ['Motet à 1', 'Album      Früh'], ['Names  '])
    os.link(f'{d}/a.iso', f'{d}/b.iso')
    check('two images', d, ['several disc images'])
    # A sheet that outlived a conversion: the times count again.
    d = f'{tmp}/converted'; os.mkdir(d)
    subprocess.run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'anoisesrc=d=8', f'{d}/a.flac'], check=True)
    cue('a.cue', 'FILE "a.iso" BINARY\n' + ''.join(f'  TRACK 0{n} AUDIO\n    TITLE "T{n}"\n    INDEX 01 {x}\n' for n, x in ((1, '00:00:00'), (2, '00:05:00'), (3, '00:01:00'), (4, 'xx'), (5, '00:06:00'))))
    for p in (f'{d}/a.flac', f'{d}/a.cue'): check('converted image', p, ['1       0.000  T1', '2       5.000  T2', '5       6.000  T5'], ['T3', 'T4'])
    cue('a.cue', 'TITLE "Late"\nFILE "a.iso" BINARY\n')
    check('converted image, sheet without tracks', f'{d}/a.cue', ['has no audio tracks'])
    return bad


def library(tmp):
    """The library lists a folder with one image, under the names the player shows, and follows changes."""
    root, idx, bad = f'{tmp}/music', f'{tmp}/index', []
    bits = np.zeros(((LEAD + TOTAL + TAIL) * FB * 8, 2), np.uint8)
    def folder(name, *images):
        d = f'{root}/{name}'; os.makedirs(d)
        for i in images: image(f'{d}/{i}.iso', [(b'TWOCHTOC', 2, bits, 0)])
        return d
    def cue(d, title): open(f'{d}/a.cue', 'w').write(f'REM DATE 1984\nREM LABEL "Nordlys"\nPERFORMER "Quartet;Singer"\nTITLE "{title}"\nFILE "a.iso" BINARY\n  TRACK 01 AUDIO\n    TITLE "W: I"\n    SONGWRITER "Bach"\n    INDEX 01 05:00:00\n')
    def scan(what, want, no=()):
        rc, out = run('library', idx, root)
        if rc: bad.append(f'{what}: {rc} {out[-300:]}')
        bad.extend(f'{what}: missing {w!r} in\n{out}' for w in want if w not in out)
        bad.extend(f'{what}: has {w!r}' for w in no if w in out)
    named = folder('Named (2001)', 'a'); cue(named, 'Late')
    folder('Plain (1999)', 'b')
    folder('Two', 'a', 'b')
    os.makedirs(f'{root}/Other'); open(f'{root}/Other/x.iso', 'wb').write(bytes(4 << 20))
    both = folder('Both', 'a')
    subprocess.run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'anoisesrc=d=1', '-metadata', 'album=Converted', f'{both}/a.flac'], check=True)
    want = ['| Late |', 'Quartet; Singer', '1984', '| Nordlys | 1984 (1) + Nordlys (1)', '| Früh |', '1999', 'Stereo · DSD64', '| Converted |', 'a.iso | 0 2.68 6.53', 'Bach', 'Zoë B', '2 disc images in one folder']
    scan('first', want, ['Two/a.iso', 'Two/b.iso', 'Both/a.iso'])
    if sum(l.startswith('problem ') for l in run('library', idx, root)[1].splitlines()) != 2: bad.append('not two problems')
    cue(named, 'Later'); scan('sheet changed', ['| Later |'], ['| Late |'])
    os.remove(f'{named}/a.cue'); scan('sheet removed', ['Named (2001)/a.iso', '2001'], ['| Later |', 'Quartet'])
    os.remove(f'{root}/Two/b.iso'); scan('one image left', ['Two/a.iso'], ['disc images in one folder'])
    return bad


def unread(tmp):
    """What could not be read during a scan is read again by the next one, though no file has changed."""
    root, idx, bad = f'{tmp}/unread', f'{tmp}/unreadidx', []
    os.makedirs(root)
    bits = np.zeros(((LEAD + TOTAL + TAIL) * FB * 8, 6), np.uint8)
    image(f'{root}/a.iso', [(b'TWOCHTOC', 2, bits[:, :2], 0), (b'MULCHTOC', 6, bits, 0)])
    with open(f'{root}/a.cue', 'w') as f: f.write('REM LABEL Nordlys\nTITLE "Late"\nFILE "a.iso" BINARY\n')
    with open(f'{tmp}/fail.c', 'w') as f: f.write('''#include <unistd.h>
#include <stdlib.h>
#include <errno.h>
static ssize_t p(int fd, void *b, size_t n, off_t at) { const char *e = getenv("FAILAT"); if (e && at == atoll(e)) { errno = EIO; return -1; } return pread(fd, b, n, at); }
__attribute__((used, section("__DATA,__interpose"))) static struct { const void *a, *b; } ip = { (void *)p, (void *)pread };
''')
    subprocess.run(['clang', '-dynamiclib', f'{tmp}/fail.c', '-o', f'{tmp}/fail.dylib'], check=True)
    with open(f'{root}/a.iso', 'rb') as f: f.seek(510 * SEC); m = f.read(SEC)
    def scan(at=None):
        env = dict(os.environ, **({'DYLD_INSERT_LIBRARIES': f'{tmp}/fail.dylib', 'FAILAT': str(at)} if at else {}))
        return subprocess.run([TOOL, 'library', idx, root], env=env, capture_output=True, text=True).stdout
    def expect(what, out, *want): bad.extend(f'{what}: missing {w!r} in\n{out}' for w in want if w not in out)
    expect('area not read', scan(struct.unpack('>I', m[72:76])[0] * SEC), '| Late |', 'Stereo · DSD64')
    expect('area read again', scan(), '| Late |', '5.1 · DSD64')
    os.remove(f'{idx}/index.plist'); os.chmod(f'{root}/a.cue', 0)
    out = scan(); os.chmod(f'{root}/a.cue', 0o644)
    if '| Late |' in out: bad.append('the sheet could be read')
    expect('sheet read again', scan(), '| Late |', 'Nordlys')
    return bad


def damaged(tmp):
    rng = np.random.default_rng(1); bad = []
    bits = rng.integers(0, 2, ((LEAD + TOTAL + TAIL) * FB * 8, 2), np.uint8)
    good = f'{tmp}/d.iso'; image(good, [(b'TWOCHTOC', 2, bits, 0)])
    data = open(good, 'rb').read()
    ref = served(good, f'{tmp}/d')[0]
    def variant(n, b):
        p = f'{tmp}/{n}.iso'
        with open(p, 'wb') as f: f.write(b)
        return served(p, f'{tmp}/{n}')
    # Cut short: silent from there on, and as long as before.
    y, log = variant('cut', data[:len(data) * 2 // 3])
    if y is None or len(y) != len(ref) or 'could not be read' not in log: bad.append('cut short: ' + log[-200:])
    elif not np.array_equal(y[:len(y) // 3], ref[:len(y) // 3]) or np.any(y[-1000:]): bad.append('cut short: wrong sound')
    # A few sectors of garbage: only that spot is lost.
    b = bytearray(data); s = len(b) // SEC // 2 * SEC; put(b, s, rng.bytes(5 * SEC))
    y, log = variant('hole', bytes(b))
    if y is None or len(y) != len(ref): bad.append('garbage: ' + log[-200:])
    elif np.mean(y != ref) > 0.02: bad.append(f'garbage: {np.mean(y != ref):.3f} of the samples differ')
    # Refused with a message, not a crash.
    for n, b in (('empty', b''), ('zeros', bytes(4 << 20)), ('no-audio', data[:550 * SEC])):
        with open(f'{tmp}/{n}.iso', 'wb') as f: f.write(b)
        rc, log = run('info', f'{tmp}/{n}.iso')
        if rc != 1 or 'open failed: ' not in log: bad.append(f'{n}: {rc} {log[-200:]}')
    # Random bytes in the tables of contents: anything but a crash (or a wait without end).
    def wild(i):
        r = np.random.default_rng(i); b = bytearray(data)
        for _ in range(r.integers(1, 12)):
            a = [510 * SEC, 511 * SEC, 544 * SEC, 546 * SEC, 547 * SEC, 549 * SEC][r.integers(6)] + int(r.integers(160 if r.integers(2) else SEC)); b[a] = r.integers(256)
        with open(f'{tmp}/w{i}.iso', 'wb') as f: f.write(b)
        rc, log = run('check', f'{tmp}/w{i}.iso', '-')
        os.remove(f'{tmp}/w{i}.iso')
        return [] if rc in (0, 1) and 'Sanitizer' not in log and 'runtime error' not in log else [f'random {i}: {rc} {log[-300:]}']
    with ThreadPoolExecutor(4) as ex:
        for r in ex.map(wild, range(24)): bad += r
    return bad


def cutshort(tmp):
    """Compressed audio that ends within a frame: silent from the start of that frame on."""
    bits = np.random.default_rng(5).integers(0, 2, ((LEAD + TOTAL + TAIL) * FB * 8, 2), np.uint8); bad = []
    whole = f'{tmp}/c.iso'; image(whole, [(b'TWOCHTOC', 2, bits, 1, range(LEAD + 200, LEAD + 208))])
    data = open(whole, 'rb').read(); ref = served(whole, f'{tmp}/c')[0].reshape(-1, 2)
    starts = np.cumsum([data[s] >> 2 & 7 for s in range(552 * SEC, len(data), SEC)])   # frames begun up to each sector
    first = int(np.searchsorted(starts, LEAD + 203))
    for k in range(6):
        p = f'{tmp}/c{k}.iso'
        with open(p, 'wb') as f: f.write(data[:(552 + first + k) * SEC])
        y, log = served(p, f'{tmp}/c{k}')
        end = (int(starts[first + k - 1]) - 1 - LEAD) * 1176      # the last frame begun is unfinished
        if y is None or len(y) != ref.size: bad.append(f'{k}: ' + log[-200:]); continue
        y = y.reshape(-1, 2)
        if not np.array_equal(y[:end - 40], ref[:end - 40]): bad.append(f'{k}: wrong sound before the cut')
        if np.any(y[end + 40:]): bad.append(f'{k}: sound up to {np.nonzero(y.any(1))[0][-1] - end} samples after the last whole frame')
        if 'could not be read' not in log: bad.append(f'{k}: not logged')
    return bad


def main():
    with tempfile.TemporaryDirectory() as tmp, ThreadPoolExecutor(3) as ex:
        jobs = [('tracks and text', ex.submit(tracks, tmp)), ('cue sheet', ex.submit(sheet, tmp)), ('library', ex.submit(library, tmp)), ('read errors in a scan', ex.submit(unread, tmp)), ('damaged images', ex.submit(damaged, tmp)), ('compressed audio cut short', ex.submit(cutshort, tmp))]
        jobs += [(n, ex.submit(sound, tmp, n.replace(' ', '-'), c, d)) for n, c, d in
                 (('stereo', 2, 0), ('5.0', 5, 0), ('5.1 beside stereo', 6, 0), ('stereo DST', 2, 1), ('5.0 DST', 5, 1))]
        fails = 0
        for n, j in jobs:
            r = j.result(); fails += bool(r)
            print(f'{"FAIL" if r else "ok  "}  {n}' + ''.join(f'\n        {x}' for x in r), flush=True)
    sys.exit(fails > 0)


if __name__ == '__main__': main()
