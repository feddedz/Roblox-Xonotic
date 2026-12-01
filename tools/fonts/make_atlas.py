#!/usr/bin/env python3
"""Glyph atlas images of the game's FreeType fonts, laid out exactly as ft2.c's Font_LoadMap builds its glyph maps.

  python3 tools/fonts/make_atlas.py [--vfs work/vfs-high] [--out work/fonts/atlas] [--font fonts/xolonium-regular.otf]
                                    [--sizes 8,10,12,14,16,20,24] [--outline 1] [--blur 1] [--hinting 2]

DarkPlaces renders each (font, real pixel size, 256-codepoint block) into one texture: 16 x 16 cells of
glyphSize = 2 * size + padding pixels; the glyph bitmap sits at (cell + gpad_l, cell + gpad_t); Font_Postprocess
then adds the r_font_postprocess_outline / _blur dark outline (Xonotic: outline 1, blur 1). engine/gl_draw.luau
computes the same layout (txmin .. tymax of each glyph) from the font tables, and platform/render/draw2d.luau draws
a glyph from an uploaded atlas with ImageRectOffset / ImageRectSize when env.glyphAtlas[map_identifier] is set.

This tool only WRITES FILES (PNG per map + atlas_index.json with map_identifier -> file, width, height). Nothing
is uploaded: an upload needs the owner's approval (and then the asset ids go into env.glyphAtlas).

Rasteriser: PIL's FreeType (ImageFont.truetype, native hinter, not DarkPlaces' r_font_hinting 2 autohinter), the
glyph placed in the bitmap box the engine computes (FT_PIX_FLOOR / FT_PIX_CEIL of the scaled bounding box, as
gl_draw.luau's FreeType stand-in), then the outline / blur pass ported from ft2.c Font_Postprocess
(L712-886). The intSize search (Font_SearchSize) uses the same table formula as the engine. Fallback fonts
(unifont for codepoints xolonium lacks) are rendered from the fallback face, as Font_LoadMap does.
Limits: Roblox images are at most 1024 px (a larger atlas would be downscaled on upload: its glyphs would blur;
sizes above ~30 px need 2 x 2 split maps, not done here); blocks above U+00FF are written only with --blocks.
"""
import argparse
import json
import math
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from tools.fonts.extract_metrics import read_face  # noqa: E402

MAXR = 8  # POSTPROCESS_MAXRADIUS


def mulfix(a, b):
    s = -1 if (a < 0) != (b < 0) else 1
    c = (abs(a) * abs(b) + 0x8000) >> 16
    return s * c


