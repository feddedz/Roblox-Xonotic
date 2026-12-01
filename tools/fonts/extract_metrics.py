#!/usr/bin/env python3
"""Font metrics of the game's TTF / OTF files for engine/gl_draw.luau's FreeType stand-in (ft2.c metric path).

  python3 tools/fonts/extract_metrics.py [--vfs work/vfs-high] [--out game/generated/fonts]

DarkPlaces loads its fonts with FreeType (ft2.c). Roblox cannot load font files, so the engine port computes
what FreeType would return from the font's own tables. This tool reads, per font file Xonotic's loadfont lines
name (font-xolonium.cfg: fonts/xolonium-regular.otf, fonts/xolonium-bold.otf, fonts/unifont; gfx/vera-sans is an
image font with a .width file, read by the engine itself), the tables FreeType uses for metrics:

  head  unitsPerEm
  hhea  ascender, descender, lineGap, advanceWidthMax, numberOfHMetrics
  OS/2  fsSelection (USE_TYPO_METRICS), sTypo*, usWin*  (FreeType's face->ascender/descender/height choice)
  maxp  numGlyphs
  cmap  the Unicode charmap FreeType selects (UCS-4 (3,10)/(0,4)/(0,6) first, else (3,1)/(0,x); formats 4 and 12)
  hmtx  advance width of every glyph
  kern  version-0 'kern' table, format-0 horizontal subtables only (what FreeType's FT_Get_Kerning reads;
        GPOS kerning is not used by FreeType's FT_Get_Kerning)

and writes them in FreeType's face units (face->ascender / descender / height as sfobjs.c computes them) to
game/generated/fonts/<name>.luau (+ init.luau mapping the vpath to the module, gitignored like the other
generated data) and a small JSON for the tests (game/generated/fonts/metrics.json: the scalars, codepoints
< 0x250, the kerning pairs among them, and the FreeType reference values below).

fontTools is not used (not installed; nothing is pip-installed): this is a small pure-Python sfnt reader.
Its limits: no CFF / glyf outline parsing for bounding boxes (bboxes come from PIL's FreeType when PIL has it,
only for fonts with < 5000 glyphs), cmap formats 4 and 12 only (others are skipped), 'kern' format 0 only
(format 2 / Apple 'kern' versions are skipped, as FreeType's tt_face_load_kern skips them), no GPOS / GSUB,
font collections: face 0 only.

When PIL is importable and has FreeType, the JSON also gets reference values from PIL's FreeType (native
hinter, FT_LOAD_DEFAULT): per pixel size the advance of the ASCII glyphs and the size metrics height. These are
NOT DarkPlaces' values (r_font_hinting 2 = the autohinter), they only show how far hinting moves advances away
from the table formula (tests/unit/gl_draw.test.luau prints the count).
"""
import argparse
import json
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# the font files of font-xolonium.cfg's loadfont lines (DarkPlaces tries name, name.ttf, name.otf: fonts/unifont
# is fonts/unifont.ttf)
FONT_FILES = ["fonts/xolonium-regular.otf", "fonts/xolonium-bold.otf", "fonts/unifont.ttf"]
JSON_MAXCP = 0x180
KERN_PER_MODULE = 6000
REF_SIZES = [6, 8, 9, 10, 11, 12, 14, 16, 20, 24, 32]


class Sfnt:
    def __init__(self, data: bytes):
        self.data = data
        tag = data[0:4]
        if tag == b"ttcf":
            off = struct.unpack(">I", data[12:16])[0]  # face 0
        else:
            off = 0
        n = struct.unpack(">H", data[off + 4 : off + 6])[0]
        self.tables = {}
        for i in range(n):
            e = off + 12 + 16 * i
            t = data[e : e + 4].decode("latin-1")
            _, o, ln = struct.unpack(">III", data[e + 4 : e + 16])
            self.tables[t] = (o, ln)

    def table(self, tag):
        if tag not in self.tables:
            return None
        o, ln = self.tables[tag]
        return self.data[o : o + ln]

    def u16(self, b, o):
        return struct.unpack(">H", b[o : o + 2])[0]

    def i16(self, b, o):
        return struct.unpack(">h", b[o : o + 2])[0]

    def u32(self, b, o):
        return struct.unpack(">I", b[o : o + 4])[0]


