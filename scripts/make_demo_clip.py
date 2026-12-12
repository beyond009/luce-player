#!/usr/bin/env python3
"""Builds a short real-content HDR clip (HDR10 + Dolby Vision 8.1) from a CC0 Poly Haven HDRI.

Steps: decode the EXR (linear Rec.709, scene-referred) -> perspective view in numpy (ffmpeg's v360 clips
floats to 1.0) -> scale to nits with a soft highlight knee -> BT.2020 -> PQ -> 10-bit 4:2:0 via ffmpeg ->
x265 HDR10 -> dovi_tool RPU (L1 from the real frames) -> inject -> MKV.

usage: make_demo_clip.py SRC.exr OUT_BASE [--preview] [--yaw Y] [--pitch P] [--hfov H] [--w W --h H] [--seconds S]

The README screenshot (docs/assets/screenshot.png) plays the clip made from Greg Zaal's CC0 HDRI
"The Sky Is On Fire" (https://polyhaven.com/a/the_sky_is_on_fire, 16k EXR):
    make_demo_clip.py the_sky_is_on_fire_16k.exr sky --yaw 45 --pitch 6 --hfov 75 --pan 6 --seconds 8
Needs ffmpeg with libx265, dovi_tool, mkvmerge (MKVToolNix) and numpy (Pillow for --preview).
Temporary files sit next to OUT_BASE; the decoded 16k source alone is 1.5 GB.
"""
import argparse, json, os, shutil, subprocess, sys
import numpy as np

ap = argparse.ArgumentParser()
ap.add_argument("src"); ap.add_argument("out")
ap.add_argument("--yaw", type=float, default=45); ap.add_argument("--pitch", type=float, default=4)
ap.add_argument("--hfov", type=float, default=75)
ap.add_argument("--w", type=int, default=3840); ap.add_argument("--h", type=int, default=2160)
ap.add_argument("--pan", type=float, default=6, help="degrees of yaw panned over the clip")
ap.add_argument("--seconds", type=float, default=8)
ap.add_argument("--nits", type=float, default=60, help="nits for a scene value of 1.0")
ap.add_argument("--peak", type=float, default=4000)
ap.add_argument("--preview", action="store_true", help="only write OUT_BASE-preview.png (SDR view of the first frame)")
a = ap.parse_args()

def run(cmd, **kw):
    print("+", " ".join(cmd[:6]), "...", flush=True)
    subprocess.run(cmd, check=True, **kw)

# Decode the EXR to planar float32
probe = json.loads(subprocess.run(["ffprobe", "-v", "error", "-show_entries", "stream=width,height", "-of", "json", a.src],
                                  capture_output=True, check=True).stdout)["streams"][0]
W, H = probe["width"], probe["height"]
raw = a.out + "-src.f32"
if not os.path.exists(raw) or os.path.getsize(raw) != W * H * 12:
    run(["ffmpeg", "-v", "error", "-y", "-i", a.src, "-pix_fmt", "gbrpf32le", "-f", "rawvideo", raw])
src = np.memmap(raw, dtype="<f4", mode="r", shape=(3, H, W))   # planes G, B, R

def view(yaw_deg, pitch_deg):
    """Perspective view, bilinear; returns (h, w, 3) linear Rec.709 RGB"""
    w, h = a.w, a.h
    f = (w / 2) / np.tan(np.radians(a.hfov) / 2)
    xs = (np.arange(w) - w / 2 + 0.5) / f
    ys = (h / 2 - np.arange(h) - 0.5) / f
    X, Y = np.meshgrid(xs, ys)
    Z = np.ones_like(X)
    p, yw = np.radians(pitch_deg), np.radians(yaw_deg)
    Y2 = Y * np.cos(p) + Z * np.sin(p); Z2 = -Y * np.sin(p) + Z * np.cos(p)     # pitch about x
    X3 = X * np.cos(yw) + Z2 * np.sin(yw); Z3 = -X * np.sin(yw) + Z2 * np.cos(yw)  # yaw about y
    lon = np.arctan2(X3, Z3); lat = np.arctan2(Y2, np.hypot(X3, Z3))
    u = (lon / (2 * np.pi) + 0.5) * W - 0.5
    v = (0.5 - lat / np.pi) * H - 0.5
    u0 = np.floor(u).astype(np.int64); v0 = np.clip(np.floor(v).astype(np.int64), 0, H - 2)
    fu = (u - u0)[..., None]; fv = np.clip(v - v0, 0, 1)[..., None]
    u0 %= W; u1 = (u0 + 1) % W
    def px(vv, uu):
        return np.stack([src[2][vv, uu], src[0][vv, uu], src[1][vv, uu]], axis=-1)   # R, G, B
    return ((px(v0, u0) * (1 - fu) + px(v0, u1) * fu) * (1 - fv)
            + (px(v0 + 1, u0) * (1 - fu) + px(v0 + 1, u1) * fu) * fv)

M709_2020 = np.array([[0.6274, 0.3293, 0.0433], [0.0691, 0.9195, 0.0114], [0.0164, 0.0880, 0.8956]])