def divfix(a, b):
    s = -1 if (a < 0) != (b < 0) else 1
    return s * ((abs(a) * 65536 + abs(b) // 2) // abs(b))


def pix_floor(x):
    return x - x % 64


def search_size(face, size):
    """ft2.c Font_SearchSize: the largest intSize <= size whose size metrics height (rounded) fits"""
    s = size
    while True:
        ys = divfix(int(s) * 64, face["upem"])
        h = pix_floor(mulfix(face["height"], ys) + 32) >> 6
        if h <= size or s < 2:
            return s
        s -= 1


class PP:
    """ft2.c Font_Postprocess_Update / Font_Postprocess (the pixel pass)"""

    def __init__(self, outline, blur, sx=0.0, sy=0.0, sz=0.0):
        bound = lambda lo, v, hi: lo if v < lo else (hi if v > hi else v)  # noqa: E731
        self.outline, self.blur = outline, blur
        self.ol = bound(0, math.ceil(outline - sx), MAXR)
        self.orr = bound(0, math.ceil(outline + sx), MAXR)
        self.ot = bound(0, math.ceil(outline - sy), MAXR)
        self.ob = bound(0, math.ceil(outline + sy), MAXR)
        self.blt = bound(0, math.ceil(blur - sz), MAXR)
        self.brb = bound(0, math.ceil(blur + sz), MAXR)
        self.pl, self.pr = self.blt + self.ol, self.brb + self.orr
        self.pt, self.pb = self.blt + self.ot, self.brb + self.ob
        g = []
        for x in range(-MAXR, MAXR + 1):
            g.append(math.exp(-((x + sz) ** 2) / (blur * blur * 2)) if blur > 0 else float(math.floor(x + sz + 0.5) == 0))
        s = sum(g[MAXR + x] for x in range(-self.brb, self.blt + 1))
        self.gauss = [math.floor(v / s * 255 + 0.5) for v in g]
        self.circle = [[0] * (2 * MAXR + 1) for _ in range(2 * MAXR + 1)]
        for y in range(-MAXR, MAXR + 1):
            for x in range(-MAXR, MAXR + 1):
                d = outline + 1 - math.sqrt((x + sx) ** 2 + (y + sy) ** 2)
                self.circle[MAXR + y][MAXR + x] = 255 if d >= 1 else (0 if d <= 0 else math.floor(d * 255 + 0.5))

    def apply(self, img, x0, y0, w, h):
        """img: RGBA pixel access of the atlas; (x0, y0) the bitmap's top left; pads = the full padding"""
        pl, pr, pt, pb = self.pl, self.pr, self.pt, self.pb
        bw, bh = w + pl + pr, h + pt + pb
        buf = [0] * (bw * bh)
        for y in range(-pt, h + pb):
            for x in range(-pl, w + pr):
                x1, y1 = max(-x, -self.orr), max(-y, -self.ob)
                x2, y2 = min(self.ol, w - 1 - x), min(self.ot, h - 1 - y)
                hi = 0
                for my in range(y1, y2 + 1):
                    for mx in range(x1, x2 + 1):
                        cur = self.circle[MAXR + my][MAXR + mx] * img[x0 + x + mx, y0 + y + my][3]
                        if cur > hi:
                            hi = cur
                buf[(x + pl) + bw * (y + pt)] = (hi + 128) // 255
        if self.blur > 0:
            buf2 = [0] * len(buf)
            for y in range(bh):
                for x in range(bw):
                    s = 0
                    for mx in range(max(-x, -self.brb), min(self.blt, bw - 1 - x) + 1):
                        s += self.gauss[MAXR + mx] * buf[(x + mx) + bw * y]
                    buf2[x + bw * y] = min(max(s, 0), 65025) // 255
            for y in range(bh):
                for x in range(bw):
                    s = 0
                    for my in range(max(-y, -self.brb), min(self.blt, bh - 1 - y) + 1):
                        s += self.gauss[MAXR + my] * buf2[x + bw * (y + my)]
                    buf[x + bw * y] = min(max(s, 0), 65025) // 255
        for y in range(-pt, h + pb):
            for x in range(-pl, w + pr):
                oa = buf[(x + pl) + bw * (y + pt)]
                if oa > 0:
                    r, g, b, a = img[x0 + x, y0 + y]
                    na = 255 - ((255 - oa) * (255 - a)) // 255
                    of = (255 * a) // na
                    img[x0 + x, y0 + y] = ((r * of) // 255, (g * of) // 255, (b * of) // 255, na)


def make_map(vfs, fontpath, fallbacks, size, block, pp, load_flags):
    from PIL import Image, ImageDraw, ImageFont

    face = read_face(vfs / fontpath)
    fbs = [(read_face(vfs / f), vfs / f) for f in fallbacks]
    intsize = search_size(face, size)
    gs = int(size * 2 + max(pp.pl + pp.pr, pp.pt + pp.pb))
    W = H = gs * 16
    img = Image.new("RGBA", (W, H), (255, 255, 255, 0))
    px = img.load()
    fonts = {}

    def pil(path):
        if path not in fonts:
            fonts[path] = ImageFont.truetype(str(path), int(intsize))
        return fonts[path]

    bboxcache = {}
    for i in range(256):
        ch = block * 256 + i
        gr, gc = divmod(i, 16)
        use, usepath = face, vfs / fontpath
        if ch not in face["cmap"]:
            for fb, fbp in fbs:
                if ch in fb["cmap"]:
                    use, usepath = fb, fbp
                    break
        if ch not in use["cmap"] or ch < 32:
            continue
        f = pil(usepath)
        try:
            bb = f.getbbox(chr(ch), anchor="ls")
        except Exception:
            continue
        x0, y0b, x1, y1b = bb  # pixels, y down from the baseline
        w, h = x1 - x0, y1b - y0b
        if w <= 0 or h <= 0:
            continue
        glyph = Image.new("L", (w, h), 0)
        ImageDraw.Draw(glyph).text((-x0, -y0b), chr(ch), font=f, fill=255, anchor="ls")
        cx, cy = gc * gs + pp.pl, gr * gs + pp.pt
        w, h = min(w, gs - pp.pl - pp.pr), min(h, gs - pp.pt - pp.pb)
        for y in range(h):
            for x in range(w):
                a = glyph.getpixel((x, y))
                if a:
                    px[cx + x, cy + y] = (255, 255, 255, a)
        pp.apply(px, cx, cy, w, h)
        bboxcache[ch] = (x0, -y0b, w, h)
    ident = "%s_cache_%s_%d_%s_%s_%s_%s_%s_%u" % (
        fontpath, f"{intsize:g}", load_flags, f"{pp.blur:g}", f"{pp.outline:g}", "0", "0", "0", block)
    return ident, img, W, H


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--vfs", default=str(ROOT / "work/vfs-high"))
    ap.add_argument("--out", default=str(ROOT / "work/fonts/atlas"))
    ap.add_argument("--font", action="append")
    ap.add_argument("--fallback", action="append", default=None)
    ap.add_argument("--sizes", default="8,10,12,14,16,20,24")
    ap.add_argument("--blocks", default="0")
    ap.add_argument("--outline", type=float, default=1.0)
    ap.add_argument("--blur", type=float, default=1.0)
    ap.add_argument("--hinting", type=int, default=2)
    a = ap.parse_args(argv)
    try:
        from PIL import features

        if not features.check("freetype2"):
            raise ImportError
    except ImportError:
        print("needs PIL with FreeType", file=sys.stderr)
        return 1
    vfs, out = Path(a.vfs), Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    fontsl = a.font or ["fonts/xolonium-regular.otf", "fonts/xolonium-bold.otf"]
    fallbacks = a.fallback if a.fallback is not None else ["fonts/unifont.ttf"]
    # ft2.c Font_LoadMap load_flags for r_font_antialias 1: hinting 0 / 1 / 2 / 3
    load_flags = {0: 0x2 | 0x8000, 1: 0x20 | 0x10000, 2: 0x20, 3: 0}[a.hinting]
    pp = PP(a.outline, a.blur)
    index = {}
    for fp in fontsl:
        for s in [int(x) for x in a.sizes.split(",")]:
            for blk in [int(x, 0) for x in a.blocks.split(",")]:
                ident, img, W, H = make_map(vfs, fp, fallbacks, s, blk, pp, load_flags)
                fn = ident.replace("/", "_") + ".png"
                img.save(out / fn)
                index[ident] = {"file": fn, "width": W, "height": H, "over1024": W > 1024}
                print(f"{ident}: {W}x{H}{'  (> 1024: Roblox would downscale)' if W > 1024 else ''}")
    (out / "atlas_index.json").write_text(json.dumps(index, indent=1), encoding="utf-8")
    print(f"{len(index)} maps -> {out} (NOT uploaded)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
