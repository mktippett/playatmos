#!/usr/bin/env python3
"""Checks how the library finds albums and follows changes (offline, silent, a few seconds).

  tools/librarytest.py [<atmostest>]        default: build/atmostest

Makes a small library of noise in a temporary folder, changes it step by step, and compares what
`atmostest library` lists. Exit status 1 if a check fails. Needs ffmpeg.
"""
import http.server, json, os, plistlib, shutil, subprocess, sys, tempfile, threading, urllib.parse
from concurrent.futures import ThreadPoolExecutor

exe = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'build/atmostest')
failed = 0


def ff(*a):
    subprocess.run(['ffmpeg', '-v', 'error', '-y', *a], check=True)


def make(path, layout='7.1.4', secs=1, rate=48000, bits=None, **tags):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    n = {'7.1.4': 12, '5.1': 6, '5.1(side)': 6, 'stereo': 2}[layout]
    ff('-f', 'lavfi', '-i', f'anoisesrc=r={rate}:d={secs}:a=0.1,pan={layout}|' + '|'.join(f'c{i}=c0' for i in range(n)),
       *(x for k, v in tags.items() for x in ('-metadata', f'{k}={v}')), *(['-sample_fmt', {16: 's16', 24: 's32'}[bits]] if bits else []), '-c:a', {'wv': 'wavpack', 'flac': 'flac', 'wav': 'pcm_s24le'}[path.rsplit('.', 1)[1]], path)


def picture(path, color, size=900):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    ff('-f', 'lavfi', '-i', f'color={color}:s={size}x{size}', '-frames:v', '1', path)


