#!/usr/bin/env python3
"""
macOS HDR 播放器测试片源生成器

生成合成测试画面（灰阶、色域、暗部、动态元数据、10% 窗口、音画同步），
编码为 SDR / HDR10 / HLG / Dolby Vision 8.1 / 8.4，封装为 MKV 和 MP4。
DV Profile 5 / 7 和 HDR10+ 无法可靠合成，用 `import` 子命令从真实片源截取。

依赖: python3 (仅标准库), ffmpeg (含 libx265, 建议 >= 6), ffprobe, dovi_tool, mkvmerge
  macOS:  brew install ffmpeg mkvtoolnix dovi_tool
          (若 brew 没有 dovi_tool: https://github.com/quietvoid/dovi_tool/releases)

用法:
  python3 gen_testsuite.py generate [--out DIR] [--res 2160|1080] [--only ID,...] [--quick]
  python3 gen_testsuite.py import INPUT --name NAME [--start S] [--duration S] [--with-audio]
  python3 gen_testsuite.py list
  python3 gen_testsuite.py probe FILE...

合成的测试图案输出到 testsuite/, import 导入的真实样片片段输出到 testsuite/real/。
"""

import argparse
import array
import json
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import wave

FPS_NUM, FPS_DEN = 24000, 1001
FPS = FPS_NUM / FPS_DEN

# ---------------------------------------------------------------------------
# Transfer functions and colour
# ---------------------------------------------------------------------------

PQ_M1 = 2610 / 16384
PQ_M2 = 2523 / 4096 * 128
PQ_C1 = 3424 / 4096
PQ_C2 = 2413 / 4096 * 32
PQ_C3 = 2392 / 4096 * 32


def pq_encode(nits):
    """绝对亮度 (cd/m²) -> PQ 信号 [0,1] (SMPTE ST 2084 逆 EOTF)"""
    y = max(0.0, min(nits, 10000.0)) / 10000.0
    ym = y ** PQ_M1
    return ((PQ_C1 + PQ_C2 * ym) / (1 + PQ_C3 * ym)) ** PQ_M2


def pq_decode(sig):
    """PQ 信号 [0,1] -> cd/m²"""
    s = max(0.0, min(sig, 1.0)) ** (1 / PQ_M2)
    return 10000.0 * (max(s - PQ_C1, 0.0) / (PQ_C2 - PQ_C3 * s)) ** (1 / PQ_M1)


HLG_A, HLG_B, HLG_C = 0.17883277, 0.28466892, 0.55991073
HLG_LW, HLG_GAMMA = 1000.0, 1.2  # Reference display peak 1000 nits, system gamma 1.2


def hlg_oetf(e):
    e = max(0.0, min(e, 1.0))
    if e <= 1 / 12:
        return math.sqrt(3 * e)
    return HLG_A * math.log(12 * e - HLG_B) + HLG_C


def mat_mul(m, v):
    return [m[i][0] * v[0] + m[i][1] * v[1] + m[i][2] * v[2] for i in range(3)]


def mat_mat(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(3)) for j in range(3)] for i in range(3)]


def mat_inv(m):
    a, b, c = m[0]
    d, e, f = m[1]
    g, h, i = m[2]
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return [
        [(e * i - f * h) / det, (c * h - b * i) / det, (b * f - c * e) / det],
        [(f * g - d * i) / det, (a * i - c * g) / det, (c * d - a * f) / det],
        [(d * h - e * g) / det, (b * g - a * h) / det, (a * e - b * d) / det],
    ]


RGB2XYZ = {
    "709": [[0.4124, 0.3576, 0.1805], [0.2126, 0.7152, 0.0722], [0.0193, 0.1192, 0.9505]],
    "P3": [[0.4866, 0.2657, 0.1982], [0.2290, 0.6917, 0.0793], [0.0, 0.0451, 1.0439]],
    "2020": [[0.6370, 0.1446, 0.1689], [0.2627, 0.6780, 0.0593], [0.0, 0.0281, 1.0610]],
}
XYZ2RGB2020 = mat_inv(RGB2XYZ["2020"])
TO_2020 = {k: mat_mat(XYZ2RGB2020, v) for k, v in RGB2XYZ.items()}
FROM_2020_TO_709 = mat_mat(mat_inv(RGB2XYZ["709"]), RGB2XYZ["2020"])

# Y'CbCr coefficients (Kr, Kb)
MATRIX = {"2020": (0.2627, 0.0593), "709": (0.2126, 0.0722)}


class Encoder:
    """把 BT.2020 线性显示光 (nits) 编码为 10-bit limited Y'CbCr。"""

    def __init__(self, transfer):
        assert transfer in ("pq", "hlg", "sdr")
        self.transfer = transfer
        self.kr, self.kb = MATRIX["709" if transfer == "sdr" else "2020"]
        self._cache = {}

    def signal(self, rgb):
        """线性 nits (BT.2020) -> 非线性 R'G'B' [0,1]"""
        r, g, b = rgb
        if self.transfer == "pq":
            return (pq_encode(r), pq_encode(g), pq_encode(b))
        if self.transfer == "hlg":
            # Inverse OOTF (BT.2100): display light -> scene light
            yd = 0.2627 * r + 0.6780 * g + 0.0593 * b
            if yd <= 0:
                return (0.0, 0.0, 0.0)
            k = (yd / HLG_LW) ** ((1 - HLG_GAMMA) / HLG_GAMMA) / HLG_LW
            return (hlg_oetf(r * k), hlg_oetf(g * k), hlg_oetf(b * k))
        # SDR: to 709 linear, 100 nits as white, BT.1886 gamma 2.4
        r7, g7, b7 = mat_mul(FROM_2020_TO_709, rgb)
        return tuple(max(0.0, min(c / 100.0, 1.0)) ** (1 / 2.4) for c in (r7, g7, b7))

    def ycc_from_signal(self, sig):
        r, g, b = sig
        kr, kb = self.kr, self.kb
        y = kr * r + (1 - kr - kb) * g + kb * b
        cb = (b - y) / (2 * (1 - kb))
        cr = (r - y) / (2 * (1 - kr))
        q = lambda v, lo=4, hi=1019: max(lo, min(hi, int(round(v))))
        return (q(64 + 876 * y), q(512 + 896 * cb), q(512 + 896 * cr))

    def ycc(self, rgb):
        key = tuple(round(c, 6) for c in rgb)
        v = self._cache.get(key)
        if v is None:
            v = self._cache[key] = self.ycc_from_signal(self.signal(rgb))
        return v

    def peak(self):
        """该传递函数能表示的最高亮度 (nits)"""
        return {"pq": 10000.0, "hlg": HLG_LW, "sdr": 100.0}[self.transfer]


