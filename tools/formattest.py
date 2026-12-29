#!/usr/bin/env python3
"""Checks the format line ("7.1 → 5.1 · FLAC · 48 kHz · 24-bit") that the app shows everywhere (offline, silent, a few seconds).

  tools/formattest.py [<atmostest>]        default: build/atmostest

Makes short files of noise in a temporary folder and compares the line in `atmostest info`.
Not covered: Atmos and DTS-HD, which FFmpeg can't write. Exit status 1 if a check fails. Needs ffmpeg.
"""
import os, re, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

exe = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'build/atmostest')
CHANNELS = {'stereo': 2, 'quad': 4, '5.1': 6, '7.1': 8, '7.1.4': 12}
CASES = [   # file, layout, sample rate, encoder options, expected
    ('a.flac', '7.1', 48000, [], '7.1 → 5.1 · FLAC · 48 kHz · 24-bit'),
    ('b.flac', '5.1', 96000, [], '5.1 · FLAC · 96 kHz · 24-bit'),
    ('c.wav', '7.1.4', 48000, ['-c:a', 'pcm_s24le'], '7.1.4 · WAV · 48 kHz · 24-bit'),
    ('d.mkv', '5.1', 48000, ['-strict', '-2', '-c:a', 'truehd'], '5.1 · TrueHD · 48 kHz · 24-bit'),
    ('e.mkv', '5.1', 48000, ['-strict', '-2', '-c:a', 'dca', '-b:a', '1411200'], '5.1 · DTS · 1411 kb/s'),
    ('f.ac3', '5.1', 48000, ['-b:a', '448k'], '5.1 · AC-3 · 448 kb/s'),
    ('g.m4a', 'stereo', 44100, ['-b:a', '128k'], r'Stereo · AAC · 1[23]\d kb/s'),
    ('h.mp3', 'stereo', 48000, ['-b:a', '128k'], 'Stereo · MP3 · 128 kb/s'),
    ('j.flac', 'quad', 88200, [], 'Quad · FLAC · 88.2 kHz · 24-bit'),
    ('i.opus', 'stereo', 48000, [], 'Stereo · Opus · 48 kHz'),   # without a bitrate in the file
]


def check(tmp, case):
    name, layout, rate, options, want = case
    path = f'{tmp}/{name}'
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 'lavfi', '-i', f'anoisesrc=r={rate}:d=3:a=0.01,pan={layout}|' +
                    '|'.join(f'c{i}=c0' for i in range(CHANNELS[layout])), *options, path], check=True)
    r = subprocess.run([exe, 'info', path], capture_output=True, text=True, timeout=30)
    m = re.search(r'^  Format +(.*)$', r.stdout, re.M)
    got = m[1] if m else f'no format line; {(r.stdout + r.stderr)[-200:]}'
    ok = re.fullmatch(want, got) is not None
    print('ok   ' if ok else 'FAIL ', name, got, '' if ok else f'(expected {want})')
    return ok


with tempfile.TemporaryDirectory(prefix='formattest') as tmp, ThreadPoolExecutor(4) as ex:
    results = list(ex.map(lambda c: check(tmp, c), CASES))
print('all passed' if all(results) else f'{results.count(False)} failed')
sys.exit(not all(results))
