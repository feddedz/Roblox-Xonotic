#!/usr/bin/env python3
"""M1-TEX-ALPHA: one RGBA image for every <name>.jpg + <name>_alpha.jpg pair DarkPlaces merges (Q-016). Uploads nothing.

  python tools/textures/merge_alpha.py [--budget 540]   -> work/textures/merged/<vpath>.png (gitignored)
                                                          + assets/manifest/alpha-merge.tsv
Resumable: results are cached per (colour sha256, alpha sha256) in work/textures/merged/_cache.tsv; a run stops after
--budget seconds (exit code 3, "rerun to continue") so it never runs for long on the owner's laptop. One image pair
is decoded at a time (a 2048x2048 pair is about 40 MB while it is processed).

What image.c does (loadimagepixelsbgra L966-1066 @xonotic-v0.8.6), mirrored here:
  * a request for <name> strips the image extension, replaces '*' by '#', and tries the format list of its first
    path component (imageformats_textures / _gfx / _other: %s.tga %s.png %s.jpg ...; imageformats_nopath for names
    without '/': override/, textures/, then the plain name). The FIRST file that exists and decodes is used.
  * only when that file was loaded by JPEG_LoadImage_BGRA it loads the SAME format string with "<basename>_alpha"
    (so the companion is always in the same folder, also a .jpg; TGA / PNG / PCX get no companion).
  * the companion is decoded by the same JPEG loader; if it decodes and has the same width and height (and the same
    jpeg fast-picmip level: always 0 here) Image_CopyAlphaFromBlueBGRA copies its byte 0 of every BGRA pixel = the
    BLUE channel (a greyscale jpeg has B = G = R = the grey value) into the alpha byte. Otherwise it prints
    "corrupt or invalid alpha image" and the colour image stays opaque (alpha 255) -> status size-mismatch / alpha-
    decode-error here, nothing to upload.
  * JPEG_LoadImage_BGRA: libjpeg (jpeg62 ABI) defaults: JDCT_ISLOW, fancy upsampling on, YCbCr -> RGB by libjpeg,
    1 component -> grey copied to B, G, R; no colour management. CMYK / YCCK (4 components) would fall into the
    greyscale branch with the wrong stride: listed as cmyk, not merged (none in the release).
Decoder (checked 2026-12-01): Pillow 12.3.0 with libjpeg-turbo 3.1.4.1 (PIL.features), no draft mode, so
libjpeg's defaults (JDCT_ISLOW, fancy upsampling); its output was byte-identical to Windows GDI+'s independent decode
on 8 sample files (incl. the 2048x2048 particle font + alpha, a 4:2:0 file and an Adobe/ICC file). The pair sources
are 2,860 greyscale + 2,590 4:4:4 + 8 4:2:0 baseline JPEGs (none progressive, none CMYK, none 4:4:0).
The source bytes are the APPROVED upload-ready versions (tools/upload/build_ready.py: work/upload/ready/<representative
vpath>, sha256 checked against assets/manifest/upload-ready.tsv), never a raw original that was replaced (DIFF-008/9/10).

Manifest columns (assets/manifest/alpha-merge.tsv, one row per <name>_alpha.jpg companion in the VFS):
  base (the name the engine requests), colour_vpath, alpha_vpath, colour_sha256 / alpha_sha256 (approved bytes),
  status (merged | trivial | size-mismatch | alpha-decode-error | colour-decode-error | cmyk | no-base | not-loaded),
  merged_sha256 (of the PNG file), width, height, alpha_min, png_bytes, replaced (version of each half when either is
  not the original; "HALF:" prefix when only one half is replaced), review (reviewed | unreviewed:<vpaths>; the owner
  review indexes), roblox_state (moderation state of the two source assets), tier (texture-review.tsv: the stricter
  of the two), over_limit (">1024" = over Q-002's tile size, ">4096" = over the documented texture maximum),
  dedupe (the base whose PNG this row shares; "" = its own), upload (yes | no:<reason>), note.
"""
from __future__ import annotations

