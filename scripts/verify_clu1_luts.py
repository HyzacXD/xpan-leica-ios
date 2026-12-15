#!/usr/bin/env python3
"""Data-level verification & golden-LUT cross-check for all 23 leica.apk CLU1 tone-*.lut files (H-F1).

Scope: verifies the shipped binary LUT files and a Python reference port of `ToneTable.map` /
`ToneMath.toned` against the 23 corresponding shipped PNG reference cubes
(`Sources/XPanLeica/Resources/luts/cl_*.png`). Note: this runs on CPU in Python — it validates
the file format, channel/axis layout, and reference math, not the Swift/Metal GPU shader directly.

Checks performed for all 23 looks (`tone-0.lut` .. `tone-22.lut`):
1. Exact CLU1 header (`0x434C5531`), grid dim (`32`/`33`), exact byte length, and finite domain.
2. B-major corner-axis dominance (`(n-1,0,0)` Red, `(0,n-1,0)` Green, `(0,0,n-1)` Blue).
3. Tetrahedral `ToneTable.map` matches shipped `cl_*.png` cubes to <0.50/255 MAD across 729 RGB
   probes, while R-major and B/R-swapped negative controls diverge by >40/255 MAD.
4. `ToneMath.toned` (`rgb` curve -> `luma` ratio curve -> `ToneMath.intensify(orig, curved, strength)`)
   validates `cameralook_tone_params.json` (`strength` in [1.0, 1.8]) and produces finite, bounded
   [0, 1], monotonic grayscale outputs with non-zero intensification vs the raw cube.
"""

from __future__ import annotations

import json
import math
import struct
import sys
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parent.parent
CLU_DIR = ROOT / "Sources/XPanLeica/Resources/leica_engine/cameralook"
PNG_DIR = ROOT / "Sources/XPanLeica/Resources/luts"
PARAMS_PATH = ROOT / "Sources/XPanLeica/Resources/leica_engine/cameralook_tone_params.json"

# Exact ToneCatalog.names() / CameraLookToneEngine.cluKeyOrder (0..22)
CLU_KEY_ORDER = [
    "cl_ricoh_gr3", "cl_sigma_bf", "cl_fuji_cc2", "cl_pearl", "cl_pocket",
    "cl_fuji_nn", "cl_fuji_nc", "cl_ricoh_pos", "cl_ricoh_neg", "cl_allround_400",
    "cl_hassel_blue", "cl_kodak_5207", "cl_fuji_cc", "cl_800t_cool", "cl_fuji_c200",
    "cl_canon_g7x2", "cl_kodak_5219", "cl_classic_u", "cl_canon_g12", "cl_kodak_64",
    "cl_portra_160", "cl_hassel_blue2", "cl_lumix_s9",
]


def clamp01(x: float) -> float:
    return 0.0 if x < 0.0 else (1.0 if x > 1.0 else x)


def parse_clu1(path: Path):
    raw = path.read_bytes()
    assert len(raw) >= 32, f"{path.name}: file too short ({len(raw)})"
    magic, n = struct.unpack(">II", raw[:8])
    assert magic == 0x434C5531, f"{path.name}: bad magic {hex(magic)}"
    assert n in (32, 33), f"{path.name}: unexpected grid dim {n}"
    min_d = struct.unpack(">fff", raw[8:20])
    max_d = struct.unpack(">fff", raw[20:32])
    for lo, hi in zip(min_d, max_d):
        assert math.isfinite(lo) and math.isfinite(hi) and hi > lo, f"{path.name}: invalid domain"
    expected = 32 + (n ** 3) * 12
    assert len(raw) == expected, f"{path.name}: size {len(raw)} != expected {expected}"
    floats = struct.unpack(f">{(n ** 3) * 3}f", raw[32:])
    return n, min_d, max_d, floats


