#!/usr/bin/env python3
"""Builds a small Blu-ray folder (BDMV) for testing: scripts/make_bluray_fixture.py [out_dir]

Default output: testsuite/bluray/Fixture Film (2019)/BDMV/...
- STREAM/00001.m2ts, 00002.m2ts: the film in two parts (HDR10 colour bars, then HDR10 grey ramp), 10 s each,
  with two AC-3 tracks (440 Hz, 880 Hz) and no language tags, PIDs as on real discs (0x1011, 0x1100, 0x1101).
- STREAM/00003.m2ts: a 10 s SDR "trailer".
- PLAYLIST/00000.mpls: the trailer.
- PLAYLIST/00800.mpls: the main title, 00001 + 00002, audio languages eng / jpn in the STN table.
- PLAYLIST/00801.mpls: a decoy repeating 00003 six times (60 s, longer than the film, but only 10 s of unique clips).
- PLAYLIST/00900.mpls: 2 hours over a clip that is not there (must be ignored).
Needs ffmpeg with the hevc_mp4toannexb filter and an AC-3 encoder, and testsuite/F1-HDR10_*.mkv, F0-SDR_dark.mkv.

With --dv: testsuite/bluray/DV Fixture (2020)/, a UHD-style disc with Dolby Vision Profile 7 in two PIDs
(base layer 0x1011, enhancement layer 0x1015). Its main title 00800.mpls is P7-FEL-dual.m2ts + P7-MEL-dual.m2ts
(20 s each, from scripts/make_p7_m2ts.sh), so it plays through the concat demuxer.
MPLS layout follows libbluray's mpls_parse.c.
"""
import os, struct, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SUITE = os.path.join(ROOT, "testsuite")
dv = "--dv" in sys.argv[1:]
args = [a for a in sys.argv[1:] if a != "--dv"]
out = args[0] if args else os.path.join(SUITE, "bluray", "DV Fixture (2020)" if dv else "Fixture Film (2019)")
bdmv = os.path.join(out, "BDMV")
for d in ("PLAYLIST", "STREAM", "CLIPINF"):
    os.makedirs(os.path.join(bdmv, d), exist_ok=True)
open(os.path.join(bdmv, "index.bdmv"), "wb").write(b"INDX0200")

PTS0 = 63000  # 1.4 s in 45 kHz, FFmpeg's default mpegts start


def m2ts(src, name, freqs):
    """Video copied from src, one AC-3 sine track per frequency, BD-style PIDs"""
    dst = os.path.join(bdmv, "STREAM", name + ".m2ts")
    cmd = ["ffmpeg", "-v", "error", "-y", "-i", os.path.join(SUITE, src)]
    for f in freqs:
        cmd += ["-f", "lavfi", "-i", f"sine=frequency={f}:sample_rate=48000:duration=10"]
    cmd += ["-map", "0:v:0"]
    for k in range(len(freqs)):
        cmd += ["-map", f"{k + 1}:a:0"]
    cmd += ["-c:v", "copy", "-c:a", "ac3", "-b:a", "192k", "-map_metadata", "-1", "-t", "10",
            "-f", "mpegts", "-mpegts_m2ts_mode", "1", "-streamid", "0:0x1011"]
    for k in range(len(freqs)):
        cmd += ["-streamid", f"{k + 1}:{0x1100 + k}"]
    subprocess.run(cmd + [dst], check=True)


def stream(pid, coding, attrs):
    entry = struct.pack(">BBH", 9, 1, pid) + bytes(6)            # stream_entry: type 1 (main clip), PID, padding to 9
    attr = bytes([coding]) + attrs
    return entry + bytes([len(attr)]) + attr


def stn(audio_langs):
    body = struct.pack(">H", 0)                                    # reserved
    body += bytes([1, len(audio_langs), 0, 0, 0, 0, 0]) + bytes(5)
    body += stream(0x1011, 0x24, bytes([0x61, 0]))                 # HEVC, 2160p / 23.976
    for k, lang in enumerate(audio_langs):
        body += stream(0x1100 + k, 0x81, bytes([0x31]) + lang.encode())   # AC-3, stereo / 48 kHz, language
    return struct.pack(">H", len(body)) + body


def playitem(clip, seconds, audio_langs):
    body = clip.encode() + b"M2TS"
    body += struct.pack(">H", 0x0001)                              # reserved, not multi-angle, connection 1
    body += bytes([0])                                             # STC id
    body += struct.pack(">II", PTS0, PTS0 + int(seconds * 45000))
    body += bytes(8)                                               # UO mask
    body += bytes([0x00, 0x00]) + struct.pack(">H", 0)             # random access, still mode, still time
    body += stn(audio_langs)
    return struct.pack(">H", len(body)) + body


def mpls(name, items):
    pis = b"".join(playitem(c, s, l) for c, s, l in items)
    playlist = struct.pack(">IHHH", 6 + len(pis), 0, len(items), 0) + pis
    appinfo = struct.pack(">I", 14) + bytes(14)
    header_len = 40
    list_pos = header_len + len(appinfo)
    mark_pos = list_pos + len(playlist)
    marks = struct.pack(">IH", 2, 0)
    data = b"MPLS0200" + struct.pack(">III", list_pos, mark_pos, 0) + bytes(20) + appinfo + playlist + marks
    open(os.path.join(bdmv, "PLAYLIST", name + ".mpls"), "wb").write(data)


langs = ["eng", "jpn"]
if dv:
    import shutil
    for src, name in (("P7-FEL-dual.m2ts", "00001"), ("P7-MEL-dual.m2ts", "00002")):
        shutil.copyfile(os.path.join(SUITE, "p7", src), os.path.join(bdmv, "STREAM", name + ".m2ts"))
    mpls("00800", [("00001", 20, langs), ("00002", 20, langs)])
    print(out)
    sys.exit(0)
m2ts("F1-HDR10_color.mkv", "00001", [440, 880])
m2ts("F1-HDR10_gray.mkv", "00002", [440, 880])
m2ts("F0-SDR_dark.mkv", "00003", [440])
mpls("00000", [("00003", 10, ["eng"])])
mpls("00800", [("00001", 10, langs), ("00002", 10, langs)])
mpls("00801", [("00003", 10, ["eng"])] * 6)
mpls("00900", [("00009", 7200, langs)])
print(out)