import argparse
import hashlib
import sys
import time
from collections import Counter, defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
M = ROOT / "assets/manifest"
OUT = ROOT / "work/textures/merged"
CACHE = OUT / "_cache.tsv"
TSV = M / "alpha-merge.tsv"
READY = ROOT / "work/upload/ready"
TILE = 1024  # Q-002 default (G-004 / G-046): tile anything larger
DOC_MAX = 4096  # creator-docs texture-specifications: "up to 4096x4096"

# image.c imageformats_* (GAME_NORMAL lists)
FORMATS_NOPATH = ["override/%s.tga", "override/%s.png", "override/%s.jpg", "textures/%s.tga", "textures/%s.png",
                  "textures/%s.jpg", "%s.tga", "%s.png", "%s.jpg", "%s.pcx"]
FORMATS_TEXTURES = ["%s.tga", "%s.png", "%s.jpg", "%s.pcx", "%s.wal"]
FORMATS_GFX = ["%s.tga", "%s.png", "%s.jpg", "%s.pcx"]
FORMATS_OTHER = ["%s.tga", "%s.png", "%s.jpg", "%s.pcx"]
MAX_QPATH = 128
COLUMNS = ["base", "role", "colour_vpath", "alpha_vpath", "colour_sha256", "alpha_sha256", "status", "merged_sha256", "width",
           "height", "alpha_min", "png_bytes", "replaced", "review", "roblox_state", "tier", "over_limit", "dedupe",
           "upload", "note"]
CACHE_COLS = ["key", "status", "width", "height", "alpha_min", "merged_sha256", "png", "png_bytes", "note"]


def rows(name: str):
    p = M / name
    return [l.split("\t") for l in p.read_text(encoding="utf-8").splitlines() if l and not l.startswith("#")]


def strip_image_extension(name: str) -> str:
    """image.c Image_StripImageExtension: only .tga .pcx .lmp .png .jpg .wal are stripped."""
    last = name.replace("\\", "/").rsplit("/", 1)[-1]
    if "." in last:
        ext = last.rsplit(".", 1)[1]
        if ext in ("tga", "pcx", "lmp", "png", "jpg", "wal"):
            return name[: -len(ext) - 1]
    return name


def format_list(basename: str):
    first = basename.split("/", 1)[0] if "/" in basename else None
    if first is not None and first.lower() == "textures":
        return FORMATS_TEXTURES
    if first is not None and first.lower() == "gfx":
        return FORMATS_GFX
    if first is None:
        return FORMATS_NOPATH
    return FORMATS_OTHER


def loaded_file(request: str, exists) -> tuple[str | None, str | None]:
    """(file loadimagepixelsbgra loads for `request`, its _alpha companion name or None). `exists(vpath)` = the VFS
    has that exact (case-sensitive, like pk3 lookups) path. Decode failures are not modelled (every file decodes)."""
    basename = strip_image_extension(request).replace("*", "#")
    for f in format_list(basename):
        name = (f % basename)[: MAX_QPATH - 1]
        if exists(name):
            if f.endswith(".jpg"):
                return name, (f % (basename + "_alpha"))[: MAX_QPATH - 1]
            return name, None
    return None, None


def role(base: str) -> str:
    """Which skin-frame layer the image is (gl_rmain.c R_SkinFrame_LoadExternal companion names): base = the colour
    map (also every 2D picture / particle texture); norm (alpha = height for offset mapping), gloss, glow, ..."""
    for suf, r in (("_norm", "norm"), ("_bump", "norm"), ("_gloss", "gloss"), ("_glow", "glow"), ("_luma", "glow"),
                   ("_blend", "glow"), ("_reflect", "reflect"), ("_pants", "pants"), ("_shirt", "shirt")):
        if base.endswith(suf):
            return r
    return "base"


