#!/usr/bin/env python3
"""Make damaged copies of test media for robustness testing (fixed random seed, so the files are reproducible).
Output: testsuite/corrupt/<source>__<damage>.<ext>
Kinds of damage:
  trunc50  first half only (incomplete download)
  trunc3   first 3% only (little more than the header)
  flip     300 random bytes changed after the first 4 KB (bit rot)
  zeros    a 256 KB block at 40% overwritten with zeros (bad sector / sparse download)
  header   bytes 64..1088 randomised (damaged header)
Large real-world files are cut to their first 40 MB before damaging.
"""
import os, random, sys
ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'testsuite')
OUT = os.path.join(ROOT, 'corrupt')
SOURCES = [
    ('real/R-F5-DV81_jellyfin.mkv', ['trunc50', 'flip', 'zeros', 'header']),
    ('real/R-F4-DV5_jellyfin_dvh1.mp4', ['trunc50', 'flip', 'header']),
    ('real/R-C4-AV1-HDR10_jellyfin.mkv', ['flip', 'zeros']),
    ('codecs/hevc_hdr10.m2ts', ['trunc50', 'flip', 'zeros', 'header']),
    ('codecs/h264_sdr.ts', ['flip', 'zeros']),
    ('codecs/mpeg2_sdr.ts', ['flip']),
    ('codecs/vp9_hdr10_gray.webm', ['flip', 'trunc50']),
    ('formats/a_truehd71.mkv', ['flip', 'zeros']),
    ('formats/a_dts51.mkv', ['flip']),
    ('formats/a_eac3_51.mkv', ['flip']),
    ('formats/s_srt.mkv', ['flip', 'trunc50']),
    ('formats/s_movtext.mp4', ['flip', 'trunc50']),
    ('pgs/supsample.mkv', ['flip', 'zeros']),
    ('formats/v_mpeg4.avi', ['flip', 'trunc50']),
    ('formats/v_prores.mov', ['flip']),
    ('formats/v_av1.mkv', ['flip']),
    ('formats/o_music.flac', ['flip', 'trunc3']),
    ('formats/o_music_cover.mp3', ['flip', 'header']),
    ('formats/v_wmv2.wmv', ['flip']),
    ('formats/v_flv.flv', ['flip']),
]
MAX = 40 << 20

def damage(data, kind, rnd):
    b = bytearray(data)
    n = len(b)
    if kind == 'trunc50': return bytes(b[: n // 2])
    if kind == 'trunc3': return bytes(b[: max(1024, n * 3 // 100)])
    if kind == 'flip':
        for _ in range(300):
            i = rnd.randrange(min(4096, n - 1), n); b[i] = rnd.randrange(256)
    elif kind == 'zeros':
        s = n * 2 // 5; b[s: s + (256 << 10)] = bytes(min(256 << 10, n - s))
    elif kind == 'header':
        for i in range(64, min(1088, n)): b[i] = rnd.randrange(256)
    return bytes(b)

os.makedirs(OUT, exist_ok=True)
rnd = random.Random(20261212)
for src, kinds in SOURCES:
    p = os.path.join(ROOT, src)
    if not os.path.exists(p): print('skip (missing)', src); continue
    with open(p, 'rb') as f: data = f.read(MAX)
    base, ext = os.path.splitext(os.path.basename(src))
    for k in kinds:
        out = os.path.join(OUT, f'{base}__{k}{ext}')
        with open(out, 'wb') as f: f.write(damage(data, k, rnd))
print(len(os.listdir(OUT)), 'files in', OUT)