def read_cmap(f: Sfnt):
    """{codepoint: gid} of the Unicode charmap FreeType's find_unicode_charmap selects."""
    b = f.table("cmap")
    if b is None:
        return {}
    n = f.u16(b, 2)
    subs = []
    for i in range(n):
        pid, eid, off = f.u16(b, 4 + 8 * i), f.u16(b, 6 + 8 * i), f.u32(b, 8 + 8 * i)
        subs.append((pid, eid, off))

    def parse(off):
        fmt = f.u16(b, off)
        m = {}
        if fmt == 4:
            segx2 = f.u16(b, off + 6)
            ends = off + 14
            starts = ends + segx2 + 2
            deltas = starts + segx2
            ranges = deltas + segx2
            for s in range(segx2 // 2):
                end = f.u16(b, ends + 2 * s)
                start = f.u16(b, starts + 2 * s)
                delta = f.i16(b, deltas + 2 * s)
                ro = f.u16(b, ranges + 2 * s)
                for c in range(start, end + 1):
                    if c == 0xFFFF:
                        continue
                    if ro == 0:
                        g = (c + delta) & 0xFFFF
                    else:
                        p = ranges + 2 * s + ro + 2 * (c - start)
                        g = f.u16(b, p)
                        if g:
                            g = (g + delta) & 0xFFFF
                    if g:
                        m[c] = g
            return m
        if fmt == 12:
            ng = f.u32(b, off + 12)
            for k in range(ng):
                e = off + 16 + 12 * k
                sc, ec, sg = f.u32(b, e), f.u32(b, e + 4), f.u32(b, e + 8)
                for c in range(sc, ec + 1):
                    if sg + (c - sc):
                        m[c] = sg + (c - sc)
            return m
        return None

    # FreeType find_unicode_charmap: first a UCS-4 charmap, then any Unicode one (scans from the end)
    order = []
    for pid, eid, off in reversed(subs):
        if (pid == 3 and eid == 10) or (pid == 0 and eid in (4, 6)):
            order.append(off)
    for pid, eid, off in reversed(subs):
        if (pid == 3 and eid in (1, 10)) or pid == 0:
            order.append(off)
    for off in order:
        m = parse(off)
        if m is not None:
            return m
    return {}


def read_kern(f: Sfnt):
    """{(left gid, right gid): value} as tt_face_get_kerning sums them (override subtables replace)."""
    b = f.table("kern")
    if b is None or len(b) < 4:
        return None
    if f.u16(b, 0) != 0:  # Apple 'kern' (version 1.0) is not read by tt_face_load_kern
        return None
    n = f.u16(b, 2)
    p = 4
    pairs = {}
    avail = False
    for _ in range(n):
        if p + 6 > len(b):
            break
        length = f.u16(b, p + 2)
        coverage = f.u16(b, p + 4)
        # tt_face_load_kern: only format 0, horizontal, not cross-stream / minimum ((coverage & 0x07) == 1)
        if (coverage >> 8) == 0 and (coverage & 7) == 1:
            avail = True
            npairs = f.u16(b, p + 6)
            q = p + 14
            for k in range(npairs):
                e = q + 6 * k
                if e + 6 > len(b):
                    break
                l, r, v = f.u16(b, e), f.u16(b, e + 2), f.i16(b, e + 4)
                if coverage & 8:  # override
                    pairs[(l, r)] = v
                else:
                    pairs[(l, r)] = pairs.get((l, r), 0) + v
        p += length
    return pairs if avail else None


def read_face(path: Path):
    f = Sfnt(path.read_bytes())
    head, hhea, maxp, hmtx = f.table("head"), f.table("hhea"), f.table("maxp"), f.table("hmtx")
    upem = f.u16(head, 18)
    asc, desc, gap = f.i16(hhea, 4), f.i16(hhea, 6), f.i16(hhea, 8)
    maxadv = f.u16(hhea, 10)
    nhm = f.u16(hhea, 34)
    ng = f.u16(maxp, 4)
    adv = []
    last = 0
    for g in range(ng):
        if g < nhm:
            last = f.u16(hmtx, 4 * g)
        adv.append(last)
    # sfobjs.c sfnt_load_face: face->ascender / descender / height
    os2 = f.table("OS/2")
    if os2 is not None and f.u16(os2, 62) & 128:
        a, d = f.i16(os2, 68), f.i16(os2, 70)
        height = a - d + f.i16(os2, 72)
    else:
        a, d = asc, desc
        height = a - d + gap
        if not (a or d) and os2 is not None:
            if f.i16(os2, 68) or f.i16(os2, 70):
                a, d = f.i16(os2, 68), f.i16(os2, 70)
                height = a - d + f.i16(os2, 72)
            else:
                a, d = f.u16(os2, 74), -f.u16(os2, 76)
                height = a - d
    return {
        "upem": upem,
        "ascender": a,
        "descender": d,
        "height": height,
        "maxAdvance": maxadv,
        "numGlyphs": ng,
        "cmap": read_cmap(f),
        "advances": adv,
        "kern": read_kern(f),
    }


def pil_font(path, size):
    try:
        from PIL import ImageFont, features

        if not features.check("freetype2"):
            return None
        return ImageFont.truetype(str(path), size)
    except Exception:
        return None


def bboxes(path: Path, face):
    """{gid: (xMin, yMin, xMax, yMax)} in font units, from PIL's FreeType at ppem = unitsPerEm (None without it)."""
    if face["numGlyphs"] >= 5000:
        return None
    font = pil_font(path, face["upem"])
    if font is None:
        return None
    out = {}
    for cp, gid in face["cmap"].items():
        if gid in out or cp > 0x10FFFF or 0xD800 <= cp <= 0xDFFF:
            continue
        try:
            x0, y0, x1, y1 = font.getbbox(chr(cp), anchor="ls")
        except Exception:
            continue
        out[gid] = (x0, -y1, x1, -y0)
    return out


def reference(path: Path):
    """PIL / FreeType (native hinter) advances of ASCII 32..126 and the size metrics height per pixel size."""
    out = {}
    for s in REF_SIZES:
        font = pil_font(path, s)
        if font is None:
            return None
        adv = {}
        for c in range(32, 127):
            try:
                adv[str(c)] = font.getlength(chr(c))
            except Exception:
                pass
        h = getattr(font.font, "height", None)
        out[str(s)] = {"advance": adv, "height": h}
    return out


def ranges(cmap):
    """cmap as runs (first codepoint, last codepoint, first gid) of consecutive codepoints and gids"""
    runs = []
    for cp in sorted(cmap):
        g = cmap[cp]
        if runs and runs[-1][1] == cp - 1 and runs[-1][2] + (cp - runs[-1][0]) == g:
            runs[-1][1] = cp
        else:
            runs.append([cp, cp, g])
    return runs


def rle(values):
    out = []
    for v in values:
        if out and out[-2] == v:
            out[-1] += 1
        else:
            out += [v, 1]
    return out


def lua_list(nums, per=24):
    lines = []
    for i in range(0, len(nums), per):
        lines.append("\t\t" + ", ".join(str(n) for n in nums[i : i + per]) + ",")
    return "\n".join(lines)


def write_luau(out: Path, vpath: str, face, bb):
    name = Path(vpath).stem.replace("-", "_")
    runs = ranges(face["cmap"])
    flat = [n for r in runs for n in r]
    parts = [
        "--!strict",
        f"-- GENERATED by tools/fonts/extract_metrics.py from {vpath}. Do not edit.",
        "-- FreeType face values in font units: see tools/fonts/extract_metrics.py and engine/gl_draw.luau (FontFace).",
        "return {",
        f'\tname = "{vpath}",',
        f"\tupem = {face['upem']},",
        f"\tascender = {face['ascender']},",
        f"\tdescender = {face['descender']},",
        f"\theight = {face['height']},",
        f"\tmaxAdvance = {face['maxAdvance']},",
        f"\tnumGlyphs = {face['numGlyphs']},",
        "\t-- (first codepoint, last codepoint, first glyph index) runs",
        "\tcmap = {",
        lua_list(flat),
        "\t},",
        "\t-- advance widths by glyph index, run-length coded (value, count)",
        "\tadvances = {",
        lua_list(rle(face["advances"])),
        "\t},",
    ]
    head = []
    if face["kern"] is not None:
        # format-0 'kern' pairs (left glyph * 65536 + right glyph, value), split into modules that stay under the
        # script size limit (G-024)
        kv = []
        for (l, r), v in sorted(face["kern"].items()):
            if v != 0:
                kv += [l * 65536 + r, v]
        reqs = []
        for k, i in enumerate(range(0, len(kv), 2 * KERN_PER_MODULE)):
            pn = f"{name}_kern{k + 1}"
            body = [
                "--!strict",
                f"-- GENERATED by tools/fonts/extract_metrics.py from {vpath} (part {k + 1} of its kern pairs). Do not edit.",
                "return {",
                lua_list(kv[i : i + 2 * KERN_PER_MODULE], 16),
                "}",
            ]
            (out / f"{pn}.luau").write_text("\n".join(body) + "\n", encoding="utf-8")
            reqs.append(f'require("./{pn}")')
        head = [
            "local kern: { number } = {}",
            "for _, part in { " + ", ".join(reqs) + " } :: { { number } } do",
            "\ttable.move(part, 1, #part, #kern + 1, kern)",
            "end",
        ]
        parts.append("\t-- format-0 'kern' pairs: left glyph * 65536 + right glyph, value")
        parts.append("\tkern = kern,")
    if bb:
        parts.append("\t-- glyph index, xMin, yMin, xMax, yMax")
        parts.append("\tbbox = {")
        parts.append(lua_list([n for g in sorted(bb) for n in (g, *bb[g])], 20))
        parts.append("\t},")
    parts.append("}")
    i = parts.index("return {")
    parts[i:i] = head
    p = out / f"{name}.luau"
    p.write_text("\n".join(parts) + "\n", encoding="utf-8")
    return name, p.stat().st_size


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--vfs", default=str(ROOT / "work/vfs-high"))
    ap.add_argument("--out", default=str(ROOT / "game/generated/fonts"))
    a = ap.parse_args(argv)
    vfs, out = Path(a.vfs), Path(a.out)
    out.mkdir(parents=True, exist_ok=True)
    js = {}
    mods = []
    for vpath in FONT_FILES:
        p = vfs / vpath
        if not p.is_file():
            print(f"missing {p}", file=sys.stderr)
            continue
        face = read_face(p)
        bb = bboxes(p, face)
        name, size = write_luau(out, vpath, face, bb)
        mods.append((vpath, name))
        small = {cp: g for cp, g in face["cmap"].items() if cp < JSON_MAXCP}
        gids = set(small.values()) | {0}
        js[vpath] = {
            "upem": face["upem"],
            "ascender": face["ascender"],
            "descender": face["descender"],
            "height": face["height"],
            "maxAdvance": face["maxAdvance"],
            "numGlyphs": face["numGlyphs"],
            "cmap": {str(cp): g for cp, g in sorted(small.items())},
            "advances": {str(g): face["advances"][g] for g in sorted(gids) if g < len(face["advances"])},
            "kern": None
            if face["kern"] is None
            else {f"{l},{r}": v for (l, r), v in sorted(face["kern"].items()) if l in gids and r in gids and v},
            "bbox": None if not bb else {str(g): list(bb[g]) for g in sorted(gids) if g in bb},
            "reference_pil_freetype": reference(p),
        }
        kn = 0 if face["kern"] is None else len(face["kern"])
        print(f"{vpath}: upem {face['upem']}, {face['numGlyphs']} glyphs, {len(face['cmap'])} codepoints, "
              f"{kn} kern pairs, bbox {'yes' if bb else 'no'} -> {name}.luau ({size} bytes)")
    init = [
        "--!strict",
        "-- GENERATED by tools/fonts/extract_metrics.py. Do not edit.",
        "-- vpath of a font file -> its FreeType face values (see engine/gl_draw.luau FontFace).",
        "return {",
    ]
    for vpath, name in mods:
        init.append(f'\t["{vpath}"] = require("@self/{name}"),')
    init.append("}")
    (out / "init.luau").write_text("\n".join(init) + "\n", encoding="utf-8")
    (out / "metrics.json").write_text(json.dumps(js, indent=0, sort_keys=True), encoding="utf-8")
    print(f"wrote {out / 'init.luau'} and {out / 'metrics.json'}")


if __name__ == "__main__":
    main()