def gray(n):
    return (n, n, n)


def gamut_color(gamut, primary, sat, level):
    """指定色域中的一个颜色: primary 为该色域 RGB 方向 (如 (1,0,0)),
    sat 为饱和度 [0,1], level 为最大分量的亮度 (nits)。返回 BT.2020 线性 nits。"""
    rgb = [(1 - sat) + sat * p for p in primary]
    m = max(rgb)
    rgb = [c / m * level for c in rgb]
    return tuple(max(0.0, c) for c in mat_mul(TO_2020[gamut], rgb))


# ---------------------------------------------------------------------------
# Canvas
# ---------------------------------------------------------------------------

def _e(v):
    """取偶数 (4:2:0 色度对齐)"""
    return int(v) & ~1


class Canvas:
    def __init__(self, w, h, enc):
        self.w, self.h, self.enc = w, h, enc
        self.cw, self.ch = w // 2, h // 2
        self.Y = bytearray(w * h * 2)
        self.U = bytearray(self.cw * self.ch * 2)
        self.V = bytearray(self.cw * self.ch * 2)

    def frame_bytes(self):
        return bytes(self.Y) + bytes(self.U) + bytes(self.V)

    def _clip(self, x0, y0, x1, y1):
        x0, y0 = _e(max(0, x0)), _e(max(0, y0))
        x1, y1 = _e(min(self.w, x1)), _e(min(self.h, y1))
        return x0, y0, x1, y1

    def fill(self, x0, y0, x1, y1, rgb=None, ycc=None):
        x0, y0, x1, y1 = self._clip(x0, y0, x1, y1)
        if x1 <= x0 or y1 <= y0:
            return
        yv, uv, vv = ycc if ycc else self.enc.ycc(rgb)
        n = x1 - x0
        row = struct.pack("<H", yv) * n
        w = self.w
        for yy in range(y0, y1):
            o = (yy * w + x0) * 2
            self.Y[o:o + 2 * n] = row
        cx0, cy0, cn = x0 // 2, y0 // 2, n // 2
        urow, vrow = struct.pack("<H", uv) * cn, struct.pack("<H", vv) * cn
        for yy in range(cy0, y1 // 2):
            o = (yy * self.cw + cx0) * 2
            self.U[o:o + 2 * cn] = urow
            self.V[o:o + 2 * cn] = vrow

    def hgradient(self, x0, y0, x1, y1, fn, domain="nits"):
        """水平渐变。domain='nits': fn(t)->rgb nits; domain='signal': fn(t)->R'G'B' 信号"""
        x0, y0, x1, y1 = self._clip(x0, y0, x1, y1)
        n = x1 - x0
        if n <= 0 or y1 <= y0:
            return
        conv = (lambda t: self.enc.ycc(fn(t))) if domain == "nits" else \
               (lambda t: self.enc.ycc_from_signal(fn(t)))
        ys, us, vs = array.array("H"), array.array("H"), array.array("H")
        for i in range(n):
            yv, uv, vv = conv(i / max(1, n - 1))
            ys.append(yv)
            if i % 2 == 0:
                us.append(uv)
                vs.append(vv)
        if sys.byteorder != "little":
            for a in (ys, us, vs):
                a.byteswap()
        yrow, urow, vrow = ys.tobytes(), us.tobytes(), vs.tobytes()
        for yy in range(y0, y1):
            o = (yy * self.w + x0) * 2
            self.Y[o:o + 2 * n] = yrow
        cn = n // 2
        for yy in range(y0 // 2, y1 // 2):
            o = (yy * self.cw + x0 // 2) * 2
            self.U[o:o + 2 * cn] = urow
            self.V[o:o + 2 * cn] = vrow

    def text(self, x, y, s, rgb, scale):
        ycc = self.enc.ycc(rgb)
        cx = x
        for ch in s.upper():
            glyph = FONT.get(ch, FONT[" "])
            for gy, line in enumerate(glyph):
                for gx, bit in enumerate(line):
                    if bit == "1":
                        self.fill(cx + gx * scale, y + gy * scale,
                                  cx + (gx + 1) * scale, y + (gy + 1) * scale, ycc=ycc)
            cx += 6 * scale

    def copy(self):
        c = Canvas.__new__(Canvas)
        c.w, c.h, c.enc, c.cw, c.ch = self.w, self.h, self.enc, self.cw, self.ch
        c.Y, c.U, c.V = bytearray(self.Y), bytearray(self.U), bytearray(self.V)
        return c

    def l1_stats(self, step=7):
        """按 PQ 信号估算 DV L1 (min/max/avg, 12-bit)。仅对 PQ 画布有意义。"""
        a = array.array("H")
        a.frombytes(bytes(self.Y))
        if sys.byteorder != "little":
            a.byteswap()
        s = a[::step]
        norm = lambda v: max(0.0, min(1.0, (v - 64) / 876))
        lo, hi = norm(min(s)), norm(max(s))
        avg = norm(sum(s) / len(s))
        return {"min_pq": int(round(lo * 4095)), "max_pq": int(round(hi * 4095)),
                "avg_pq": int(round(avg * 4095))}


def text_width(s, scale):
    return len(s) * 6 * scale


FONT = {
    " ": ["00000"] * 7,
    "0": ["01110", "10001", "10011", "10101", "11001", "10001", "01110"],
    "1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
    "2": ["01110", "10001", "00001", "00010", "00100", "01000", "11111"],
    "3": ["11111", "00010", "00100", "00010", "00001", "10001", "01110"],
    "4": ["00010", "00110", "01010", "10010", "11111", "00010", "00010"],
    "5": ["11111", "10000", "11110", "00001", "00001", "10001", "01110"],
    "6": ["00110", "01000", "10000", "11110", "10001", "10001", "01110"],
    "7": ["11111", "00001", "00010", "00100", "01000", "01000", "01000"],
    "8": ["01110", "10001", "10001", "01110", "10001", "10001", "01110"],
    "9": ["01110", "10001", "10001", "01111", "00001", "00010", "01100"],
    ".": ["00000", "00000", "00000", "00000", "00000", "01100", "01100"],
    "-": ["00000", "00000", "00000", "11111", "00000", "00000", "00000"],
    ":": ["00000", "01100", "01100", "00000", "01100", "01100", "00000"],
    "=": ["00000", "00000", "11111", "00000", "11111", "00000", "00000"],
    "%": ["11001", "11010", "00010", "00100", "01000", "01011", "10011"],
    "/": ["00001", "00010", "00010", "00100", "01000", "01000", "10000"],
    "A": ["01110", "10001", "10001", "11111", "10001", "10001", "10001"],
    "B": ["11110", "10001", "10001", "11110", "10001", "10001", "11110"],
    "C": ["01110", "10001", "10000", "10000", "10000", "10001", "01110"],
    "D": ["11110", "10001", "10001", "10001", "10001", "10001", "11110"],
    "E": ["11111", "10000", "10000", "11110", "10000", "10000", "11111"],
    "F": ["11111", "10000", "10000", "11110", "10000", "10000", "10000"],
    "G": ["01110", "10001", "10000", "10111", "10001", "10001", "01111"],
    "H": ["10001", "10001", "10001", "11111", "10001", "10001", "10001"],
    "I": ["01110", "00100", "00100", "00100", "00100", "00100", "01110"],
    "K": ["10001", "10010", "10100", "11000", "10100", "10010", "10001"],
    "L": ["10000", "10000", "10000", "10000", "10000", "10000", "11111"],
    "M": ["10001", "11011", "10101", "10101", "10001", "10001", "10001"],
    "N": ["10001", "11001", "10101", "10011", "10001", "10001", "10001"],
    "O": ["01110", "10001", "10001", "10001", "10001", "10001", "01110"],
    "P": ["11110", "10001", "10001", "11110", "10000", "10000", "10000"],
    "Q": ["01110", "10001", "10001", "10001", "10101", "10010", "01101"],
    "R": ["11110", "10001", "10001", "11110", "10100", "10010", "10001"],
    "S": ["01111", "10000", "10000", "01110", "00001", "00001", "11110"],
    "T": ["11111", "00100", "00100", "00100", "00100", "00100", "00100"],
    "U": ["10001", "10001", "10001", "10001", "10001", "10001", "01110"],
    "V": ["10001", "10001", "10001", "10001", "10001", "01010", "00100"],
    "W": ["10001", "10001", "10001", "10101", "10101", "10101", "01010"],
    "X": ["10001", "10001", "01010", "00100", "01010", "10001", "10001"],
    "Y": ["10001", "10001", "01010", "00100", "00100", "00100", "00100"],
    "Z": ["11111", "00001", "00010", "00100", "01000", "10000", "11111"],
}


def fmt_nits(n):
    if n == int(n):
        return str(int(n))
    return ("%g" % n)


# ---------------------------------------------------------------------------
# Test patterns
# Each pattern returns a list of shots: [{"name", "frames", "render": fn(canvas_factory, i)->Canvas}]
# A static shot's render is called only once.
# ---------------------------------------------------------------------------

class Ctx:
    def __init__(self, w, h, enc, seconds):
        self.w, self.h, self.enc, self.seconds = w, h, enc, seconds
        self.s = 2 * max(1, round(h / 540))  # Font size (even)
        self.label = gray(100.0 if enc.transfer != "sdr" else 90.0)

    def new(self, bg=0.0):
        c = Canvas(self.w, self.h, self.enc)
        if bg:
            c.fill(0, 0, self.w, self.h, gray(bg))
        else:
            c.fill(0, 0, self.w, self.h, ycc=(64, 512, 512))
        return c

    def frames(self, sec):
        return max(1, int(round(sec * FPS)))

    def title(self, c, s, rgb=None):
        c.text(self.s * 4, self.s * 3, s, rgb or self.label, self.s)


def patch_grid(ctx, c, items, x0, y0, x1, y1, cols, label_rgb, gap_ratio=0.12):
    """items: [(rgb, label)], 网格排列, 标签在色块下方"""
    rows = math.ceil(len(items) / cols)
    cw = (x1 - x0) / cols
    rh = (y1 - y0) / rows
    lh = 9 * ctx.s
    for i, (rgb, label) in enumerate(items):
        r, col = divmod(i, cols)
        px0 = x0 + col * cw + cw * gap_ratio / 2
        px1 = x0 + (col + 1) * cw - cw * gap_ratio / 2
        py0 = y0 + r * rh + rh * gap_ratio / 2
        py1 = y0 + (r + 1) * rh - lh - rh * gap_ratio / 2
        c.fill(int(px0), int(py0), int(px1), int(py1), rgb)
        if label:
            tw = text_width(label, ctx.s)
            c.text(int((px0 + px1 - tw) / 2), int(py1 + ctx.s * 2), label, label_rgb, ctx.s)


def pat_gray(ctx, tag=""):
    enc = ctx.enc
    if enc.transfer == "sdr":
        levels = [0, 0.1, 0.5, 1, 2, 5, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100]
    else:
        levels = [0, 0.1, 0.5, 1, 2, 5, 10, 20, 50, 100, 203, 300, 400, 500, 600,
                  800, 1000, 1200, 1500, 2000, 3000, 4000, 10000]

    def render(_i):
        c = ctx.new()
        w, h = ctx.w, ctx.h
        ctx.title(c, "GRAY %s NITS %s" % (enc.transfer.upper(), tag))
        patch_grid(ctx, c, [(gray(l), fmt_nits(l)) for l in levels],
                   w * 0.02, h * 0.08, w * 0.98, h * 0.62, math.ceil(len(levels) / 2), ctx.label)
        # Full-range signal ramp (0 -> 1, signal domain)
        c.hgradient(int(w * 0.03), int(h * 0.67), int(w * 0.97), int(h * 0.77),
                    lambda t: (t, t, t), domain="signal")
        c.text(int(w * 0.03), int(h * 0.775), "SIGNAL 0-100%", ctx.label, ctx.s)
        # Highlight ramp: HDR 1000 -> 10000 nits (signal domain), SDR/HLG 50% -> 100% signal
        if enc.transfer == "pq":
            a, b = pq_encode(1000), 1.0
            lab = "HIGHLIGHT 1000-10000 NITS"
        else:
            a, b = 0.5, 1.0
            lab = "SIGNAL 50-100%"
        c.hgradient(int(w * 0.03), int(h * 0.83), int(w * 0.97), int(h * 0.93),
                    lambda t: (a + (b - a) * t,) * 3, domain="signal")
        c.text(int(w * 0.03), int(h * 0.935), lab, ctx.label, ctx.s)
        return c

    return [{"name": "gray", "frames": ctx.frames(ctx.seconds), "render": render, "static": True}]


def pat_dark(ctx, tag=""):
    levels = [0, 0.005, 0.01, 0.02, 0.05, 0.1, 0.2, 0.3, 0.5, 0.75, 1, 1.5, 2, 3, 5]
    lab = gray(10.0)

    def render(_i):
        c = ctx.new()
        w, h = ctx.w, ctx.h
        ctx.title(c, "DARK %s NITS" % ctx.enc.transfer.upper(), lab)
        patch_grid(ctx, c, [(gray(l), fmt_nits(l)) for l in levels],
                   w * 0.02, h * 0.08, w * 0.98, h * 0.58, 8, lab)
        c.hgradient(int(w * 0.03), int(h * 0.64), int(w * 0.97), int(h * 0.76),
                    lambda t: gray(5.0 * t))
        c.text(int(w * 0.03), int(h * 0.77), "0-5 NITS LINEAR", lab, ctx.s)
        c.hgradient(int(w * 0.03), int(h * 0.83), int(w * 0.97), int(h * 0.93),
                    lambda t: gray(1.0 * t))
        c.text(int(w * 0.03), int(h * 0.935), "0-1 NITS LINEAR", lab, ctx.s)
        return c

    return [{"name": "dark", "frames": ctx.frames(ctx.seconds), "render": render, "static": True}]


HUES = [("R", (1, 0, 0)), ("G", (0, 1, 0)), ("B", (0, 0, 1)),
        ("C", (0, 1, 1)), ("M", (1, 0, 1)), ("Y", (1, 1, 0))]


def pat_color(ctx, tag=""):
    level = 203.0 if ctx.enc.transfer != "sdr" else 80.0
    gamuts = ["2020", "P3", "709"]
    sats = [0.25, 0.5, 0.75, 1.0]

    def render(_i):
        c = ctx.new(bg=5.0 if ctx.enc.transfer != "sdr" else 4.0)
        w, h = ctx.w, ctx.h
        ctx.title(c, "COLOR %s  PEAK %s NITS" % (ctx.enc.transfer.upper(), fmt_nits(level)))
        x0, x1, y0, y1 = w * 0.05, w * 0.98, h * 0.14, h * 0.97
        gw = (x1 - x0) / len(gamuts)
        for gi, g in enumerate(gamuts):
            gx0 = x0 + gi * gw
            lab = "BT" + g if g != "P3" else "P3-D65"
            c.text(int(gx0 + gw * 0.04), int(h * 0.075), lab, ctx.label, ctx.s)
            items = []
            for _hn, prim in HUES:
                for s in sats:
                    items.append((gamut_color(g, prim, s, level), "%d%%" % int(s * 100)))
            patch_grid(ctx, c, items, gx0, y0, gx0 + gw, y1, len(sats), ctx.label, gap_ratio=0.16)
        rh = (y1 - y0) / len(HUES)
        for hi, (hn, _p) in enumerate(HUES):
            c.text(int(w * 0.015), int(y0 + rh * hi + rh * 0.3), hn, ctx.label, ctx.s)
        return c

    return [{"name": "color", "frames": ctx.frames(ctx.seconds), "render": render, "static": True}]


def pat_window(ctx, tag=""):
    """10% 面积窗口, 依次显示各亮度, 用于校色仪测量"""
    peak = ctx.enc.peak()
    levels = [l for l in [100, 203, 400, 600, 800, 1000, 1500, 2000, 4000, 10000] if l <= peak]
    per = max(2.0, ctx.seconds / 3)
    shots = []
    for l in levels:
        def render(_i, l=l):
            c = ctx.new()
            w, h = ctx.w, ctx.h
            side = math.sqrt(0.10 * w * h)
            c.fill(int((w - side) / 2), int((h - side) / 2), int((w + side) / 2), int((h + side) / 2), gray(l))
            c.text(ctx.s * 4, h - ctx.s * 12, "WINDOW 10%% %s NITS" % fmt_nits(l), gray(20.0), ctx.s)
            return c
        shots.append({"name": "win%s" % fmt_nits(l), "frames": ctx.frames(per), "render": render, "static": True})
    return shots


def pat_shots(ctx, tag=""):
    """亮度差异很大的连续镜头, 用于检查 DV/HDR10+ 动态元数据"""
    w, h = ctx.w, ctx.h
    per = max(2.0, ctx.seconds / 2.5)

    def scene(no, bg, ramp_max, patches):
        def render(_i):
            c = ctx.new(bg=bg)
            ctx.title(c, "SHOT %d  BG %s  PEAK %s NITS" % (no, fmt_nits(bg), fmt_nits(max([ramp_max] + patches))),
                      gray(min(100.0, max(20.0, bg * 2))))
            c.hgradient(int(w * 0.05), int(h * 0.2), int(w * 0.95), int(h * 0.4),
                        lambda t: gray(ramp_max * t ** 2.2))
            items = [(gray(p), fmt_nits(p)) for p in patches]
            patch_grid(ctx, c, items, w * 0.05, h * 0.5, w * 0.95, h * 0.9, len(items),
                       gray(min(100.0, max(20.0, bg * 2))))
            # Skin-tone reference patches (warm colours inside P3, ~ mid brightness)
            skin_level = max(bg, 5.0) * 1.6
            skin = tuple(v * skin_level for v in (1.0, 0.75, 0.62))
            c.fill(int(w * 0.8), int(h * 0.05), int(w * 0.95), int(h * 0.15), skin)
            return c
        return render

    defs = [
        (1, 1.0, 50.0, [0.5, 2, 10, 25, 50]),
        (2, 10.0, 4000.0, [100, 400, 1000, 2000, 4000]),
        (3, 400.0, 1000.0, [600, 1000, 2000, 3000, 4000]),
        (4, 1.0, 50.0, [0.5, 2, 10, 25, 50]),
    ]
    return [{"name": "shot%d" % d[0], "frames": ctx.frames(per), "render": scene(*d), "static": True}
            for d in defs]


def pat_avsync(ctx, tag=""):
    """每秒一次闪光 + 同步蜂鸣; 移动竖条检查掉帧/抖动; 帧号用于拖动进度检查"""
    w, h, s = ctx.w, ctx.h, ctx.s
    total = ctx.frames(max(ctx.seconds * 3, 10))
    flash_nits = min(1000.0, ctx.enc.peak())
    bar_nits = 203.0 if ctx.enc.transfer != "sdr" else 80.0
    base_holder = {}

    def is_flash(i):
        t0 = (i - 1) * FPS_DEN / FPS_NUM
        t1 = i * FPS_DEN / FPS_NUM
        return i == 0 or int(t1) != int(t0)

    def render(i):
        base = base_holder.get("c")
        if base is None:
            base = ctx.new(bg=5.0)
            ctx.title(base, "AV SYNC  FLASH = BEEP  %s" % ctx.enc.transfer.upper())
            # Scale marks
            for k in range(0, 33):
                x = int(w * 0.04 + (w * 0.92) * k / 32)
                base.fill(x, int(h * 0.82), x + s, int(h * 0.86), gray(50.0))
            base_holder["c"] = base
        c = base.copy()
        bw = _e(w / 96)
        step = _e(w / 240) or 2
        x = (i * step) % (w - bw)
        c.fill(x, int(h * 0.62), x + bw, int(h * 0.80), gray(bar_nits))
        sec = i * FPS_DEN / FPS_NUM
        c.text(int(w * 0.04), int(h * 0.12), "FRAME %05d" % i, ctx.label, s * 2)
        c.text(int(w * 0.04), int(h * 0.22), "TIME %07.3f" % sec, ctx.label, s * 2)
        if is_flash(i):
            side = int(h * 0.25)
            c.fill(int(w / 2 - side), int(h * 0.30), int(w / 2 + side), int(h * 0.30) + side, gray(flash_nits))
        return c

    flashes = [i for i in range(total) if is_flash(i)]
    return [{"name": "avsync", "frames": total, "render": render, "static": False,
             "beeps": [i * FPS_DEN / FPS_NUM for i in flashes]}]


PATTERNS = {
    "gray": pat_gray, "dark": pat_dark, "color": pat_color,
    "window": pat_window, "shots": pat_shots, "avsync": pat_avsync,
}

# ---------------------------------------------------------------------------
# Format definitions
# ---------------------------------------------------------------------------

P3_MD = "G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)"
P3_CHROMA = "0.680,0.320,0.265,0.690,0.150,0.060"


def hdr10_meta(peak):
    return {"max_lum": peak, "min_lum": 0.005, "maxcll": peak, "maxfall": 400}


FORMATS = {
    # id: (description, transfer, kind, hdr10 metadata, dv profile)
    "F0-SDR":        ("SDR BT.709 对照组", "sdr", "plain", None, None),
    "F1-HDR10":      ("HDR10, MDCV 4000 nits / MaxCLL 4000", "pq", "plain", hdr10_meta(4000), None),
    "F1-HDR10-m1000": ("HDR10, MDCV/MaxCLL 1000 (元数据变体)", "pq", "plain", hdr10_meta(1000), None),
    "F1-HDR10-m10000": ("HDR10, MDCV/MaxCLL 10000 (元数据变体)", "pq", "plain", hdr10_meta(10000), None),
    "F1b-HDR10-nometa": ("HDR10, 无 MDCV/MaxCLL", "pq", "plain", None, None),
    "F2-HLG":        ("HLG", "hlg", "plain", None, None),
    "F5-DV81":       ("Dolby Vision 8.1 (HDR10 兼容, 逐镜头 L1)", "pq", "dv", hdr10_meta(4000), "8.1"),
    "F6-DV84":       ("Dolby Vision 8.4 (HLG 兼容)", "hlg", "dv", None, "8.4"),
}

# Which format × pattern combinations to generate
SUITE = {
    "F0-SDR": ["gray", "dark", "color", "avsync"],
    "F1-HDR10": ["gray", "dark", "color", "window", "shots", "avsync"],
    "F1-HDR10-m1000": ["gray"],
    "F1-HDR10-m10000": ["gray"],
    "F1b-HDR10-nometa": ["gray", "shots"],
    "F2-HLG": ["gray", "dark", "color", "avsync"],
    "F5-DV81": ["gray", "dark", "color", "window", "shots", "avsync"],
    "F6-DV84": ["gray", "color", "shots", "avsync"],
}

EXPECT = {
    "gray": "色块亮度应与标注一致 (超出屏幕能力的部分平滑滚降而非截断); 两条斜坡应平滑无色带; 0 应为纯黑",
    "dark": "0.005~5 nits 色块应能逐级分辨, 0 为纯黑, 暗部不发灰; 斜坡无色带",
    "color": "2020/P3/709 三组颜色应有可见差异 (2020 > P3 > 709 饱和); 不应整体偏淡或过饱和",
    "window": "10% 窗口亮度序列, 用校色仪测中心亮度; 与 QuickTime 参考对比",
    "shots": "4 个镜头亮度差异很大; 镜头 1 与 4 内容相同, 应显示一致; DV 版本应与 HDR10 版本在高光处理上有区别 (逐镜头元数据)",
    "avsync": "闪光与蜂鸣应同时出现; 竖条匀速移动无跳帧; 拖动进度后帧号/时间正确; 在 0.5x/1.5x/2x 下仍同步",
}

# ---------------------------------------------------------------------------
# External tools
# ---------------------------------------------------------------------------

def _find(tool):
    """优先 Homebrew (避免 /usr/local/bin 下的旧版), 再找 PATH, 最后找 MKVToolNix.app"""
    import glob
    for c in ["/opt/homebrew/bin/" + tool]:
        if os.access(c, os.X_OK):
            return c
    p = shutil.which(tool)
    if p:
        return p
    if tool == "mkvmerge":
        apps = sorted(glob.glob("/Applications/MKVToolNix*.app/Contents/MacOS/mkvmerge"))
        if apps:
            return apps[-1]
    return None


def need(tool):
    p = _find(tool)
    if not p:
        sys.exit("缺少工具: %s\n  macOS: brew install ffmpeg mkvtoolnix dovi_tool" % tool)
    return p


def run(cmd, **kw):
    r = subprocess.run(cmd, capture_output=True, text=True, **kw)
    if r.returncode != 0:
        sys.stderr.write("命令失败: %s\n%s\n" % (" ".join(cmd), (r.stderr or r.stdout)[-3000:]))
        raise SystemExit(1)
    return r.stdout


def tool_versions():
    out = {}
    for t, args in (("ffmpeg", ["-version"]), ("dovi_tool", ["--version"]), ("mkvmerge", ["--version"])):
        p = _find(t)
        if p:
            first = subprocess.run([p] + args, capture_output=True, text=True).stdout.splitlines()[:1]
            out[t] = first[0] if first else "?"
    return out


def x265_params(fmt_id, quick):
    _desc, transfer, kind, meta, _dv = FORMATS[fmt_id]
    p = ["crf=%d" % (16 if quick else 10), "keyint=24", "min-keyint=24", "open-gop=0",
         "repeat-headers=1", "info=0", "log-level=error"]
    if transfer == "sdr":
        p += ["colorprim=bt709", "transfer=bt709", "colormatrix=bt709", "range=limited"]
    elif transfer == "hlg":
        p += ["colorprim=bt2020", "transfer=arib-std-b67", "colormatrix=bt2020nc", "range=limited"]
    else:
        p += ["colorprim=bt2020", "transfer=smpte2084", "colormatrix=bt2020nc", "range=limited"]
    if meta:
        p += ["hdr10=1", "master-display=%sL(%d,%d)" % (P3_MD, meta["max_lum"] * 10000, int(meta["min_lum"] * 10000)),
              "max-cll=%d,%d" % (meta["maxcll"], meta["maxfall"])]
    if kind == "dv":
        p += ["vbv-bufsize=60000", "vbv-maxrate=60000"]  # DV 8.x bit-rate constraints (level 5.1 high)
    return ":".join(p)


def encode_hevc(shots, ctx, fmt_id, out_hevc, quick):
    ff = need("ffmpeg")
    cmd = [ff, "-hide_banner", "-loglevel", "error", "-y",
           "-f", "rawvideo", "-pix_fmt", "yuv420p10le", "-s", "%dx%d" % (ctx.w, ctx.h),
           "-framerate", "%d/%d" % (FPS_NUM, FPS_DEN), "-i", "pipe:0",
           "-c:v", "libx265", "-preset", "ultrafast" if quick else "medium",
           "-x265-params", x265_params(fmt_id, quick), "-f", "hevc", out_hevc]
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE)
    n = 0
    try:
        for shot in shots:
            if shot["static"]:
                fb = shot["render"](0).frame_bytes()
                for _ in range(shot["frames"]):
                    proc.stdin.write(fb)
                    n += 1
            else:
                for i in range(shot["frames"]):
                    proc.stdin.write(shot["render"](i).frame_bytes())
                    n += 1
                    if i % 48 == 0 and sys.stdout.isatty():
                        sys.stdout.write("\r    帧 %d/%d" % (i, shot["frames"]))
                        sys.stdout.flush()
        proc.stdin.close()
    except BrokenPipeError:
        pass
    if proc.wait() != 0:
        raise SystemExit("ffmpeg 编码失败: %s" % out_hevc)
    return n


def write_beeps_wav(path, beeps, total_sec, rate=48000):
    n = int(total_sec * rate)
    buf = array.array("h", bytes(2 * n))
    blen = int(0.040 * rate)
    for t in beeps:
        s0 = int(round(t * rate))
        for k in range(blen):
            if s0 + k < n:
                env = min(1.0, k / 48, (blen - k) / 48)  # 1 ms fade in/out
                buf[s0 + k] = int(12000 * env * math.sin(2 * math.pi * 1000 * k / rate))
    with wave.open(path, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(rate)
        stereo = array.array("h")
        for v in buf:
            stereo.append(v)
            stereo.append(v)
        if sys.byteorder != "little":
            stereo.byteswap()
        wf.writeframes(stereo.tobytes())


def dv_generate(shots_stats, fmt_id, tmp):
    _d, _t, _k, meta, profile = FORMATS[fmt_id]
    m = meta or hdr10_meta(1000)
    cfg = {
        "cm_version": "V40",
        "profile": profile,
        "level6": {"max_display_mastering_luminance": int(m["max_lum"]),
                   "min_display_mastering_luminance": 50,  # 0.005 nits (in 0.0001 units)
                   "max_content_light_level": int(m["maxcll"]),
                   "max_frame_average_light_level": int(m["maxfall"])},
        "default_metadata_blocks": [{"Level9": {"length": 1, "source_primary_index": 0}}],
        "shots": [],
    }
    start = 0
    for frames, l1 in shots_stats:
        cfg["shots"].append({"start": start, "duration": frames, "metadata_blocks": [{"Level1": l1}]})
        start += frames
    jp = os.path.join(tmp, "dv.json")
    with open(jp, "w") as f:
        json.dump(cfg, f, indent=1)
    rpu = os.path.join(tmp, "RPU.bin")
    run([need("dovi_tool"), "generate", "-j", jp, "-o", rpu])
    return rpu, cfg


def mkv_color_args(transfer, meta):
    if transfer is None:  # Unspecified in the source (e.g. DV P5): left as is; the player is not "helped" with extra information
        return []
    tc = {"sdr": 1, "hlg": 18, "pq": 16}[transfer]
    prim, mat = (1, 1) if transfer == "sdr" else (9, 9)
    a = ["--color-matrix-coefficients", "0:%d" % mat, "--color-range", "0:1",
         "--color-transfer-characteristics", "0:%d" % tc, "--color-primaries", "0:%d" % prim]
    if meta:
        a += ["--max-content-light", "0:%d" % meta["maxcll"], "--max-frame-light", "0:%d" % meta["maxfall"],
              "--chromaticity-coordinates", "0:" + P3_CHROMA, "--white-color-coordinates", "0:0.3127,0.3290",
              "--max-luminance", "0:%g" % meta["max_lum"], "--min-luminance", "0:%g" % meta["min_lum"]]
    return a


def mux(hevc, out_base, transfer, meta, is_dv, audio=None, fps=None):
    """fps: (分子, 分母)。裸 HEVC 没有时间戳, 帧率必须和源一致, 否则播放速度会错。"""
    num, den = fps or (FPS_NUM, FPS_DEN)
    mkv = out_base + ".mkv"
    cmd = [need("mkvmerge"), "-q", "-o", mkv, "--default-duration", "0:%d/%dp" % (num, den)]
    cmd += mkv_color_args(transfer, meta) + [hevc]
    if audio:
        cmd += [audio]
    run(cmd)
    outs = [mkv]
    tags = ["hvc1", "dvh1"] if is_dv else ["hvc1"]
    for tag in tags:
        mp4 = out_base + ("_%s.mp4" % tag if is_dv else ".mp4")
        run([need("ffmpeg"), "-hide_banner", "-loglevel", "error", "-y", "-i", mkv, "-map", "0",
             "-c", "copy", "-tag:v", tag, "-strict", "unofficial", "-movflags", "+faststart", mp4])
        outs.append(mp4)
    return outs


# ---------------------------------------------------------------------------
# Probing
# ---------------------------------------------------------------------------

def probe(path):
    ffprobe = need("ffprobe")
    out = subprocess.run([ffprobe, "-v", "error", "-select_streams", "v:0", "-show_streams",
                          "-of", "json", path], capture_output=True, text=True).stdout
    st = (json.loads(out or "{}").get("streams") or [{}])[0]
    info = {
        "codec": st.get("codec_name"),
        "tag": st.get("codec_tag_string") if st.get("codec_tag_string", "").isalnum() else "-",
        "size": "%sx%s" % (st.get("width"), st.get("height")), "pix_fmt": st.get("pix_fmt"),
        "transfer": st.get("color_transfer"), "primaries": st.get("color_primaries"),
        "matrix": st.get("color_space"),
    }
    for sd in st.get("side_data_list", []) or []:
        t = sd.get("side_data_type", "")
        if "DOVI" in t or "Dolby" in t:
            info["dv"] = "P%s.%s rpu=%s el=%s bl=%s" % (sd.get("dv_profile"), sd.get("dv_bl_signal_compatibility_id"),
                                                    sd.get("rpu_present_flag"), sd.get("el_present_flag"),
                                                    sd.get("bl_present_flag"))
            info["dv_profile"] = sd.get("dv_profile")
            info["dv_compat"] = sd.get("dv_bl_signal_compatibility_id")
        elif "Mastering" in t:
            info["mdcv"] = "max_lum=%s" % sd.get("max_luminance")
        elif "Content light" in t:
            info["clli"] = "maxcll=%s" % sd.get("max_content")
    # Dynamic metadata can only be seen on frames
    fout = subprocess.run([ffprobe, "-v", "error", "-select_streams", "v:0", "-read_intervals", "%+#3",
                           "-show_frames", "-show_entries", "frame=side_data_list", "-of", "json", path],
                          capture_output=True, text=True).stdout
    try:
        fr = json.loads(fout).get("frames", [])
    except ValueError:
        fr = []
    types = {sd.get("side_data_type") for f in fr for sd in f.get("side_data_list", []) or []}
    if any("2094-40" in (t or "") for t in types):
        info["hdr10plus"] = True
    if any("Dolby Vision RPU" in (t or "") for t in types):
        info["dv_rpu_frames"] = True
    return info


# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------

def cmd_generate(a):
    for t in ("ffmpeg", "ffprobe", "mkvmerge", "dovi_tool"):
        need(t)
    for t, v in tool_versions().items():
        print("%-10s %s  (%s)" % (t, v, _find(t)))
    w, h = {"2160": (3840, 2160), "1080": (1920, 1080)}[a.res]
    os.makedirs(a.out, exist_ok=True)
    only = set(a.only.split(",")) if a.only else None
    manifest = {"generator": "gen_testsuite.py", "resolution": "%dx%d" % (w, h),
                "fps": "%d/%d" % (FPS_NUM, FPS_DEN), "tools": tool_versions(), "files": []}
    jobs = [(f, p) for f, ps in SUITE.items() for p in ps]
    if only:
        jobs = [(f, p) for f, p in jobs if f in only or p in only or ("%s_%s" % (f, p)) in only]
    if not jobs:
        sys.exit("--only 没有匹配任何组合, 用 `list` 查看")
    for n, (fmt_id, pat) in enumerate(jobs, 1):
        desc, transfer, kind, meta, dvp = FORMATS[fmt_id]
        print("[%d/%d] %s × %s" % (n, len(jobs), fmt_id, pat))
        enc = Encoder(transfer)
        ctx = Ctx(w, h, enc, a.seconds)
        shots = PATTERNS[pat](ctx, tag=fmt_id.split("-", 1)[1])
        with tempfile.TemporaryDirectory(dir=a.out) as tmp:
            hevc = os.path.join(tmp, "v.hevc")
            frames = encode_hevc(shots, ctx, fmt_id, hevc, a.quick)
            if sys.stdout.isatty():
                sys.stdout.write("\r\033[K")
            dvcfg = None
            if kind == "dv":
                # L1 statistics are computed on the PQ version of the picture (8.4's base layer is HLG, but L1 stays in the PQ domain)
                pctx = Ctx(w, h, Encoder("pq"), a.seconds)
                pshots = PATTERNS[pat](pctx, tag="")
                stats = []
                for s in pshots:
                    if s["static"]:
                        l1 = s["render"](0).l1_stats()
                    else:  # Dynamic pictures: union of the first frame and the flash frame
                        l1a, l1b = s["render"](1).l1_stats(), s["render"](0).l1_stats()
                        l1 = {"min_pq": min(l1a["min_pq"], l1b["min_pq"]),
                              "max_pq": max(l1a["max_pq"], l1b["max_pq"]), "avg_pq": l1a["avg_pq"]}
                    stats.append((s["frames"], l1))
                rpu, dvcfg = dv_generate(stats, fmt_id, tmp)
                inj = os.path.join(tmp, "v_dv.hevc")
                run([need("dovi_tool"), "inject-rpu", "-i", hevc, "--rpu-in", rpu, "-o", inj])
                hevc = inj
            audio = None
            if any(s.get("beeps") for s in shots):
                wav = os.path.join(tmp, "a.wav")
                beeps = [b for s in shots for b in s.get("beeps", [])]
                write_beeps_wav(wav, beeps, frames / FPS)
                # ALAC: no encoder delay (AAC has a 1024-sample priming delay, which would make the beep about 21 ms late after remuxing)
                audio = os.path.join(tmp, "a.m4a")
                run([need("ffmpeg"), "-hide_banner", "-loglevel", "error", "-y", "-i", wav,
                     "-c:a", "alac", audio])
            base = os.path.join(a.out, "%s_%s" % (fmt_id, pat))
            outs = mux(hevc, base, transfer, meta, kind == "dv", audio)
        for o in outs:
            info = probe(o)
            entry = {"file": os.path.basename(o), "format": fmt_id, "format_desc": desc, "pattern": pat,
                     "expect": EXPECT[pat], "frames": frames, "probe": info}
            if dvcfg:
                entry["dv_l1"] = [s["metadata_blocks"][0]["Level1"] for s in dvcfg["shots"]]
            manifest["files"].append(entry)
            flag = ""
            if kind == "dv" and not info.get("dv_profile"):
                flag = "  ⚠ 未检测到 DV 配置记录"
            print("    %-40s %s %s%s" % (os.path.basename(o), info.get("tag"), info.get("dv", info.get("transfer")), flag))
    mpath = os.path.join(a.out, "manifest.json")
    old = []
    if os.path.exists(mpath) and only:
        try:
            with open(mpath) as f:
                old = [e for e in json.load(f).get("files", [])
                       if e["file"] not in {x["file"] for x in manifest["files"]}]
        except (ValueError, KeyError):
            old = []
    manifest["files"] = old + manifest["files"]
    with open(mpath, "w") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=1)
    write_readme(a.out, manifest)
    print("完成: %d 个文件 -> %s" % (len(manifest["files"]), a.out))


def write_readme(out, manifest):
    lines = ["# 测试片源", "", "由 `scripts/gen_testsuite.py` 生成。分辨率 %s, %s fps。" % (
        manifest["resolution"], manifest["fps"]), "", "工具版本: " + "; ".join(
        "%s" % v for v in manifest.get("tools", {}).values()), "", "## 每种画面应该看到什么", ""]
    for k, v in EXPECT.items():
        lines.append("- **%s**: %s" % (k, v))
    lines += ["", "## 文件", "", "| 文件 | 格式 | 封装/标签 | 探测结果 |", "|---|---|---|---|"]
    for e in manifest["files"]:
        p = e.get("probe", {})
        lines.append("| %s | %s | %s | %s |" % (e["file"], e.get("format_desc", e.get("format")), p.get("tag"),
                                                p.get("dv") or p.get("transfer")))
    lines += ["", "MP4 版本可用 QuickTime 播放作为参考画面。DV 的 MP4 同时提供 hvc1 和 dvh1 两种标签,",
              "用来确认 QuickTime/AVFoundation 接受哪种。", ""]
    with open(os.path.join(out, "README.md"), "w") as f:
        f.write("\n".join(lines))


def cmd_import(a):
    for t in ("ffmpeg", "ffprobe", "mkvmerge"):
        need(t)
    os.makedirs(a.out, exist_ok=True)
    src = probe(a.input)
    print("源文件: %s" % json.dumps(src, ensure_ascii=False))
    if src.get("codec") == "av1":
        # AV1 needs no DV/RPU handling: remuxed directly with ffmpeg (colour and HDR metadata kept)
        base = os.path.join(a.out, a.name)
        outs = []
        for ext in ("mkv", "mp4"):
            o = "%s.%s" % (base, ext)
            cmd = [need("ffmpeg"), "-hide_banner", "-loglevel", "error", "-y"]
            if a.start:
                cmd += ["-ss", str(a.start)]
            cmd += ["-i", a.input, "-t", str(a.duration), "-map", "0:v:0"]
            if a.with_audio:
                cmd += ["-map", "0:a?"]
            run(cmd + ["-c", "copy", o])
            outs.append(o)
        for o in outs:
            info = probe(o)
            print("  %-40s %s %s" % (os.path.basename(o), info.get("tag"), info.get("transfer")))
        return
    if src.get("codec") != "hevc":
        sys.exit("目前只支持 HEVC 和 AV1 片源 (检测到 %s)" % src.get("codec"))
    # Read the source's static HDR metadata and write it into the MKV
    raw = subprocess.run([need("ffprobe"), "-v", "error", "-select_streams", "v:0", "-show_streams",
                          "-of", "json", a.input], capture_output=True, text=True).stdout
    st = json.loads(raw)["streams"][0]
    try:
        fps = tuple(int(x) for x in st.get("r_frame_rate", "").split("/"))
        assert len(fps) == 2 and fps[0] > 0 and fps[1] > 0
    except (ValueError, AssertionError):
        sys.exit("读不到源文件帧率 (r_frame_rate=%s)" % st.get("r_frame_rate"))
    print("帧率: %d/%d" % fps)
    meta = None

    def frac(v):
        try:
            n, d = str(v).split("/")
            return float(n) / float(d)
        except ValueError:
            return float(v)
    for sd in st.get("side_data_list", []) or []:
        if "Mastering" in sd.get("side_data_type", ""):
            meta = meta or {}
            meta["max_lum"] = frac(sd["max_luminance"])
            meta["min_lum"] = frac(sd["min_luminance"])
        if "Content light" in sd.get("side_data_type", ""):
            meta = meta or {}
            meta["maxcll"], meta["maxfall"] = sd.get("max_content", 0), sd.get("max_average", 0)
    if meta:
        meta.setdefault("maxcll", int(meta.get("max_lum", 1000)))
        meta.setdefault("maxfall", 400)
        meta.setdefault("max_lum", meta["maxcll"])
        meta.setdefault("min_lum", 0.005)
    transfer = {"smpte2084": "pq", "arib-std-b67": "hlg", "bt709": "sdr"}.get(src.get("transfer"))
    is_dv = bool(src.get("dv_profile") or src.get("dv_rpu_frames"))

    with tempfile.TemporaryDirectory(dir=a.out) as tmp:
        hevc = os.path.join(tmp, "clip.hevc")
        cmd = [need("ffmpeg"), "-hide_banner", "-loglevel", "error", "-y"]
        if a.start:
            cmd += ["-ss", str(a.start)]
        cmd += ["-i", a.input, "-t", str(a.duration), "-map", "0:v:0", "-c:v", "copy",
                "-bsf:v", "hevc_mp4toannexb", "-f", "hevc", hevc]
        run(cmd)
        audio = None
        if a.with_audio:
            audio = os.path.join(tmp, "audio.mka")
            cmd = [need("ffmpeg"), "-hide_banner", "-loglevel", "error", "-y"]
            if a.start:
                cmd += ["-ss", str(a.start)]
            cmd += ["-i", a.input, "-t", str(a.duration), "-map", "0:a?", "-c", "copy", audio]
            run(cmd)
        base = os.path.join(a.out, a.name)
        outs = mux(hevc, base, transfer, meta, is_dv, audio, fps)
        if src.get("dv_profile") == 7:
            if not _find("dovi_tool"):
                print("⚠ 没有 dovi_tool, 跳过 P7 -> P8.1 转换")
            else:
                conv = os.path.join(tmp, "clip_p81.hevc")
                run([need("dovi_tool"), "-m", "2", "convert", "--discard", hevc, "-o", conv])
                outs += mux(conv, base + "_to81", "pq", meta, True, audio, fps)
    for o in outs:
        info = probe(o)
        print("  %-40s %s %s" % (os.path.basename(o), info.get("tag"), info.get("dv", info.get("transfer"))))
    if a.duration and a.duration > 120:
        print("提示: 片段较长, 公开仓库里不要提交真实片源。")


def cmd_list(_a):
    for f, ps in SUITE.items():
        print("%-18s %-44s %s" % (f, FORMATS[f][0], ", ".join(ps)))
    print("\n画面: " + ", ".join(PATTERNS))


def cmd_probe(a):
    for p in a.files:
        print(p)
        for k, v in probe(p).items():
            print("  %-14s %s" % (k, v))


def main():
    ap = argparse.ArgumentParser(description="macOS HDR 播放器测试片源生成器")
    sub = ap.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("generate", help="生成合成测试片源")
    g.add_argument("--out", default="testsuite")
    g.add_argument("--res", choices=["2160", "1080"], default="2160")
    g.add_argument("--seconds", type=float, default=10.0, help="静态画面时长 (秒), 默认 10")
    g.add_argument("--only", help="只生成指定格式/画面, 逗号分隔, 如 F5-DV81,gray 或 F1-HDR10_shots")
    g.add_argument("--quick", action="store_true", help="快速编码 (质量较低, 用于试跑)")
    g.set_defaults(fn=cmd_generate)
    i = sub.add_parser("import", help="从真实片源截取 (DV P5/P7、HDR10+ 等)")
    i.add_argument("input")
    i.add_argument("--name", required=True, help="输出文件名前缀, 如 F4-DV5_sample1")
    i.add_argument("--start", type=float, default=0)
    i.add_argument("--duration", type=float, default=60)
    i.add_argument("--with-audio", action="store_true")
    i.add_argument("--out", default="testsuite/real")
    i.set_defaults(fn=cmd_import)
    l = sub.add_parser("list", help="列出要生成的组合")
    l.set_defaults(fn=cmd_list)
    p = sub.add_parser("probe", help="查看文件的 HDR/DV 信息")
    p.add_argument("files", nargs="+")
    p.set_defaults(fn=cmd_probe)
    a = ap.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
