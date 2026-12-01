#!/usr/bin/env python3
"""Before / after review sheets of the merged RGBA images (M1-TEX-ALPHA, Q-016), in the style of
tools/upload/review_sheets.py. Nothing is uploaded.

  python tools/textures/merge_review.py   -> work/textures/merge_review/pNNN.jpg + index.html + index.tsv

One tile per image that would be uploaded (assets/manifest/alpha-merge.tsv upload = yes; duplicates and trivial
alphas are not shown), three panels: BEFORE = the colour image as Roblox shows it today (opaque), the alpha image
(greyscale; blue channel for a colour jpeg, as image.c), AFTER = the merged RGBA over a grey checkerboard. Caption:
#n, role, size, flags (R = a replaced Roblox-safe source, H = only one half replaced, L = larger than 1024 px), vpath.
Order: role "base" first (colour maps, HUD / menu pictures, particles: what the renderer draws today), then the
other layers (norm / gloss / glow / ...). 32 tiles per page (about 1568 x 1290 px JPEG, small enough for a weak
laptop); thumbnails only, one image decoded at a time.
"""
from __future__ import annotations

import html
import math
import sys
from pathlib import Path

from PIL import Image, ImageDraw

sys.path.insert(0, str(Path(__file__).resolve().parent))
import merge_alpha as MA  # noqa: E402

ROOT = MA.ROOT
OUT = ROOT / "work/textures/merge_review"
P = 128  # panel size
COLS, ROWS = 4, 8
TW, TH = 3 * P + 8, P + 34


def items():
    lines = MA.TSV.read_text(encoding="utf-8").splitlines()
    rows = [dict(zip(MA.COLUMNS, l.split("\t"))) for l in lines if l and not l.startswith("#")]
    up = [r for r in rows if r["upload"] == "yes"]
    up.sort(key=lambda r: (r["role"] != "base", r["role"], r["base"]))
    return up