def sample_clu1_tetrahedral(n: int, min_d, max_d, data, rgb, *, r_major: bool = False, swap_rb: bool = False):
    """Exact port of ToneTable.map (classes19.dex) & sample_clu1_tetrahedral (LeicaReferenceAndTone.swift)."""
    r = clamp01((rgb[0] - min_d[0]) / (max_d[0] - min_d[0])) * (n - 1)
    g = clamp01((rgb[1] - min_d[1]) / (max_d[1] - min_d[1])) * (n - 1)
    b = clamp01((rgb[2] - min_d[2]) / (max_d[2] - min_d[2])) * (n - 1)
    r0 = min(n - 2, int(r))
    g0 = min(n - 2, int(g))
    b0 = min(n - 2, int(b))
    fr, fg, fb = r - r0, g - g0, b - b0

    if not r_major:
        # B-major: ((b * n + g) * n + r) * 3
        sR, sG, sB = 3, n * 3, n * n * 3
    else:
        # Negative control: R-major ((r * n + g) * n + b) * 3
        sR, sG, sB = n * n * 3, n * 3, 3

    base = r0 * sR + g0 * sG + b0 * sB
    i111 = base + sR + sG + sB

    if fr >= fg:
        if fg >= fb:
            i1, i2, w1, w2, w3 = base + sR, base + sR + sG, fr, fg, fb
        elif fr >= fb:
            i1, i2, w1, w2, w3 = base + sR, base + sR + sB, fr, fb, fg
        else:
            i1, i2, w1, w2, w3 = base + sB, base + sR + sB, fb, fr, fg
    else:
        if fr >= fb:
            i1, i2, w1, w2, w3 = base + sG, base + sR + sG, fg, fr, fb
        elif fg >= fb:
            i1, i2, w1, w2, w3 = base + sG, base + sG + sB, fg, fb, fr
        else:
            i1, i2, w1, w2, w3 = base + sB, base + sG + sB, fb, fg, fr

    out = []
    for ch in range(3):
        c000 = data[base + ch]
        c1 = data[i1 + ch]
        c2 = data[i2 + ch]
        c111 = data[i111 + ch]
        val = (1.0 - w1) * c000 + (w1 - w2) * c1 + (w2 - w3) * c2 + w3 * c111
        out.append(clamp01(val))
    if swap_rb:
        return (out[2], out[1], out[0])
    return (out[0], out[1], out[2])


def load_png_cube(path: Path, size: int = 33, cols: int = 6):
    im = Image.open(path).convert("RGB")
    assert im.size == (size * cols, size * cols), f"{path.name}: unexpected size {im.size}"
    px = im.load()
    data = [0.0] * (size ** 3 * 3)
    dst = 0
    for b in range(size):
        ox = (b % cols) * size
        oy = (b // cols) * size
        for g in range(size):
            for r in range(size):
                rv, gv, bv = px[ox + r, oy + g]
                data[dst] = rv / 255.0
                data[dst + 1] = gv / 255.0
                data[dst + 2] = bv / 255.0
                dst += 3
    return data


def eval_curve(pts, x: float) -> float:
    x255 = clamp01(x) * 255.0
    if not pts or len(pts) < 4:
        return clamp01(x)
    if x255 <= pts[0]:
        return pts[1] / 255.0
    if x255 >= pts[-2]:
        return pts[-1] / 255.0
    for i in range(0, len(pts) - 2, 2):
        x0, y0, x1, y1 = pts[i], pts[i + 1], pts[i + 2], pts[i + 3]
        if x255 <= x1:
            t = clamp01((x255 - x0) / max(1e-4, x1 - x0))
            return (y0 + (y1 - y0) * t) / 255.0
    return clamp01(x)


def tone_intensify(orig: float, curved: float, strength: float) -> float:
    s = min(1.8, max(1.0, strength)) - 1.0
    d = s * (curved - orig)
    room = (1.0 - curved) if d >= 0.0 else curved
    if room > 1e-6:
        curved += (d * room) / (room + abs(d))
    return clamp01(curved)


def tone_math_toned(rgb, n, min_d, max_d, data, params):
    c = list(sample_clu1_tetrahedral(n, min_d, max_d, data, rgb))
    c = [eval_curve(params["rgb"], ch) for ch in c]
    y = 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2]
    yc = eval_curve(params["luma"], y)
    if y > 1e-6:
        c = [clamp01(ch * yc / y) for ch in c]
    else:
        c = [clamp01(yc)] * 3
    st = float(params["strength"])
    return tuple(tone_intensify(rgb[i], c[i], st) for i in range(3))