def to_nits(rgb):
    """Scene-linear Rec.709 -> display nits in BT.2020, highlights rolled off smoothly toward the peak"""
    n = np.maximum(rgb, 0) * a.nits
    n = n @ M709_2020.T
    knee = 1000.0
    m = np.max(n, axis=-1, keepdims=True)
    over = m > knee
    span = a.peak - knee
    mm = np.where(over, knee + span * (1 - np.exp(-(m - knee) / span)), m)
    return n * np.where(m > 0, mm / np.maximum(m, 1e-9), 1)

def pq(n):
    y = np.clip(n / 10000, 0, 1)
    m1, m2, c1, c2, c3 = 0.1593017578125, 78.84375, 0.8359375, 18.8515625, 18.6875
    yp = y ** m1
    return ((c1 + c2 * yp) / (1 + c3 * yp)) ** m2

def sdr_preview(n):
    """Rough SDR look for framing only: Reinhard on BT.2020 nits, shown as sRGB"""
    rgb709 = n @ np.linalg.inv(M709_2020).T / 203
    t = rgb709 / (1 + rgb709)
    t = np.clip(t * 1.6, 0, 1) ** (1 / 2.2)
    return (t * 255).astype(np.uint8)

frames = max(1, int(round(a.seconds * 24)))
if a.preview:
    from PIL import Image
    n = to_nits(view(a.yaw, a.pitch))
    print("nits percentiles 50/90/99/99.9/max:", np.percentile(n.max(-1), [50, 90, 99, 99.9]).round(1), n.max().round(1))
    Image.fromarray(sdr_preview(n)).save(a.out + "-preview.png")
    sys.exit()

# Encode: frames go to ffmpeg as 16-bit planar RGB (PQ code values), ffmpeg converts to 10-bit BT.2020 YUV
hevc = a.out + ".hevc"
x265 = ":".join(["crf=14", "keyint=48", "min-keyint=24", "open-gop=0", "repeat-headers=1", "info=0", "log-level=error",
                 "colorprim=bt2020", "transfer=smpte2084", "colormatrix=bt2020nc", "range=limited", "hdr10=1",
                 "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(40000000,50)",
                 "vbv-bufsize=60000", "vbv-maxrate=60000"])
enc = subprocess.Popen(["ffmpeg", "-v", "error", "-y", "-f", "rawvideo", "-pix_fmt", "gbrp16le", "-s", f"{a.w}x{a.h}",
                        "-framerate", "24", "-i", "pipe:0",
                        "-vf", "scale=in_range=pc:out_color_matrix=bt2020:out_range=tv:flags=lanczos+accurate_rnd+full_chroma_int,format=yuv420p10le",
                        "-c:v", "libx265", "-preset", "slow", "-x265-params", x265, "-f", "hevc", hevc], stdin=subprocess.PIPE)
l1, maxcll, fall = [], 0.0, []
for i in range(frames):
    yaw = a.yaw + a.pan * (i / max(1, frames - 1) - 0.5)
    n = to_nits(view(yaw, a.pitch))
    mx = n.max(-1)
    maxcll = max(maxcll, float(mx.max())); fall.append(float(mx.mean()))
    code = pq(n)
    pqmax = pq(mx)
    l1.append((int(pqmax.min() * 4095), int(pqmax.max() * 4095), int(pqmax.mean() * 4095)))
    planes = np.stack([code[..., 1], code[..., 2], code[..., 0]])   # G, B, R
    enc.stdin.write((planes * 65535 + 0.5).astype("<u2").tobytes())
    print(f"\rframe {i + 1}/{frames}", end="", flush=True)
enc.stdin.close()
if enc.wait() != 0:
    sys.exit("encode failed")
print(f"\nMaxCLL {maxcll:.0f}, MaxFALL {max(fall):.0f}")

# Dolby Vision 8.1: one shot, L1 per frame from the real content; L6 carries the static values
cfg = {"cm_version": "V40", "profile": "8.1", "length": frames,
       "level6": {"max_display_mastering_luminance": 4000, "min_display_mastering_luminance": 50,
                  "max_content_light_level": int(maxcll), "max_frame_average_light_level": int(max(fall))},
       "shots": [{"start": 0, "duration": frames,
                  "frame_edits": [{"edit_offset": i, "metadata_blocks": [{"Level1": {"min_pq": mn, "max_pq": mx, "avg_pq": av}}]}
                                  for i, (mn, mx, av) in enumerate(l1)]}]}
jp = a.out + "-dv.json"
json.dump(cfg, open(jp, "w"), indent=1)
rpu = a.out + "-RPU.bin"
run(["dovi_tool", "generate", "-j", jp, "-o", rpu])
inj = a.out + "-dv.hevc"
run(["dovi_tool", "inject-rpu", "-i", hevc, "--rpu-in", rpu, "-o", inj])
mkvmerge = shutil.which("mkvmerge") or "/Applications/MKVToolNix-104.0.app/Contents/MacOS/mkvmerge"
run([mkvmerge, "-q", "-o", a.out + ".mkv", "--default-duration", "0:24p",
     "--color-matrix-coefficients", "0:9", "--color-range", "0:1", "--color-transfer-characteristics", "0:16",
     "--color-primaries", "0:9", "--max-content-light", f"0:{int(maxcll)}", "--max-frame-light", f"0:{int(max(fall))}",
     "--max-luminance", "0:4000", "--min-luminance", "0:0.005", inj])
print("wrote", a.out + ".mkv")