def checker(size):
    im = Image.new("RGB", size, (190, 190, 190))
    d = ImageDraw.Draw(im)
    for y in range(0, size[1], 8):
        for x in range(0, size[0], 8):
            if (x // 8 + y // 8) % 2:
                d.rectangle([x, y, x + 7, y + 7], fill=(110, 110, 110))
    return im


def thumb(path: Path, kind: str):
    with Image.open(path) as im:
        if im.format == "JPEG":
            im.draft(im.mode, (P, P))  # thumbnails only: reduced-size decode, saves memory
        if kind == "alpha":
            im = im.convert("L") if im.mode == "L" else im.convert("RGB").getchannel("B")
        elif kind == "colour":
            im = im.convert("RGB")
        else:
            im = im.convert("RGBA")
        im.thumbnail((P, P))
        return im.copy()


def tile_flags(r) -> str:
    f = ""
    if r["replaced"]:
        f += "H" if r["replaced"].startswith("HALF") else "R"
    if r["over_limit"]:
        f += "L"
    return f


def main() -> int:
    its = items()
    OUT.mkdir(parents=True, exist_ok=True)
    ready = {c[2]: c[0] for c in MA.rows("upload-ready.tsv")}  # approved sha -> path under work/upload/ready
    per = COLS * ROWS
    pages = math.ceil(len(its) / per)
    with open(OUT / "index.tsv", "w", encoding="utf-8", newline="\n") as idx:
        idx.write("# n\tpage\trole\tbase\twidth\theight\tflags\treplaced\tnote\n")
        for pg in range(pages):
            sheet = Image.new("RGB", (COLS * TW, ROWS * TH + 20), (30, 30, 30))
            d = ImageDraw.Draw(sheet)
            d.text((4, 4), f"page {pg + 1}/{pages}   each tile: BEFORE (today, opaque) | alpha | AFTER (merged, over checker)"
                   "   flags R = Roblox-safe replaced source, H = only one half replaced, L = over 1024 px", fill=(255, 255, 0))
            ck = checker((P, P))
            for k in range(per):
                n = pg * per + k
                if n >= len(its):
                    break
                r = its[n]
                x, y = (k % COLS) * TW, 20 + (k // COLS) * TH
                fl = tile_flags(r)
                idx.write(f"{n}\tp{pg + 1:03d}\t{r['role']}\t{r['base']}\t{r['width']}\t{r['height']}\t{fl}\t{r['replaced']}\t{r['note']}\n")
                try:
                    c = thumb(MA.READY / ready[r["colour_sha256"]], "colour")
                    sheet.paste(c, (x + (P - c.width) // 2, y + (P - c.height) // 2))
                    a = thumb(MA.READY / ready[r["alpha_sha256"]], "alpha")
                    sheet.paste(a, (x + P + 4 + (P - a.width) // 2, y + (P - a.height) // 2))
                    m = thumb(ROOT / "work/textures/merged" / (r["colour_vpath"][:-4] + ".png"), "merged")
                    bg = ck.crop((0, 0, m.width, m.height)).convert("RGBA")
                    out = Image.alpha_composite(bg, m).convert("RGB")
                    sheet.paste(out, (x + 2 * P + 8 + (P - m.width) // 2, y + (P - m.height) // 2))
                    del c, a, m, bg, out
                except Exception as e:  # noqa: BLE001
                    d.text((x + 4, y + 4), f"ERR {e}"[:60], fill=(255, 0, 0))
                col = (255, 120, 120) if "H" in fl else (255, 255, 0)
                d.text((x + 2, y + P + 3), f"#{n} {r['role']} {r['width']}x{r['height']} {fl}", fill=col)
                v = r["base"]
                d.text((x + 2, y + P + 17), v if len(v) <= 62 else "..." + v[-59:], fill=(220, 220, 220))
            sheet.save(OUT / f"p{pg + 1:03d}.jpg", quality=85)
            print(f"page {pg + 1}/{pages}", flush=True)
    write_html(its, pages, per)
    print(f"{len(its)} images on {pages} pages -> {OUT}")
    return 0


def write_html(its, pages, per) -> None:
    flagged = [r for r in its if r["replaced"] or r["over_limit"]]
    rows = MA.TSV.read_text(encoding="utf-8").splitlines()
    other = [dict(zip(MA.COLUMNS, l.split("\t"))) for l in rows if l and not l.startswith("#")]
    skipped = [r for r in other if r["upload"] not in ("yes", "no:same-png-as-dedupe")]
    e = html.escape
    h = ["<!doctype html><meta charset=utf-8><title>Alpha merge review</title>",
         "<style>body{font:14px sans-serif;background:#1e1e1e;color:#ddd;margin:16px}a{color:#9cf}"
         "td{padding:1px 8px}img{max-width:100%}</style>",
         "<h1>Merged transparency images: review before upload</h1>",
         f"<p>{len(its)} images would be uploaded (assets/manifest/alpha-merge.tsv, upload = yes). Each is a game "
         "picture whose transparency DarkPlaces takes from a separate <code>_alpha.jpg</code> file; both halves were "
         "already reviewed and approved on Roblox one by one. Each tile: BEFORE (today, opaque) | alpha | AFTER. "
         "NOTHING has been uploaded.</p>",
         "<h2>Pages</h2><p>" + " ".join(f'<a href="p{i + 1:03d}.jpg">p{i + 1:03d}</a>' for i in range(pages)) + "</p>",
         "<h2>Flagged (check these first)</h2><table><tr><th>#</th><th>page</th><th>base</th><th>size</th><th>why</th></tr>"]
    pos = {r["base"]: n for n, r in enumerate(its)}
    for r in flagged:
        n = pos[r["base"]]
        why = "; ".join(x for x in (r["replaced"], ("larger than 1024 px" if r["over_limit"] else "")) if x)
        h.append(f'<tr><td>{n}</td><td><a href="p{n // per + 1:03d}.jpg">p{n // per + 1:03d}</a></td><td>{e(r["base"])}</td>'
                 f'<td>{r["width"]}x{r["height"]}</td><td>{e(why)}</td></tr>')
    h.append("</table><h2>Not uploaded</h2><table>")
    for r in skipped:
        h.append(f"<tr><td>{e(r['base'])}</td><td>{e(r['upload'])}</td><td>{e(r['note'])}</td></tr>")
    h.append("</table><h2>All tiles</h2>")
    for pg in range(pages):
        chunk = its[pg * per:(pg + 1) * per]
        h.append(f'<details><summary><a href="p{pg + 1:03d}.jpg">p{pg + 1:03d}</a> #{pg * per}-{pg * per + len(chunk) - 1}'
                 f" ({e(chunk[0]['base'])} ...)</summary><ol start={pg * per}>"
                 + "".join(f"<li>{e(r['base'])} ({r['role']}, {r['width']}x{r['height']})</li>" for r in chunk) + "</ol></details>")
    (OUT / "index.html").write_text("\n".join(h) + "\n", encoding="utf-8")


if __name__ == "__main__":
    sys.exit(main())