def engine_pairs(vpaths) -> list[dict]:
    """One record per <x>_alpha.jpg file: does a request for <x> load <x>.jpg and this companion?"""
    have = set(vpaths)
    out = []
    for a in sorted(have):
        if not a.endswith("_alpha.jpg"):
            continue
        base = a[: -len("_alpha.jpg")]
        colour = base + ".jpg"
        rec = {"base": base, "role": role(base), "colour_vpath": colour, "alpha_vpath": a, "status": "", "note": ""}
        if colour not in have:
            rec["status"], rec["note"] = "no-base", f"{colour} does not exist: the companion is never merged"
        else:
            got, comp = loaded_file(base, have.__contains__)
            if got != colour or comp != a:
                rec["status"] = "not-loaded"
                rec["note"] = f"a request for {base} loads {got} (companion {comp})"
        out.append(rec)
    return out


def sha256(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def merge_files(colour_path: Path, alpha_path: Path, out_png: Path | None):
    """image.c merge of one pair (see the module docstring). Returns a cache dict (status, width, height, alpha_min,
    merged_sha256, png_bytes, note); writes the PNG only for a non-trivial merge when out_png is given."""
    from PIL import Image

    res = {"status": "", "width": "", "height": "", "alpha_min": "", "merged_sha256": "", "png_bytes": "", "note": ""}
    try:
        cim = Image.open(colour_path)
        if cim.format != "JPEG":
            res["status"], res["note"] = "colour-decode-error", f"not a JPEG ({cim.format})"
            return res
        if cim.mode not in ("L", "RGB"):
            res["status"], res["note"] = "cmyk", f"colour mode {cim.mode}"
            return res
        cim.load()
    except Exception as e:  # noqa: BLE001
        res["status"], res["note"] = "colour-decode-error", str(e)[:120]
        return res
    w, h = cim.size
    res["width"], res["height"] = str(w), str(h)
    try:
        aim = Image.open(alpha_path)
        if aim.format != "JPEG":
            raise ValueError(f"not a JPEG ({aim.format})")
        if aim.mode not in ("L", "RGB"):
            res["status"], res["note"] = "cmyk", f"alpha mode {aim.mode}"
            return res
        aim.load()
    except Exception as e:  # noqa: BLE001
        res["status"], res["note"] = "alpha-decode-error", str(e)[:120]
        return res
    if aim.size != cim.size:
        res["status"] = "size-mismatch"
        res["note"] = f"alpha {aim.size[0]}x{aim.size[1]} != colour {w}x{h}: C ignores the companion (opaque)"
        return res
    alpha = aim if aim.mode == "L" else aim.getchannel("B")  # Image_CopyAlphaFromBlueBGRA: byte 0 of BGRA = blue
    del aim
    lo = alpha.getextrema()[0]
    res["alpha_min"] = str(lo)
    if lo == 255:
        res["status"] = "trivial"
        return res
    rgba = cim.convert("RGB") if cim.mode == "L" else cim  # 1 component: grey copied to B, G, R
    rgba = rgba.copy()
    rgba.putalpha(alpha)
    del alpha, cim
    res["status"] = "merged"
    if out_png is not None:
        out_png.parent.mkdir(parents=True, exist_ok=True)
        tmp = out_png.with_suffix(".tmp")
        rgba.save(tmp, "PNG", compress_level=6)  # lossless; no metadata chunks, no ICC
        data = tmp.read_bytes()
        tmp.replace(out_png)
        res["merged_sha256"], res["png_bytes"] = sha256(data), str(len(data))
    return res


def load_cache() -> dict:
    c = {}
    if CACHE.exists():
        for l in CACHE.read_text(encoding="utf-8").splitlines():
            if l and not l.startswith("#"):
                v = l.split("\t")
                c[v[0]] = dict(zip(CACHE_COLS, v + [""] * (len(CACHE_COLS) - len(v))))
    return c


def main(argv=None) -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--budget", type=float, default=540.0, help="stop after this many seconds (rerun to continue)")
    a = ap.parse_args(argv)
    t0 = time.time()
    vfs = rows("vfs-high.tsv")
    orig_sha = {c[0]: c[4] for c in vfs}
    pairs = engine_pairs(c[0] for c in vfs)
    ready = {c[3]: c for c in rows("upload-ready.tsv")}  # original sha -> vpath(rep), source, ready sha, original sha
    reviewed = {c[1] for c in rows("review/upload_review_index.tsv")} | {c[1] for c in rows("review/live_review_index.tsv")}
    reviewed |= {c[1] for c in rows("texture-review-index.tsv")}
    tiers = {c[0]: c[1] for c in rows("texture-review.tsv")}
    state = {c[0]: c[4] for c in rows("texture-assets.tsv") if len(c) > 4}

    def src(v):
        """(path of the approved bytes, approved sha, version, representative vpath)"""
        r = ready.get(orig_sha.get(v, ""))
        if r is None:
            return None
        return READY / r[0], r[2], r[1], r[0]

    cache = load_cache()
    OUT.mkdir(parents=True, exist_ok=True)
    if not CACHE.exists():
        CACHE.write_text("# " + "\t".join(CACHE_COLS) + "\n", encoding="utf-8")
    partial = False
    with open(CACHE, "a", encoding="utf-8", newline="\n") as cf:
        for rec in pairs:
            if rec["status"]:
                continue
            cs, as_ = src(rec["colour_vpath"]), src(rec["alpha_vpath"])
            if cs is None or as_ is None:
                rec["status"], rec["note"] = "colour-decode-error", "source not in upload-ready.tsv"
                continue
            rec["colour_sha256"], rec["alpha_sha256"] = cs[1], as_[1]
            key = cs[1] + ":" + as_[1]
            if key not in cache:
                if time.time() - t0 > a.budget:
                    partial = True
                    continue
                for p, want in ((cs[0], cs[1]), (as_[0], as_[1])):
                    got = sha256(p.read_bytes())
                    if got != want:
                        sys.exit(f"{p}: sha256 {got} is not the approved {want} (re-run tools/upload/build_ready.py)")
                png = OUT / (rec["colour_vpath"][:-4] + ".png")
                r = merge_files(cs[0], as_[0], png)
                r["key"], r["png"] = key, (png.relative_to(ROOT).as_posix() if r["merged_sha256"] else "")
                cache[key] = r
                cf.write("\t".join(str(r.get(k, "")).replace("\t", " ") for k in CACHE_COLS) + "\n")
                cf.flush()
            r = cache[key]
            for k in ("status", "width", "height", "alpha_min", "merged_sha256", "png_bytes"):
                rec[k] = r[k]
            if r["note"]:
                rec["note"] = r["note"]
            rec["_png"] = r["png"]
            # provenance of each half
            vers = (cs[2], as_[2])
            if vers != ("original", "original"):
                rec["replaced"] = ("HALF:" if "original" in vers else "") + f"colour={vers[0]};alpha={vers[1]}"
            unrev = [v for v, s in ((rec["colour_vpath"], cs), (rec["alpha_vpath"], as_)) if s[3] not in reviewed]
            rec["review"] = "reviewed" if not unrev else "unreviewed:" + ",".join(unrev)
            rec["roblox_state"] = state.get(rec["colour_vpath"], "?") + "+" + state.get(rec["alpha_vpath"], "?")
            order = {"held": 3, "review": 2, "auto": 1}
            ts = [tiers.get(v, "") for v in (rec["colour_vpath"], rec["alpha_vpath"])]
            rec["tier"] = max(ts, key=lambda t: order.get(t, 0)) if any(ts) else ""
            # the size the ORIGINAL files had: does the replacement change C's accept / reject decision?
            if rec["status"] in ("merged", "trivial", "size-mismatch") and vers != ("original", "original"):
                rec["note"] = (rec["note"] + " " if rec["note"] else "") + original_size_note(rec)
    if partial:
        print(f"PARTIAL after {a.budget:.0f} s: {len(cache)} pairs cached; rerun to continue (nothing written yet)")
        return 3
    finish(pairs)
    return 0


def original_size_note(rec) -> str:
    from PIL import Image

    vfs = ROOT / "work/vfs-high"
    try:
        with Image.open(vfs / rec["colour_vpath"]) as c, Image.open(vfs / rec["alpha_vpath"]) as al:
            same = c.size == al.size
            return f"originals {c.size[0]}x{c.size[1]} / {al.size[0]}x{al.size[1]}" + ("" if same else " (C ignores the ORIGINAL companion)")
    except Exception as e:  # noqa: BLE001
        return f"originals unreadable: {e}"[:80]


def finish(pairs) -> None:
    # dedupe identical merged PNGs: the first base (sorted) owns the file and the upload
    owner = {}
    for rec in pairs:
        if rec["status"] == "merged" and rec["merged_sha256"]:
            owner.setdefault(rec["merged_sha256"], rec)
    for rec in pairs:
        st = rec["status"]
        w, h = int(rec.get("width") or 0), int(rec.get("height") or 0)
        rec["over_limit"] = ">4096" if max(w, h) > DOC_MAX else ">1024" if max(w, h) > TILE else ""
        if st == "merged":
            o = owner[rec["merged_sha256"]]
            if o is not rec:
                rec["dedupe"] = o["base"]
                rec["upload"] = "no:same-png-as-dedupe"
            elif rec.get("review", "").startswith("unreviewed"):
                rec["upload"] = "no:unreviewed-source"
            else:
                rec["upload"] = "yes"
        else:
            rec["upload"] = "no:" + (st or "?")
    with open(TSV, "w", encoding="utf-8", newline="\n") as f:
        f.write("# " + "\t".join(COLUMNS) + "   (tools/textures/merge_alpha.py; PNGs in work/textures/merged/)\n")
        for rec in pairs:
            f.write("\t".join(str(rec.get(k, "")).replace("\t", " ") for k in COLUMNS) + "\n")
    report(pairs)


def top(v: str) -> str:
    return v.split("/", 1)[0] + "/" if "/" in v else "(root)"


def report(pairs) -> None:
    by = defaultdict(Counter)
    for rec in pairs:
        t = top(rec["alpha_vpath"])
        c = by[t]
        c["companions"] += 1
        c[rec["status"]] += 1
        if rec["status"] in ("merged", "trivial"):
            c["used"] += 1
        if rec["upload"] == "yes":
            c["upload"] += 1
            c["bytes"] += int(rec["png_bytes"])
            if rec["over_limit"]:
                c["over" + rec["over_limit"]] += 1
    keys = ["companions", "used", "merged", "trivial", "size-mismatch", "no-base", "not-loaded", "alpha-decode-error",
            "colour-decode-error", "cmyk", "upload", "bytes", "over>1024", "over>4096"]
    tot = Counter()
    print("folder\t" + "\t".join(keys))
    for t in sorted(by):
        tot.update(by[t])
        print(t + "\t" + "\t".join(str(by[t][k]) for k in keys))
    print("TOTAL\t" + "\t".join(str(tot[k]) for k in keys))
    roles = defaultdict(Counter)
    for rec in pairs:
        if rec["upload"] == "yes":
            roles[rec["role"]]["n"] += 1
            roles[rec["role"]]["bytes"] += int(rec["png_bytes"])
    print("uploads by role: " + ", ".join(f"{r} {c['n']} ({c['bytes'] / 1e6:.1f} MB)" for r, c in sorted(roles.items())))
    print(f"wrote {TSV.relative_to(ROOT)} ({len(pairs)} rows)")


if __name__ == "__main__":
    sys.exit(main())