def main() -> int:
    params_all = json.loads(PARAMS_PATH.read_text(encoding="utf-8"))
    # 9x9x9 = 729 probe colors spanning full RGB cube
    grid = [i / 8.0 for i in range(9)]
    probes = [(r, g, b) for b in grid for g in grid for r in grid]

    worst_b_major_mad = 0.0
    min_neg_rmajor_mad = 999.0
    min_neg_swaprb_mad = 999.0

    for idx, key in enumerate(CLU_KEY_ORDER):
        lut_path = CLU_DIR / f"tone-{idx}.lut"
        png_path = PNG_DIR / f"{key}.png"
        assert lut_path.exists(), f"Missing {lut_path}"
        assert png_path.exists(), f"Missing {png_path}"
        assert key in params_all, f"Missing params for {key}"

        n, min_d, max_d, clu = parse_clu1(lut_path)

        # 1. Verify B-major corner-axis dominance
        def corner(r, g, b):
            off = ((b * n + g) * n + r) * 3
            return clu[off], clu[off + 1], clu[off + 2]

        rc, gc, bc = corner(n - 1, 0, 0), corner(0, n - 1, 0), corner(0, 0, n - 1)
        assert rc[0] > rc[1] and rc[0] > rc[2], f"{key}: R corner not red-dominant: {rc}"
        assert gc[1] > gc[0] and gc[1] > gc[2], f"{key}: G corner not green-dominant: {gc}"
        assert bc[2] > bc[0] and bc[2] > bc[1], f"{key}: B corner not blue-dominant: {bc}"

        # 2. Cross-check against shipped cl_*.png reference cube (8-bit 33^3)
        png = load_png_cube(png_path, size=33, cols=6)
        err_bmajor = err_rmajor = err_swaprb = 0.0
        for p in probes:
            ref = sample_clu1_tetrahedral(33, (0.0, 0.0, 0.0), (1.0, 1.0, 1.0), png, p)
            got_bm = sample_clu1_tetrahedral(n, min_d, max_d, clu, p)
            got_rm = sample_clu1_tetrahedral(n, min_d, max_d, clu, p, r_major=True)
            got_sw = sample_clu1_tetrahedral(n, min_d, max_d, clu, p, swap_rb=True)
            err_bmajor += sum(abs(a - b) for a, b in zip(ref, got_bm))
            err_rmajor += sum(abs(a - b) for a, b in zip(ref, got_rm))
            err_swaprb += sum(abs(a - b) for a, b in zip(ref, got_sw))

        denom = len(probes) * 3.0 / 255.0
        mad_bm = err_bmajor / denom
        mad_rm = err_rmajor / denom
        mad_sw = err_swaprb / denom
        worst_b_major_mad = max(worst_b_major_mad, mad_bm)
        min_neg_rmajor_mad = min(min_neg_rmajor_mad, mad_rm)
        min_neg_swaprb_mad = min(min_neg_swaprb_mad, mad_sw)

        # 3. Validate ToneMath.toned (curves + ToneMath.intensify) against cameralook_tone_params.json
        st = float(params_all[key]["strength"])
        assert 1.0 <= st <= 1.8, f"{key}: unexpected strength {st}"
        prev_gray_y = -1.0
        max_delta_vs_raw = 0.0
        for p in probes:
            got_bm = sample_clu1_tetrahedral(n, min_d, max_d, clu, p)
            got_t = tone_math_toned(p, n, min_d, max_d, clu, params_all[key])
            for ch in got_t:
                assert math.isfinite(ch) and 0.0 <= ch <= 1.0, f"{key}: out-of-range toned value {got_t}"
            max_delta_vs_raw = max(max_delta_vs_raw, max(abs(a - b) for a, b in zip(got_bm, got_t)))
            if p[0] == p[1] == p[2]:
                gy = 0.2126 * got_t[0] + 0.7152 * got_t[1] + 0.0722 * got_t[2]
                assert gy + 1e-4 >= prev_gray_y, f"{key}: non-monotonic toned grayscale {prev_gray_y} -> {gy}"
                prev_gray_y = gy
        assert mad_bm < 0.5, f"{key}: B-major raw MAD too high ({mad_bm:.3f} >= 0.50)"
        assert mad_rm > 40.0 and mad_sw > 40.0, f"{key}: negative controls did not diverge ({mad_rm:.1f}, {mad_sw:.1f})"
        assert max_delta_vs_raw > 0.01, f"{key}: ToneMath.toned produced no change over raw cube"
        print(
            f"  [{idx:02d}] {key:<16} n={n}  "
            f"MAD(B-maj={mad_bm:4.2f} vs R-maj={mad_rm:5.1f}, BGR={mad_sw:5.1f})  "
            f"toned(str={st:.2f}, maxΔ={max_delta_vs_raw:.2f})  OK"
        )

    print(
        f"\nPASS: All 23 CLU1 tone-*.lut verified! "
        f"Max raw B-major MAD={worst_b_major_mad:.2f}/255; "
        f"min negative-control MAD: R-major={min_neg_rmajor_mad:.1f}/255, BGR={min_neg_swaprb_mad:.1f}/255."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