def film(path, secs=20, src='testsrc2=s=640x360:r=24', *more):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    ff('-f', 'lavfi', '-i', f'{src}:d={secs}', '-f', 'lavfi', '-i', f'sine=300:r=48000:d={secs}', *more, '-c:v', 'libx264', '-g', '24', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p', '-c:a', 'ac3', path)


def scan(idx, arg='', search='', order=0, kind='library', down=0, arg0='/'):
    r = subprocess.run([exe, kind, idx, arg, search, str(order), str(down)], capture_output=True, text=True, timeout=60)
    if r.returncode:
        sys.exit(f'atmostest failed ({r.returncode}): {r.stderr[-500:]}')
    d = dict(known=0, albums=[], roots=[], problems=[], starts={}, composers={}, names={}, facts={}, booklets=[], composed={}, versions={}, found=[], marked=[], raw=r.stdout)
    for line in r.stdout.splitlines():
        kind, _, rest = line.partition(' ')
        if kind == 'known':
            d['known'] = int(rest)
        if kind == 'album':
            d['albums'].append(rest.split(' | '))
        if kind == 'starts':
            p, _, times = rest.partition(' | ')
            d['starts'][p] = [float(x) for x in times.split()]
        if kind == 'composers':
            p, names, album = rest.split(' | ')
            d['composers'][os.path.basename(p)] = (names, album)
        if kind == 'names':
            title, _, links = rest.partition(' | ')
            d['names'][title] = links
        if kind == 'composed':
            title, _, links = rest.partition(' | ')
            d['composed'][title] = links
        if kind == 'facts':
            title, label, links = rest.split(' | ')
            d['facts'][title] = (label, links)
        if kind == 'booklet':
            d['booklets'].append(tuple(os.path.relpath(x, arg0) for x in rest.split(' | ')))
        if kind == 'version':
            shown, p, *more = rest.split(' | ')
            d['versions'].setdefault(shown, []).append((os.path.relpath(p, arg0), *more))
        if kind in ('found', 'marked'):
            d[kind].append(rest)
        if kind == 'root':
            d['roots'].append(rest)
        if kind == 'problem':
            d['problems'].append(rest)
    d['titles'] = [a[1] for a in d['albums']]
    return d


def check(what, got, want):
    global failed
    ok = got == want
    failed += not ok
    print(('ok    ' if ok else 'FAIL  ') + what + ('' if ok else f'\n        got  {got!r}\n        want {want!r}'))


with tempfile.TemporaryDirectory(prefix='librarytest') as t:
    t = os.path.realpath(t)
    lib, idx, covers = f'{t}/lib', f'{t}/idx', f'{t}/idx/covers'
    one, two = f'{lib}/a/Zoë - One (1990)', f'{lib}/The Abe - Two (1980)'
    make(f'{one}/One.wv', secs=2, artist='wrong', album='wrong')
    with open(f'{one}/One.cue', 'w') as f:
        f.write('REM DATE 1991\nPERFORMER "Zoë"\nTITLE "One"\nFILE "One.wv" WAVE\n  TRACK 01 AUDIO\n    TITLE "Été"\n    INDEX 01 00:00:00\n'
                '  TRACK 02 AUDIO\n    TITLE "Hiver"\n    INDEX 01 00:01:00\n')
    picture(f'{one}/Cover.jpg', 'red')
    for n in (1, 2, 3):
        make(f'{two}/{n}.wv', artist='The Abe', album='Two', title=f'Part {n}', track=n)
    make(f'{lib}/c/Plain.wv')
    make(f'{lib}/five/x.wv', layout='5.1', album='Five')
    make(f'{lib}/pair/A.wv', album='Pair A', artist='M')      # two albums in one folder
    make(f'{lib}/pair/B.wv', album='Pair B', artist='M')
    for x in 'AB':
        with open(f'{lib}/pair/{x}.cue', 'w') as f:
            f.write(f'TITLE "Pair {x}"\nPERFORMER "M"\nFILE "{x}.wv" WAVE\n  TRACK 01 AUDIO\n    TITLE "T"\n    INDEX 01 00:00:00\n')
    os.makedirs(f'{lib}/bad')
    with open(f'{lib}/bad/bad.wv', 'w') as f:
        f.write('not a WavPack file')
    os.symlink(lib, f'{lib}/loop')
    old = 1.6e9
    for i, p in enumerate((f'{two}/1.wv', f'{two}/2.wv', f'{two}/3.wv', f'{one}/One.wv')):
        os.utime(p, (old + i, old + i))

    everything = ['Five', 'Plain', 'Two', 'Pair A', 'Pair B', 'One']      # by artist, without one first, "The" ignored
    s = scan(idx, lib)
    check('finds the albums', s['titles'], everything)
    check('cue sheet before tags, cover, lengths', [a[:6] for a in s['albums'] if a[1] in ('One', 'Two')],
          [['The Abe', 'Two', '1980', '3', '3.0', '-'], ['Zoë', 'One', '1991', '2', '2.0', 'cover']])
    check('unreadable file reported', [p.split(':')[0] for p in s['problems']], ['bad.wv'])
    check('order: album', scan(idx, order=1)['titles'], ['Five', 'One', 'Pair A', 'Pair B', 'Plain', 'Two'])
    check('order: year, unknown last', scan(idx, order=2)['titles'][:2], ['Two', 'One'])
    check('order: newest first', scan(idx, order=3, down=1)['titles'][-2:], ['One', 'Two'])
    check('order: oldest first', scan(idx, order=3)['titles'][:2], ['Two', 'One'])
    check('order: album, descending', scan(idx, order=1, down=1)['titles'], ['Two', 'Plain', 'Pair B', 'Pair A', 'One', 'Five'])
    years = [a[2] for a in scan(idx, order=2, down=1)['albums']]
    check('order: year, descending, unknown still last', years, sorted((y for y in years if y != '-'), reverse=True) + ['-'] * years.count('-'))
    up, dn = ([(a[0], a[1]) for a in scan(idx, order=0, down=d)['albums']] for d in (0, 1))
    check('order: artist, descending, their albums as before', [x for x in dn if x[0] == 'M'], [x for x in up if x[0] == 'M'])
    check('order: artist, descending', [a for a, _ in dn], [a for a, _ in up][::-1])
    check('search: track and artist, no accents', scan(idx, search='ete zoe')['titles'], ['One'])
    for q, titles, found in (('hiv', ['One'], ['Hiver']), ('iver', [], []), ('two part', ['Two'], ['Part 1', 'Part 2', 'Part 3']), ('one', ['One'], []),
                             ('part-2', ['Two'], ['Part 2']), ("p'art", ['Two'], ['Part 1', 'Part 2', 'Part 3']), ('7.1.4 abe', ['Two'], []), ('7.1.2', [], []),
                             ('ete hiver', ['One'], ['Été', 'Hiver']), ('  -  ', everything, [])):
        s = scan(idx, search=q)
        check(f'search: {q!r}', (s['titles'], s['found']), (titles, found))
    # Every track fits by itself: found by them, but marking all would say nothing.
    s = scan(idx, search='part')
    check('search: all tracks fit, none marked', (s['titles'], s['found'], s['marked']), (['Two'], ['Part 1', 'Part 2', 'Part 3'], []))
    # A track named like its album: marked on the page, but not what the album was found by.
    make(f'{t}/song/Song.wv', secs=2, artist='Q', album='Song')
    with open(f'{t}/song/Song.cue', 'w') as f:
        f.write('PERFORMER "Q"\nTITLE "Song"\nFILE "Song.wv" WAVE\n  TRACK 01 AUDIO\n    TITLE "First"\n    INDEX 01 00:00:00\n'
                '  TRACK 02 AUDIO\n    TITLE "Song"\n    INDEX 01 00:01:00\n')
    s = scan(f'{t}/idx_song', f'{t}/song', search='song')
    check('search: track named like its album', (s['found'], s['marked']), ([], ['Song']))
    # The album artist comes first for one file, too; tracks of different years take the folder's.
    make(f'{t}/who/File/File.wv', artist='Solo', album_artist='Band', album='File')
    make(f'{t}/who/File2/File2.wv', artist='Solo', album='File2')
    with open(f'{t}/who/File2/File2.cue', 'w') as f:
        f.write('PERFORMER "Sheet"\nTITLE "File2"\nFILE "File2.wv" WAVE\n  TRACK 01 AUDIO\n    TITLE "T"\n    INDEX 01 00:00:00\n')
    for d in ('Hits (2005)', 'Hits'):
        for n in (1, 2):
            make(f'{t}/who/{d}/{n}.wv', artist='Solo', album_artist='Band', album=d, track=n, date=1970 + n)
    check('album artist first, year of the folder', sorted(a[:3] for a in scan(f'{t}/idx_who', f'{t}/who')['albums']),
          [['Band', 'File', '-'], ['Band', 'Hits', '-'], ['Band', 'Hits (2005)', '2005'], ['Sheet', 'File2', '-']])
    # The same tags under the names that FFmpeg leaves as they are in WavPack.
    g, gi = f'{t}/tagnames', f'{t}/idx_tagnames'
    for ext in ('wv', 'flac'):
        for d, names in dict(joined=('ALBUMARTIST', 'TRACKNUMBER', 'DISCNUMBER'), spaced=('Album Artist', 'Track', 'Disc')).items():
            for n, (disc, track) in enumerate(((2, 1), (1, 2), (1, 1))):
                make(f'{g}/{ext}-{d}/{n}.{ext}', 'stereo', title=f'{disc}-{track}', artist=f'Solo {n}', album=f'{ext} {d}', **dict(zip(names, ('Band', track, disc))))
    make(f'{g}/one/one.wv', 'stereo', artist='Solo', album='one', ALBUMARTIST='Band')
    want = {n: ['Band', x] for n, x in [(f'{e} {d}', ['1-1', '1-2', '2-1']) for e in ('wv', 'flac') for d in ('joined', 'spaced')] + [('one', [])]}

    def tagged():
        with open(f'{gi}/index.plist', 'rb') as f:
            return {a['title']: [a['artist'], a['tracks']] for a in plistlib.load(f)['albums']}
    scan(gi, g)
    check('names of tags', tagged(), want)
    with open(f'{gi}/index.plist', 'rb') as f:
        d = plistlib.load(f)
    for a in d['albums']:   # an index from before
        a.pop('allTagNames', None)
        a['artist'] = 'Various Artists' if a['tracks'] else 'Solo'
    with open(f'{gi}/index.plist', 'wb') as f:
        plistlib.dump(d, f, fmt=plistlib.FMT_BINARY)
    scan(gi)
    check('names of tags: older index', tagged(), want)
    # Labels: which tag counts, names separated by ";" or " / ", capitals ignored, one for all tracks or discs, cue sheet before tags.
    g, gi = f'{t}/labels', f'{t}/idx_labels'
    for d, tags in dict(A=dict(label='Nordlys', publisher='A Shop'), B=dict(organization='NORDLYS'), C=dict(publisher='Alto;Nordlys / Old Oak'), D=dict(label=' ', publisher='Nordlys Records')).items():
        make(f'{g}/{d}/1.flac', 'stereo', album=d, date=1984 if d < 'C' else 1985, **tags)
    make(f'{g}/W/1.wv', 'stereo', album='W', LABEL='AC/DC Discs')
    for n, l in enumerate(({}, dict(label='Alto'), dict(label='alto'), dict(label='Old Oak;Alto'))):
        make(f'{g}/Mix/{n}.flac', 'stereo', album='Mix', track=n + 1, **l)
    for n, l in enumerate(('Alto', 'Nordlys')):
        make(f'{g}/Set/disc{n + 1}/1.flac', 'stereo', album='Set', label=l, date=1984 + n)
    make(f'{g}/Cue/a.wv', 'stereo', album='x', label='Wrong')
    with open(f'{g}/Cue/a.cue', 'w') as f:
        f.write('REM LABEL "Alto"\nTITLE "Cue"\nFILE "a.wv" WAVE\n  TRACK 01 AUDIO\n    TITLE "T"\n    REM LABEL Track\n    INDEX 01 00:00:00\n')
    make(f'{g}/None/1.flac', 'stereo', album='None')
    want = {'A': ('Nordlys', '1984 (2) + Nordlys (4)'), 'B': ('NORDLYS', '1984 (2) + NORDLYS (4)'), 'C': ('Alto; Nordlys; Old Oak', '1985 (2) + Alto (4) + Nordlys (4) + Old Oak (2)'),
            'D': ('Nordlys Records', '1985 (2) + Nordlys Records (1)'), 'W': ('AC/DC Discs', 'AC/DC Discs (1)'), 'Mix': ('Alto; Old Oak', 'Alto (4) + Old Oak (2)'),
            'Set': ('Alto; Nordlys', 'Alto (4) + Nordlys (4)'), 'Cue': ('Alto', 'Alto (4)'), 'None': ('-', '')}
    check('labels and years', scan(gi, g)['facts'], want)
    check('search: label', sorted(scan(gi, search='nordlys 1984')['titles']), ['A', 'B'])
    with open(f'{gi}/index.plist', 'rb') as f:
        d = plistlib.load(f)
    check('labels: kept, also if there is none', [a['title'] for a in d['albums'] if 'label' not in a], [])
    for a in d['albums']:   # an index from before
        del a['label']
    with open(f'{gi}/index.plist', 'wb') as f:
        plistlib.dump(d, f, fmt=plistlib.FMT_BINARY)
    check('labels: older index', scan(gi)['facts'], want)
    # Booklets: by name, in the album's folder or a set's; found also when added after the scan.
    g, gi = f'{t}/booklets', f'{t}/idx_booklets'
    for d in ('One', 'None', 'Set/Disc 1', 'Set/Disc 2', 'Lone/Disc 1'):
        make(f'{g}/{d}/1.flac', 'stereo', album=d.split('/')[0])
    scan(gi, g)
    for p in ('One/BIS-1_Booklet.PDF', 'One/inlay.pdf', 'One/booklet.jpg', 'One/._booklet.pdf', 'None/inlay.pdf', 'None/Artwork/booklet.pdf', 'Set/booklet.pdf', 'Set/Disc 2/booklet 10.pdf', 'Set/Disc 2/booklet 9.pdf', 'Lone/booklet.pdf'):
        os.makedirs(os.path.dirname(f'{g}/{p}'), exist_ok=True)
        open(f'{g}/{p}', 'w').close()
    check('booklets', sorted(x[1] for x in scan(gi, arg0=g)['booklets']), ['Lone/booklet.pdf', 'One/BIS-1_Booklet.PDF', 'Set/Disc 2/booklet 10.pdf', 'Set/Disc 2/booklet 9.pdf', 'Set/booklet.pdf'])
    check('booklets: order in a set', [x[1] for x in scan(gi, arg0=g)['booklets'] if x[1].startswith('Set')], ['Set/booklet.pdf', 'Set/Disc 2/booklet 9.pdf', 'Set/Disc 2/booklet 10.pdf'])
    check('index remembered', scan(idx)['known'], 6)
    check('folder within a folder', 'already there' in scan(idx, f'{lib}/a')['raw'], True)

    thumb = os.listdir(covers)
    picture(f'{one}/Cover.jpg', 'blue')
    # When tracks start; an index from before that was kept is completed without losing anything.
    s = scan(idx)
    want = {f'{one}/One.wv': [0, 1], two: [0, 1, 2]}
    check('starts of tracks: cue sheet, folder', {p: s['starts'].get(p) for p in want}, want)
    with open(f'{idx}/index.plist', 'rb') as f:
        d = plistlib.load(f)
    for a in d['albums']:
        a.pop('starts', None)
    with open(f'{idx}/index.plist', 'wb') as f:
        plistlib.dump(d, f, fmt=plistlib.FMT_BINARY)
    n = scan(idx)
    check('starts of tracks: older index', (n['starts'], n['albums'], n['known']), (s['starts'], s['albums'], len(d['albums'])))

    s = scan(idx)
    check('new cover replaces the old copy', (len(os.listdir(covers)), os.listdir(covers) != thumb), (1, True))
    os.remove(f'{covers}/{os.listdir(covers)[0]}')
    scan(idx)
    check('lost copy made again', len(os.listdir(covers)), 1)

    shutil.move(f'{lib}/c', f'{t}/c')
    check('removed album goes', scan(idx)['titles'], [x for x in everything if x != 'Plain'])
    os.chmod(f'{lib}/a', 0)
    s = scan(idx)
    os.chmod(f'{lib}/a', 0o755)
    check('unreadable folder: its album stays', s['titles'], [x for x in everything if x != 'Plain'])
    os.rename(lib, f'{t}/away')
    s = scan(idx)
    check('share gone: albums stay, marked', (s['titles'], all(a[8].endswith(' offline') for a in s['albums'])), ([x for x in everything if x != 'Plain'], True))
    os.mkdir(lib)
    check('empty mount point: albums stay', scan(idx)['titles'], [x for x in everything if x != 'Plain'])
    os.rmdir(lib)
    os.rename(f'{t}/away', lib)
    s = scan(idx)
    check('share back', (s['titles'], s['roots']), ([x for x in everything if x != 'Plain'], [lib]))
    check('larger folder replaces the one in it', scan(idx, t)['roots'], [t])
    s = scan(idx, f'-{t}')
    check('folder removed: albums and covers go', (s['titles'], s['roots'], os.listdir(covers)), ([], [], []))
    check('files untouched', os.path.exists(f'{one}/One.wv'), True)
    with open(f'{idx}/index.plist', 'w') as f:
        f.write('garbage')
    check('damaged index: starts empty', scan(idx)['known'], 0)

    sets = f'{t}/sets'
    for d in (1, 2, 10):
        make(f'{sets}/Box/disc{d}/01.wav', album='Box', artist='Q ', title=f'From {d}', track=1)
        make(f'{sets}/Box/disc{d}/02.wav', album='Box', artist='Q ', title='Last', track=2)
    for d in ('00', '02'):      # numbers only, different albums
        make(f'{sets}/Two/{d}/1.wav', album=f'Album {d}', artist='R')
    make(f'{sets}/Both/a.wv', album='Both', artist='S')
    make(f'{sets}/Both/a.wav', album='Both', artist='S')
    make(f'{sets}/Low/a.wav', layout='5.1', album='Low')
    s = scan(f'{t}/idx2', sets)
    check('WAV, disc sets', [(a[0], a[1], a[3], a[7]) for a in s['albums']],
          [('-', 'Low', '0', '1'), ('Q', 'Box', '6', '3'), ('R', 'Album 00', '0', '1'), ('R', 'Album 02', '0', '1'), ('S', 'Both', '0', '1')])
    check('WavPack rather than the same in WAV', s['albums'][4][8].endswith('a.wv'), True)
    shutil.rmtree(f'{sets}/Box/disc2')
    check('a disc removed', [a[7] for a in scan(f'{t}/idx2')['albums']][1], '2')

    # Every format that plays; the surrounds may be labeled either way within an album; FLACs with a cover in the file have a second stream.
    m, mi = f'{t}/formats', f'{t}/idx_formats'
    picture(f'{t}/red.jpg', 'red')
    for n in (1, 2):
        make(f'{m}/flac/{n}.flac', layout=('5.1', '5.1(side)')[n - 1], title=f'F{n}', album='Flac', artist='A', track=n)
        ff('-i', f'{m}/flac/{n}.flac', '-i', f'{t}/red.jpg', '-map', '0', '-map', '1', '-c', 'copy', '-disposition:v', 'attached_pic', f'{t}/x.flac')
        shutil.move(f'{t}/x.flac', f'{m}/flac/{n}.flac')
        make(f'{m}/both/{n}.flac', layout='stereo', title=f'S{n}', album='Both', artist='B', track=n)
        make(f'{m}/mixed/{n}.flac', layout=('5.1', 'stereo')[n - 1], album='Mixed')
    for n, (rate, layout) in enumerate(((44100, '5.1'), (96000, '5.1'), (96000, 'stereo')), 1):   # but numbered, and of one album
        make(f'{m}/rates/{n}.flac', layout=layout, rate=rate, bits=24, title=f'R{n}', album='Rates', artist='E', track=n)
    make(f'{m}/both/1.wav', layout='stereo', album='Both')   # fewer: a leftover
    make(f'{m}/high/1.wv', album='High', artist='C')
    for n in (1, 2, 3):   # the tracks, not the one file of another type
        make(f'{m}/stray/{n}.flac', layout='stereo', title=f'X{n}', album='Stray', artist='D', track=n)
    make(f'{m}/stray/bonus.wv', layout='stereo', album='Bonus', artist='D')
    os.makedirs(f'{m}/locked')
    os.chmod(f'{m}/locked', 0)
    s = scan(mi, m)
    check('formats', [(a[1], a[3], a[4], a[5], a[6]) for a in s['albums']],
          [('Flac', '2', '2.0', 'cover', '5.1 · 48 kHz'), ('Both', '2', '2.0', '-', 'Stereo · 48 kHz'), ('High', '0', '1.0', '-', '7.1.4 · 48 kHz'), ('Stray', '3', '3.0', '-', 'Stereo · 48 kHz'), ('Rates', '3', '3.0', '-', '5.1 and Stereo · 44.1 and 96 kHz')])
    check('formats: starts of tracks in several rates', s['starts'][f'{m}/rates'], [0, 1, 2])
    check('formats: problems', sorted(p.split(' (')[0] for p in s['problems']),
          ["locked: the folder can't be read", "mixed: 5.1 at 48 kHz and Stereo at 48 kHz can't be played as one album"])
    os.chmod(f'{m}/locked', 0o755)
    # One rate in two layouts: the average by length must be that rate, also where the sum ends just below it.
    a, b, c = next((a, b, c) for a in range(1, 6) for b in range(1, 6) for c in range(1, 6) if a / (a + b + c) * 96000 + b / (a + b + c) * 96000 + c / (a + b + c) * 96000 < 96000)   # not sum(), which corrects rounding
    for n, secs in enumerate((a, b, c), 1):
        make(f'{t}/rate/1/{n}.flac', layout=('stereo', '5.1')[n % 2], secs=secs, rate=96000, bits=24, album='Rate', track=n)
    scan(f'{t}/idx_rate', f'{t}/rate')
    with open(f'{t}/idx_rate/index.plist', 'rb') as f:
        check('formats: average rate', [x['rate'] for x in plistlib.load(f)['albums']], [96000])
    check('formats: search', scan(mi, search='7.1.4')['titles'], ['High'])
    os.makedirs(f'{t}/empty/sub')
    check('folder without albums is reported', scan(f'{t}/idx_empty', f'{t}/empty')['problems'], [f'{t}/empty: no albums found'])

    # A picture in the files (red) and one beside them (blue): the one with a usual name wins, unless it is smaller.
    w, wi = f'{t}/both-covers', f'{t}/idx_both-covers'
    beside = dict(none=(), same=('Cover.jpg', 900), larger=('FRONT.png', 1200), small=('folder.jpg', 100), other=('The front.jpg', 1200), scans=('Scans/cover.jpg', 1200), broken=('cover.jpg', 0))
    for name, p in beside.items():
        make(f'{t}/y.flac', layout='stereo', title='T', album=name, artist='A', track=1)
        os.makedirs(f'{w}/{name}')
        for n in (1, 2):
            ff('-i', f'{t}/y.flac', '-i', f'{t}/red.jpg', '-map', '0', '-map', '1', '-c', 'copy', '-metadata', f'track={n}', '-disposition:v', 'attached_pic', f'{w}/{name}/{n}.flac')
        if p and p[1]:
            picture(f'{w}/{name}/{p[0]}', 'blue', p[1])
        elif p:
            with open(f'{w}/{name}/{p[0]}', 'wb') as f:
                f.write(b'\xff\xd8\xff no image')

    def entries(change=None):
        with open(f'{wi}/index.plist', 'rb') as f:
            d = plistlib.load(f)
        if change:
            for a in d['albums']:
                change(a)
            with open(f'{wi}/index.plist', 'wb') as f:
                plistlib.dump(d, f, fmt=plistlib.FMT_BINARY)
        return {a['title']: a for a in d['albums']}

    def color(path):
        r, _, b = subprocess.run(['ffmpeg', '-v', 'error', '-i', path, '-vf', 'scale=1:1', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'], capture_output=True).stdout
        return 'red' if r > b else 'blue'
    want = {n: 'blue' if n in ('same', 'larger') else 'red' for n in beside}
    scan(wi, w)
    check('cover beside or in the files', {n: color(a['thumb']) for n, a in entries().items()}, want)
    info = lambda p: [x.split(None, 1)[1] for x in subprocess.run([exe, 'info', p], capture_output=True, text=True).stdout.splitlines() if x.startswith('Cover ') and '(from folder)' in x]
    check('cover beside or in the files: the player', {n: info(f'{w}/{n}') for n in beside}, {n: [f'{beside[n][0]} (from folder)'] if c == 'blue' else [] for n, c in want.items()})
    picture(f'{w}/none/cover.bmp', 'blue', 1200)   # a type that is rarely used, added and then replaced
    scan(wi)
    first = entries()['none']['thumb']
    shown = color(first)
    picture(f'{w}/none/cover.bmp', 'blue', 1300)
    scan(wi)
    check('cover beside or in the files: added later', (shown, entries()['none']['thumb'] != first), ('blue', True))
    os.remove(f'{w}/none/cover.bmp')
    scan(wi)
    check('cover beside or in the files: removed', color(entries()['none']['thumb']), 'red')
    old = {n: a['thumb'] for n, a in entries().items()}   # an index from before: only albums with such an image are read again

    def before(a):
        a.pop('namedCover')
        a['thumb'] = f'{wi}/covers/{a["title"]}.jpg'
        shutil.copy(f'{t}/red.jpg', a['thumb'])
    entries(before)
    scan(wi)
    now = entries()
    check('cover beside or in the files: older index', ({n: color(a['thumb']) for n, a in now.items()}, sorted(n for n, a in now.items() if a['thumb'] == old[n])), (want, ['broken', 'larger', 'same', 'small']))
    film(f'{t}/v/film.mp4', 2)
    picture(f'{t}/v2/cover.jpg', 'blue', 1200)
    ff('-i', f'{t}/v/film.mp4', '-i', f'{t}/red.jpg', '-map', '0', '-map', '1', '-c', 'copy', '-disposition:v:1', 'attached_pic', f'{t}/v2/film.mp4')
    check('cover in a film stays', info(f'{t}/v2/film.mp4'), [])

    # Links on composers: only names all tracks share; both forms of a name; which tracks are marked; nobody for "Traditional".
    g, gi = f'{t}/composed', f'{t}/idx_composed'
    for name, *who in (('A', 'Ada Bell', 'Ada Bell'), ('B', 'Bell, Ada (1801-1870)', 'Cy Fox;Bell, Ada', None), ('C', 'Cy Fox; Ada Bell'), ('D', 'Traditional', 'Traditional'),
                       ('E', 'Cy Fox;Traditional'), ('F', 'Dot Lee, Eve Low', 'Dot Lee, Eve Low'), ('G', 'Adam Bell')):
        for n, w in enumerate(who, 1):
            make(f'{g}/{name}/{n}.wv', title=f'{name}{n}', album=name, artist='P', track=n, **({'composer': w} if w else {}))
    for d, w in ((1, 'Cy Fox'), (2, 'Ada Bell')):
        for n in (1, 2):
            make(f'{g}/Set/disc{d}/{n}.wv', title=f'S{d}{n}', album='Set', artist='P', track=n, composer=w)
    for d in (1, 2):
        make(f'{g}/Same/disc{d}/1.wv', title=f'S{d}', album='Same', artist='P', track=1, composer='Ada Bell')
    make(f'{g}/List/List.wv', secs=2, composer='Ada Bell; Gus Orr')
    with open(f'{g}/List/List.cue', 'w') as f:
        f.write('PERFORMER "P"\nTITLE "List"\nFILE "List.wv" WAVE\n  TRACK 01 AUDIO\n    TITLE "T1"\n    INDEX 01 00:00:00\n  TRACK 02 AUDIO\n    TITLE "T2"\n    INDEX 01 00:01:00\n')
    ada, cy = 'Ada Bell (A, B [1 2], C, List, Same, Set [3 4])', 'Cy Fox (B [2], C, E, Set [1 2])'
    check('links on composers', scan(gi, g)['composed'], {'A': ada, 'B': '', 'C': f'{cy} + {ada}', 'D': '', 'E': cy, 'F': 'Dot Lee, Eve Low (F)', 'G': 'Adam Bell (G)',
                                                       'Set': '', 'Same': ada, 'List': ''})

    # Composers: of each track, of all, or names that only the album has.
    c, ci = f'{t}/composers', f'{t}/idx_composers'
    for n, (title, who) in enumerate((('Trio: I. Allegro', 'Ada Bell (1801-1870)'), ('Trio: II. Largo', 'Ada Bell (1801-1870)'),
                                      ('Song', 'Zoë Ray; Cy Fox'), ('Air', 'Anonymous (Sigr. Opus)')), 1):
        make(f'{c}/mixed/{n}.wv', title=title, composer=who, album='Mixed', artist='P', track=n)
    make(f'{c}/none/1.wv', title='X', album='None', artist='P', track=1)
    make(f'{c}/none/2.wv', title='Y', album='None', artist='P', track=2)
    picture(f'{c}/none/Cover.jpg', 'red')
    for name, tag, cue in (('one', 'Ada Bell (b. 1977)', ('', '')), ('list', 'Ada Bell; Cy Fox', ('', '')), ('sheet', 'Ada Bell; Cy Fox', ('Cy Fox', 'Ada Bell'))):
        make(f'{c}/{name}/{name}.wv', secs=2, composer=tag)
        with open(f'{c}/{name}/{name}.cue', 'w') as f:
            f.write(f'PERFORMER "P"\nTITLE "{name}"\nFILE "{name}.wv" WAVE\n' + ''.join(
                f'  TRACK 0{i + 1} AUDIO\n    TITLE "T{i + 1}"\n' + (f'    SONGWRITER "{w}"\n' if w else '') + f'    INDEX 01 00:0{i}:00\n' for i, w in enumerate(cue)))
    for d, who in ((1, 'Ada Bell'), (2, 'Cy Fox')):
        for n in (1, 2):
            make(f'{c}/Set/disc{d}/{n}.wv', title=f'D{d} T{n}', composer=who, album='Set', artist='P', track=n)
    for n, who in ((1, 'Ada Bell'), (2, None), (3, None), (4, 'Wrong')):   # named in album.txt
        make(f'{c}/text/{n}.wv', title=f'X{n}', album='Text', artist='P', track=n, **({'composer': who} if who else {}))
    with open(f'{c}/text/album.txt', 'w') as f:
        f.write('# COMPOSER.01=No\r\nGENRE=Classical\r\nCOMPOSER=Dot Lee\r\nCOMPOSER.03-04=Cy Fox (b. 1950); Ada Bell\r\nCOMPOSER.09=Nobody\r\n01 COMPOSER=No\r\n')
    for n in (1, 2, 3):   # atmos2wav's numbers count chapters, and it left out the first two
        make(f'{c}/stubs/{n}.wv', title=f'S{n}', album='Stubs', artist='P', track=n)
    with open(f'{c}/stubs/album.txt', 'w') as f:
        f.write('COMPOSER.03-04=Eve Low\r\nCOMPOSER.05=Gus Orr\r\n01 -\r\n02 -\r\n03 S1\r\n04 S2\r\n05 S3\r\n06 -\r\n')
    s = scan(ci, c)
    want = {'mixed': ('Ada Bell/Ada Bell/Zoë Ray, Cy Fox/Anonymous (Sigr. Opus)', '-'), 'none': ('', '-'), 'one.wv': ('Ada Bell/Ada Bell', '-'),
            'list.wv': ('', 'Ada Bell, Cy Fox'), 'sheet.wv': ('Cy Fox/Ada Bell', '-'), 'text': ('Ada Bell/Dot Lee/Cy Fox, Ada Bell/Cy Fox, Ada Bell', '-'), 'stubs': ('Eve Low/Eve Low/Gus Orr', '-'),
            'disc1': ('Ada Bell/Ada Bell', '-'), 'disc2': ('Cy Fox/Cy Fox', '-')}
    check('composers: tags, cue sheet, album only', s['composers'], want)
    for q, titles, marked in (('bell', ['list', 'Mixed', 'one', 'Set', 'sheet', 'Text'], ['Trio: I. Allegro', 'Trio: II. Largo', 'D1 T1', 'D1 T2', 'T2', 'X1', 'X3', 'X4']),
                              ('zoe fox', ['Mixed'], ['Song']), ('bell largo', ['Mixed'], ['Trio: II. Largo'])):
        r = scan(ci, search=q)
        check(f'composers: search {q!r}', (sorted(r['titles'], key=str.lower), sorted(r['marked'])), (titles, sorted(marked)))
    stamp = lambda: {x: os.stat(f'{ci}/covers/{x}').st_mtime_ns for x in os.listdir(f'{ci}/covers')}   # written when an album is read
    was = stamp()
    scan(ci)
    check('composers: an album without any is not read again', (len(was), stamp()), (1, was))
    with open(f'{ci}/index.plist', 'rb') as f:
        d = plistlib.load(f)
    for a in d['albums']:
        a.pop('composers', None), a.pop('composer', None)
    with open(f'{ci}/index.plist', 'wb') as f:
        plistlib.dump(d, f, fmt=plistlib.FMT_BINARY)
    n = scan(ci)
    check('composers: older index', (n['composers'], n['albums'], stamp() != was), (want, s['albums'], True))
    with open(f'{c}/text/album.txt', 'w') as f:
        f.write('COMPOSER=Ada Bell; Cy Fox\n')   # a list: doesn't say who wrote which
    check('composers: album.txt changed', scan(ci)['composers']['text'], ('Ada Bell///Wrong', '-'))

    # Names in the artist that can be clicked, and how many albums each shows.
    n, ni = f'{t}/names', f'{t}/idx_names'
    tags = dict(A='Ada Bell;Norse Orchestra', B='Bell, Ada', C='Norse Orchestra, Zoë Ray', D='Ray, Zoe;Fox, Cy', E='Salt, Fog & Rain', F='Tom Low & The Pips', G='Tom Low',
                H='Choir of the Hill, Oxbridge, Eve Orr', I='Choir of the Hill, Oxbridge;Gus Lee', J='Various Artists', K='Meta4;Eve Orr', L='Meta4, Dot Lee', M='Duo Alt/Neu',
                N='Hill Band / Orr / Lee', O='Una Voss, soprano, Max Dorn, conductor', P='Pia Holm, conductor', Q='Norse Orchestra, The', R='!!!', T='lowcase5', U='Kas & lowcase5', V='lowcase', W='Uma Kay ;Ned Poe', X='Ivo Rae, Jo Tam')
    for title, artist in tags.items():
        make(f'{n}/{title}/1.wv', artist=artist, album=title)
    make(f'{n}/S/1.wv', album='S')
    check('names', scan(ni, n)['names'], dict(
        A='Ada Bell (2) + Norse Orchestra (3)', B='Bell, Ada (2)', C='Norse Orchestra (3) + Zoë Ray (2)', D='Ray, Zoe (2) + Fox, Cy (1)',
        E='Salt, Fog & Rain (1)', F='Tom Low (2) + The Pips (1)', G='Tom Low (2)', H='Choir of the Hill, Oxbridge (2) + Eve Orr (2)',
        I='Choir of the Hill, Oxbridge (2) + Gus Lee (1)', J='', K='Meta4 (2) + Eve Orr (2)', L='Meta4 (2) + Dot Lee (1)', M='Duo Alt/Neu (1)',
        N='Hill Band (1) + Orr (1) + Lee (1)', O='Una Voss (1) + Max Dorn (1)', P='Pia Holm (1)', Q='Norse Orchestra, The (3)', R='!!! (1)', S='', T='lowcase5 (2)', U='Kas (1) + lowcase5 (2)', V='lowcase (1)',
        W='Uma Kay (1) + Ned Poe (1)', X='Ivo Rae, Jo Tam (1)'))   # never without each other: one link only if ";" isn't between them
    artist = lambda s, title: next(a[0] for a in s['albums'] if a[1] == title)
    s = scan(ni)
    check('names: a space after ";"', (artist(s, 'A'), artist(s, 'W')), ('Ada Bell; Norse Orchestra', 'Uma Kay; Ned Poe'))
    with open(f'{ni}/index.plist', 'rb') as f:
        d = plistlib.load(f)
    for a in d['albums']:
        if a['title'] == 'W': a['artist'] = 'Uma Kay;Ned Poe'
    with open(f'{ni}/index.plist', 'wb') as f:
        plistlib.dump(d, f, fmt=plistlib.FMT_BINARY)
    check('names: a space also with an older index', artist(scan(ni), 'W'), 'Uma Kay; Ned Poe')

    # Versions of an album: one of them is listed, the others with it.
    v, vi = f'{t}/versions', f'{t}/idx_versions'
    jobs = []

    def album(name, layout='stereo', secs=1, n=2, ext='flac', title='Same', artist='Ada Bell', **more):
        for k in range(1, n + 1):
            jobs.append((f'{v}/{name}/{k}.{ext}', layout, secs, dict(more, album=title, artist=artist, title=f'T{k}', track=k)))
    album('stereo')
    album('six', '5.1', artist='Norse Orchestra;Bell, Ada', title='SAME!')   # one name in common, written otherwise
    album('six-hi', '5.1', rate=96000, bits=16)
    album('six-hi24', '5.1', rate=96000, bits=24, year='1999')
    album('twelve', '7.1.4', ext='wv')
    album('three', n=3)                              # another number of tracks
    album('long', secs=22)                           # 44 s in all, 42 more
    album('near', secs=20, title='Near')
    album('near2', title='Near')                     # 38 s less
    album('other', artist='Cy Fox')                  # nobody in common
    album('va1', title='Mix', artist='Various Artists')
    album('va2', '5.1', title='Mix', artist='Various')
    album('va3', title='Mix', artist='Dot Lee')
    album('Set/disc1', title='Set')                  # alike, but a set
    album('Set/disc2', title='Set')
    album('whole', n=4, title='Set', layout='5.1')   # the same on one disc
    for d, rates in (('low', (44100, 44100)), ('blend', (44100, 96000)), ('top', (96000, 96000))):   # the blend between the others
        for n, rate in enumerate(rates, 1):
            jobs.append((f'{v}/{d}/{n}.flac', '5.1', 1, dict(rate=rate, bits=24, title=f'B{n}', album='Blend', artist='Eve Hale', track=n)))
    with ThreadPoolExecutor(4) as ex:
        list(ex.map(lambda j: make(j[0], j[1], j[2], **j[3]), jobs))
    for k in (1, 2):
        os.utime(f'{v}/near/{k}.flac', (1.6e9, 1.6e9))
    short = lambda s: {os.path.relpath(p, v): [' | '.join(x) for x in g] for p, g in s['versions'].items()}
    listed = lambda s: sorted(os.path.relpath(a[8], v) for a in s['albums'])
    s = scan(vi, v, arg0=v)
    best = ['twelve | 7.1.4 · WavPack · 48 kHz', 'six-hi24 | 5.1 · FLAC · 96 kHz · 24-bit', 'six-hi | 5.1 · FLAC · 96 kHz · 16-bit', 'six | 5.1 · FLAC · 48 kHz', 'stereo | Stereo · FLAC · 48 kHz']
    cut = lambda g: [x if '96 kHz' in x else x.rsplit(' · ', 1)[0] for x in g]   # the depth of the others is up to FFmpeg
    check('versions: which are listed', listed(s), sorted(['twelve', 'three', 'long', 'near2', 'other', 'va2', 'va3', 'whole', 'top']))   # near2: the newer files
    got = short(s)
    check('versions: the best first', cut(got.get('twelve', [])), best)
    check('versions: groups', sorted(sorted(x.split(' | ')[0] for x in g) for g in got.values()),
          sorted([sorted(x.split(' | ')[0] for x in best), ['near', 'near2'], ['va1', 'va2'], ['Set/disc1', 'whole'], ['blend', 'low', 'top']]))
    check('versions: several rates', got.get('top'), ['top | 5.1 · FLAC · 96 kHz · 24-bit', 'blend | 5.1 · FLAC · 44.1 and 96 kHz · 24-bit', 'low | 5.1 · FLAC · 44.1 kHz · 24-bit'])
    for q, want in (('5.1 same', 'six-hi24'), ('norse', 'six'), ('stereo same', 'stereo'), ('same bell', 'twelve')):
        check(f'versions: search {q!r} shows one that fits', want in listed(scan(vi, search=q)), True)
    check('versions: no more than one of them', [x for x in listed(scan(vi, search='same bell')) if x.startswith(('six', 'st', 'tw'))], ['twelve'])
    first = lambda s: [x.split(' | ')[0] for g in short(s).values() for x in g if any('six-hi24' in y for y in g)]
    names5 = [x.split(' | ')[0] for x in best]
    scan(vi, f'primary={v}/six')
    s = scan(vi, arg0=v)
    check('versions: the chosen one first, remembered', (first(s), 'six' in listed(s), 'twelve' in listed(s)), (['six', 'twelve', 'six-hi24', 'six-hi', 'stereo'], True, False))
    scan(vi, f'primary={v}/stereo')
    check('versions: another choice replaces it', first(scan(vi, arg0=v))[:3], ['stereo', 'twelve', 'six-hi24'])
    scan(vi, f'out={v}/stereo')
    s = scan(vi, arg0=v)
    g = short(s)
    check('versions: one taken out is listed by itself', ('stereo' in listed(s), 'twelve' in listed(s), 'six' in listed(s), g['twelve'][-1].endswith('| out'), g['stereo'] == g['twelve']), (True, True, False, True, True))
    os.remove(f'{vi}/index.plist')
    s = scan(vi, v, arg0=v)
    check('versions: choices outlive the index', 'stereo' in listed(s), True)
    scan(vi, f'back={v}/stereo')
    s = scan(vi, arg0=v)
    check('versions: put back, the choice of the primary one is gone', (first(s), 'stereo' in listed(s)), (names5, False))
    with open(f'{vi}/index.plist', 'rb') as f:
        d = plistlib.load(f)
    for a in d['albums']:
        for k in ('details', 'channels', 'rate', 'bits'):
            a.pop(k)
    with open(f'{vi}/index.plist', 'wb') as f:
        plistlib.dump(d, f, fmt=plistlib.FMT_BINARY)
    n = scan(vi, arg0=v)
    check('versions: older index', (n['known'], n['versions']), (len(s['albums']) + 4 + 3 + 2, s['versions']))
    with open(f'{vi}/versions.plist', 'w') as f:
        f.write('garbage')
    check('versions: damaged choices are ignored', first(scan(vi, arg0=v)), names5)

    # Two editions of a set side by side; a set whose folders have names of their own; albums without tags.
    e, ei = f'{t}/editions', f'{t}/idx_editions'
    jobs = [(f'{e}/one/Ed ({x}) CD{d}/{k}.flac', dict(layout=x, album='Ed', artist='Q', title=f'D{d}T{k}', track=k)) for x in ('stereo', '5.1') for d in (1, 2) for k in (1, 2)]
    jobs += [(f'{e}/two/{x} Disc {d}/{k}.flac', dict(layout='stereo', album='Yr', artist='Q', title=f'D{d}T{k}', track=k)) for x in (2011, 2023) for d in (1, 2) for k in (1, 2)]
    jobs += [(f'{e}/three/{x} (Disc {d})/{k}.flac', dict(layout=lay, album='Own', artist='Q', title=f'{x}{k}', track=k)) for x, d, lay in (('Ann', 1, 'stereo'), ('Ben', 2, '5.1')) for k in (1, 2)]
    jobs += [(f'{e}/{x}/CD1/{k}.wav', dict(layout='stereo')) for x in ('Album A', 'Album B') for k in (1, 2)]
    with ThreadPoolExecutor(4) as ex:
        list(ex.map(lambda j: make(j[0], **j[1]), jobs))
    s = scan(ei, e, arg0=e)
    check('editions: sets, and albums without tags', sorted((a[1], a[7], a[3]) for a in s['albums']), [('CD1', '1', '2'), ('CD1', '1', '2'), ('Ed', '2', '4'), ('Own', '2', '4'), ('Yr', '2', '4')])
    check('editions: they are versions', sorted(sorted(os.path.dirname(x[0]) for x in g) for g in s['versions'].values()), [['one', 'one'], ['two', 'two']])

    # A version that can't be reached doesn't stand before one that can.
    o, oi = f'{t}/away', f'{t}/idx_away'
    for x, lay in (('share', '7.1.4'), ('mac', 'stereo')):
        for k in (1, 2):
            make(f'{o}/{x}/A/{k}.wv', layout=lay, album='A', artist='Q', title=f'T{k}', track=k)
    scan(oi, f'{o}/share')
    where = lambda s: [os.path.relpath(a[8], o) for a in s['albums']]
    check('offline: the best version, reachable', where(scan(oi, f'{o}/mac')), ['share/A'])
    os.rename(f'{o}/share', f'{o}/gone')
    s = scan(oi, arg0=o)
    check('offline: another one stands in, the order stays', (where(s), [x[0] for x in list(s['versions'].values())[0]]), (['mac/A'], ['share/A', 'mac/A']))
    os.rename(f'{o}/gone', f'{o}/share')
    check('offline: back again', where(scan(oi)), ['share/A'])

    m, mi = f'{t}/films', f'{t}/idx3'
    film(f'{m}/Blue.Train.2049.2017.1080p.BluRay.x264-GRP.mkv')
    film(f'{m}/2001.A.Moon.Voyage.1968.720p.mkv')
    film(f'{m}/the.quiet.film.1080p.WEB-DL.mkv')
    film(f'{m}/Salt.And.Fog.2012.DVDRip.XviD-X/x-raf.mkv')
    film(f'{m}/Salt.And.Fog.2012.DVDRip.XviD-X/Sample/x-raf.sample.mkv', 2)
    for p in (1, 2):
        film(f'{m}/Pier/the.pier.1969.part.{p}.1080p.mkv')
    film(f'{m}/Tin.2011.1080p.BluRay/Tin.2011.1080p.BluRay.mkv')
    film(f'{m}/Tin.2011.1080p.BluRay/Extra.Part1.mkv')
    film(f'{m}/Extra.Hours.2019.1080p.mkv')   # a film, going by its size and year
    os.truncate(f'{m}/Extra.Hours.2019.1080p.mkv', 301 << 20)
    film(f'{m}/Trailer.2019.mkv', 2)
    picture(f'{m}/Tin.2011.1080p.BluRay/Tin.2011.jpg', 'red')
    picture(f'{m}/Tin.2011.1080p.BluRay/12345.png', 'blue')
    film(f'{m}/Nothing (Such Pier) 1969.mkv')
    film(f'{m}/Bars.2020.mkv', 20, 'testsrc2=s=640x270:r=24', '-vf', 'pad=640:480:0:105')
    make(f'{m}/sound.wav')
    with open(f'{m}/broken.mkv', 'w') as f:
        f.write('no film')
    s = scan(mi, m, order=1, kind='movies')
    check('films: titles, years', [(a[1], a[2]) for a in s['albums']],
          [('2001 A Moon Voyage', '1968'), ('Bars', '2020'), ('Blue Train 2049', '2017'), ('Extra Hours', '2019'), ('Nothing (Such Pier)', '1969'), ('The Pier, Part 1', '1969'), ('The Pier, Part 2', '1969'),
           ('The Quiet Film', '-'), ('Salt And Fog', '2012'), ('Tin', '2011')])
    check('films: a picture for each', {a[5] for a in s['albums']}, {'cover'})
    check('films: broken file reported', [p.split(':')[0] for p in s['problems']], ['broken.mkv'])

    def color(name):   # average of the picture's top row, and its size
        f = [f'{mi}/covers/{x}' for x in os.listdir(f'{mi}/covers')]
        for p in f:
            r = subprocess.run(['ffprobe', '-v', 'error', '-show_entries', 'stream=width,height', '-of', 'csv=p=0', p], capture_output=True, text=True).stdout.strip()
            if r == '400,400':
                return subprocess.run(['ffmpeg', '-v', 'error', '-i', p, '-vf', 'scale=1:1', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'], capture_output=True).stdout
    c = color('Tin')
    check('films: the poster, not the screenshot', bool(c and c[0] > 200 and c[2] < 60), True)
    sizes = set()
    for x in os.listdir(f'{mi}/covers'):
        r = subprocess.run(['ffprobe', '-v', 'error', '-show_entries', 'stream=width,height', '-of', 'csv=p=0', f'{mi}/covers/{x}'], capture_output=True, text=True).stdout.strip().split(',')
        sizes.add(round(int(r[0]) / int(r[1]), 1))
    check('films: stills are 16:9', sizes, {1.0, 1.8})
    first = sorted(os.listdir(f'{mi}/covers'))
    check('films: rescan reads nothing again', (scan(mi, kind='movies')['known'], sorted(os.listdir(f'{mi}/covers'))), (10, first))
    check('films: search', scan(mi, search='2049 blue', order=1, kind='movies')['titles'], ['Blue Train 2049'])

    # Posters, from a stand-in for TMDB on this Mac.
    asked, wrong = [], []

    class Fake(http.server.BaseHTTPRequestHandler):
        status = 200

        def log_message(self, *a):
            pass

        def do_GET(self):
            u = urllib.parse.urlparse(self.path)
            image = u.path.startswith('/t/p/')
            if (self.headers.get('Authorization') == 'Bearer secret') == image:   # needed for the search, not for images
                wrong.append(self.path)
            if image:
                body = open(f'{t}/poster.jpg', 'rb').read()
            else:
                q = dict(urllib.parse.parse_qsl(u.query))
                asked.append((q['query'], q.get('year')))
                r = [dict(title=n, original_title=n, release_date=y + '-01-01', poster_path='/p.jpg') for n, y in
                     (('The Pier', '1969'), ('Other Pier', '1969'), ('The Quiet Film', '1999'), ('The Quiet Film 2', '2003'), ('Salt & Fog', '2012'))
                     if '(' not in q['query'] and q['query'].lower().split()[-1] in n.lower() and q.get('year', y) == y]
                body = json.dumps(dict(results=r)).encode()
            self.send_response(Fake.status)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    ff('-f', 'lavfi', '-i', 'color=green:s=500x750', '-frames:v', '1', f'{t}/poster.jpg')
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Fake)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    os.environ['PLAYATMOS_TMDB'] = f'http://127.0.0.1:{server.server_port}'
    ff('-f', 'lavfi', '-i', 'color=red:s=500x750', '-frames:v', '1', f'{m}/Tin.2011.1080p.BluRay/Tin.2011.jpg')
    scan(mi, kind='movies')
    check('posters: nothing asked without a token', asked, [])
    with open(f'{t}/tmdb-token', 'w') as f:
        f.write('secret\n')
    Fake.status = 401
    s = scan(mi, kind='movies')
    check('posters: refused token reported, films stay', (len(s['albums']), s['problems'][-1]), (10, 'TMDB refused the token for posters'))
    Fake.status = 200
    asked.clear()
    s = scan(mi, order=1, kind='movies')
    check('posters: found, else the still or own poster', [(a[1], a[2], a[5]) for a in s['albums']],
          [('2001 A Moon Voyage', '1968', 'cover'), ('Bars', '2020', 'cover'), ('Blue Train 2049', '2017', 'cover'), ('Extra Hours', '2019', 'cover'), ('Nothing (Such Pier)', '1969', 'cover'), ('The Pier, Part 1', '1969', 'poster'),
           ('The Pier, Part 2', '1969', 'poster'), ('The Quiet Film', '1999', 'poster'), ('Salt And Fog', '2012', 'poster'), ('Tin', '2011', 'cover')])
    check('posters: own one is not looked up', [q for q in asked if 'Tin' in q[0]], [])
    check('posters: token sent to the search only', wrong, [])
    asked.clear()
    check('posters: not asked again, kept', ([a[5] for a in scan(mi, kind='movies')['albums']].count('poster'), asked), (4, []))
print(f'{failed} failed' if failed else 'all passed')
sys.exit(bool(failed))
