#!/usr/bin/env python3
"""The one place that says which Roblox asset the game must use for every texture file of the release.

  python3 tools/upload/asset_index.py           -> check only: is every file covered by a current asset?
  python3 tools/upload/asset_index.py --write   -> assets/manifest/texture-assets.tsv
                                                   + platform/render/texture_assets.luau (+ _N data parts)
                                                   + platform/render/texture_merged.luau (+ _N parts): merged
                                                     RGBA ids of jpg + _alpha.jpg pairs (empty until uploaded)
                                                     and their hasalpha (from assets/manifest/alpha-merge.tsv)

Why it is needed: roblox-images.tsv is an upload log. It also holds old uploads of files that later got a
Roblox-safe fixed version (gore_fix / content_fix / content_fix3 / content_fix4), and it is keyed by checksum,
not by file name. The CURRENT version of a file is: vfs-high.tsv (vpath -> sha256 of the original) ->
upload-ready.tsv (original sha256 -> which version is uploaded: original or fixed*) -> roblox-images.tsv
(sha256 of that version -> asset id). Files with identical bytes (pk3 duplicates, symlinks) share one asset.
This tool resolves that chain for all texture vpaths, refuses to write if any file has no asset, and reports
assets that are not Approved + Active (from roblox-assets-state.tsv, tools/upload/check_assets.py).
Sounds have the same thing already: platform/sound/audio_assets.luau (tools/sounds/audio_plan.py); they are
only checked here. Re-run with --write after every upload.
"""
import argparse
import re
import sys
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
M = ROOT / "assets/manifest"
TSV = M / "texture-assets.tsv"
LUA = ROOT / "platform/render/texture_assets.luau"
PART_CHARS = 180_000  # G-024: keep modules under ~190k characters


def rows(name):
    return [l.split("\t") for l in (M / name).read_text(encoding="utf-8").splitlines() if l and not l.startswith("#")]


def resolve():
    """[(vpath, asset id or '', source, representative vpath)] for every texture .jpg of the release."""
    ready = {c[3]: c for c in rows("upload-ready.tsv")}  # original sha -> (vpath, source, ready sha, original sha, ...)
    up = {c[0]: c[2] for c in rows("roblox-images.tsv") if len(c) > 4 and c[4] == "ok"}
    out = []
    for c in rows("vfs-high.tsv"):
        v, kind, sha = c[0], c[1], c[4]
        if kind != "texture" or not v.endswith(".jpg"):
            continue
        r = ready.get(sha)
        if r is None:
            out.append((v, "", "not in upload-ready.tsv", ""))
            continue
        out.append((v, up.get(r[3] if r[1] == "original" else r[2], ""), r[1], r[0]))
    return out


MERGED_LUA = ROOT / "platform/render/texture_merged.luau"
MERGE_TSV = M / "alpha-merge.tsv"


def merge_rows():
    """assets/manifest/alpha-merge.tsv (tools/textures/merge_alpha.py) as dicts; [] when it does not exist."""
    if not MERGE_TSV.exists():
        return []
    lines = MERGE_TSV.read_text(encoding="utf-8").splitlines()
    cols = lines[0].lstrip("# ").split("   ")[0].split("\t")
    return [dict(zip(cols, l.split("\t"))) for l in lines[1:] if l and not l.startswith("#")]


def merged_index(mrows, uploaded, rejected=None):
    """(ids, hasalpha) for the renderer (M1-TEX-ALPHA, Q-016), both keyed by the colour .jpg vpath:
      ids[v]      = asset id of the merged RGBA upload of v + its _alpha.jpg (uploaded = upload-log sha256 -> id;
                    rows that share a PNG share the id); only pairs whose merged PNG has been uploaded.
      hasalpha[v] = what gl_rmain.c's alpha scan finds for v after image.c's merge: True = some alpha < 255,
                    False = the companion is all 255 or C ignores it (size mismatch / decode error). Pairs the engine
                    never merges (no base, another format loads first) are not listed."""
    if rejected is None:
        rejected = rejected_merged()
    # an image Roblox rejected is never referenced, under any name that shares its pixels (G-068)
    badsha = {r.get("merged_sha256") for r in mrows if r.get("base") in rejected}
    ids, hasalpha = {}, {}
    for r in mrows:
        st = r.get("status", "")
        if st in ("no-base", "not-loaded", ""):
            continue
        v = r["colour_vpath"]
        hasalpha[v] = st == "merged"
        if st == "merged" and r.get("merged_sha256") in uploaded and r.get("merged_sha256") not in badsha:
            ids[v] = uploaded[r["merged_sha256"]]
    return ids, hasalpha


def rejected_merged():
    """Base vpaths of merged images whose row in assets/manifest/alpha-merge-review.tsv has the verdict
    "rejected" (Roblox moderation rejected the upload)."""
    f = M / "alpha-merge-review.tsv"
    out = set()
    if f.exists():
        for l in f.read_text(encoding="utf-8").splitlines():
            c = l.split("\t")
            if not l.startswith("#") and len(c) >= 6 and c[5] == "rejected":
                out.add(c[3])
    return out


def write_merged(ids, hasalpha) -> int:
    """platform/render/texture_merged.luau (+ texture_merged_N.luau parts); returns the number of parts."""
    head = ("--!strict\n-- GENERATED by tools/upload/asset_index.py from assets/manifest/{alpha-merge,roblox-images}.tsv. "
            "Do not edit.\n")
    entries = [("ids", v, str(i)) for v, i in sorted(ids.items())] + \
              [("hasalpha", v, "true" if a else "false") for v, a in sorted(hasalpha.items())]
    parts, cur = [], []
    for e in entries:
        assert '"' not in e[1] and "\\" not in e[1], e[1]
        cur.append(e)
        if sum(len(x[1]) + 30 for x in cur) > PART_CHARS:
            parts.append(cur)
            cur = []
    if cur or not parts:
        parts.append(cur)
    for old in MERGED_LUA.parent.glob("texture_merged_*.luau"):
        old.unlink()
    for i, p in enumerate(parts, 1):
        body = []
        for key in ("ids", "hasalpha"):
            items = "".join(f'\t\t["{v}"] = {val},\n' for k, v, val in p if k == key)
            body.append(f"\t{key} = {{\n{items}\t}},\n" if items else f"\t{key} = {{}},\n")  # StyLua's form
        with open(MERGED_LUA.parent / f"texture_merged_{i}.luau", "w", encoding="utf-8", newline="\n") as f:
            f.write(head + f"-- Part {i} of {len(parts)} of texture_merged.luau (G-024).\nreturn {{\n" + "".join(body) + "}\n")
    with open(MERGED_LUA, "w", encoding="utf-8", newline="\n") as f:
        f.write(head + "-- The <name>.jpg + <name>_alpha.jpg pairs image.c merges into one RGBA image (M1-TEX-ALPHA, Q-016):\n"
                "--   ids[vpath]      Roblox asset id of the merged RGBA upload of the colour .jpg vpath (empty until the\n"
                "--                   merged images are uploaded; use the plain texture_assets id otherwise)\n"
                "--   hasalpha[vpath] true when the merged image has a pixel with alpha < 255 (gl_rmain.c's scan), false\n"
                "--                   when the companion is all 255 or image.c ignores it (size mismatch)\n"
                "local all: { ids: { [string]: number }, hasalpha: { [string]: boolean } } = { ids = {}, hasalpha = {} }\n\n"
                "local function add(part: any)\n\tfor k, v in part.ids do\n\t\tall.ids[k] = v\n\tend\n"
                "\tfor k, v in part.hasalpha do\n\t\tall.hasalpha[k] = v\n\tend\nend\n\n"
                + "".join(f'add(require("./texture_merged_{i}"))\n' for i in range(1, len(parts) + 1))
                + "\nreturn all\n")
    return len(parts)


def states():
    f = M / "roblox-assets-state.tsv"
    return {c[0]: (c[4], c[5]) for c in rows(f.name)} if f.exists() else {}


def check_sounds(st) -> int:
    plan = {c[0]: c[16].strip() for c in rows("audio-plan.tsv") if len(c) > 16}
    lua = dict(re.findall(r'\["([^"]+)"\] = (\d+),', (ROOT / "platform/sound/audio_assets.luau").read_text(encoding="utf-8")))
    want = [c[0] for c in rows("vfs-high.tsv") if c[1] in ("sound", "music") and not c[0].endswith(".mid")]
    bad = [v for v in want if not plan.get(v) or lua.get(v) != plan.get(v)]
    notok = [(v, *st[plan[v]]) for v in want if plan.get(v) in st and st[plan[v]][0] != "Approved"]
    print(f"sounds: {len(want)} files, {len(want) - len(bad)} in audio_assets.luau with the planned asset id")
    for v in bad:
        print("  MISSING/STALE sound", v)
    for v, mod, s in notok:
        print(f"  sound not usable: {v} ({mod})")
    return len(bad)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--write", action="store_true")
    a = ap.parse_args()
    res, st = resolve(), states()
    missing = [r for r in res if not r[1]]
    print(f"textures: {len(res)} files, {len({r[1] for r in res if r[1]})} assets, sources:",
          dict(Counter(r[2] for r in res)))
    for v, _, src, rep in missing[:60]:
        print(f"  NO ASSET YET: {v} ({src})")
    if len(missing) > 60:
        print(f"  ... and {len(missing) - 60} more")
    notok = [(r, st[r[1]]) for r in res if r[1] in st and not (st[r[1]][0].startswith("Approved") and st[r[1]][1] in ("Active", "?"))]
    unread = sum(1 for r in res if r[1] and r[1] not in st)
    for r, (mod, s) in notok:
        print(f"  NOT USABLE: {r[0]} asset {r[1]} is {mod}/{s}")
    print(f"textures: {len(missing)} files without an asset, {len(notok)} with an unusable asset, "
          f"{unread} whose asset state has not been read yet (run check_assets.py)")
    bad_sounds = check_sounds(st)
    if not a.write:
        sys.exit(1 if missing or bad_sounds else 0)
    if missing:
        sys.exit("not written: upload the missing files first")
    with open(TSV, "w", encoding="utf-8", newline="\n") as f:
        f.write("# vpath\tasset_id\tversion (original|fixed*|blurred)\tsame file as (the vpath it was uploaded under)\t"
                "moderation/state when last read\n")
        for v, aid, src, rep in res:
            f.write(f"{v}\t{aid}\t{src}\t{'' if rep == v else rep}\t{'/'.join(st.get(aid, ('not read',)))}\n")
    head = ("--!strict\n-- GENERATED by tools/upload/asset_index.py from assets/manifest/{vfs-high,upload-ready,roblox-images}.tsv. "
            "Do not edit.\n")
    parts, cur = [], []
    for v, aid, _, _ in res:
        assert '"' not in v and "\\" not in v, v
        cur.append(f'\t["{v}"] = {aid},\n')
        if sum(map(len, cur)) > PART_CHARS:
            parts.append(cur)
            cur = []
    if cur:
        parts.append(cur)
    for old in LUA.parent.glob("texture_assets_*.luau"):
        old.unlink()
    for i, p in enumerate(parts, 1):
        with open(LUA.parent / f"texture_assets_{i}.luau", "w", encoding="utf-8", newline="\n") as f:
            f.write(head + f"-- Part {i} of {len(parts)} of texture_assets.luau (split to stay under the script size limit, G-024).\n"
                    "return {\n" + "".join(p) + "}\n")
    with open(LUA, "w", encoding="utf-8", newline="\n") as f:
        f.write(head + "-- Roblox image asset id of every texture file of the release (vpath as DarkPlaces opens it), always the\n"
                "-- CURRENT version: files that got a Roblox-safe fixed version point at the fixed upload, never at the old\n"
                "-- one; identical files share an id. Use it as `rbxassetid://<id>`.\n"
                "local all: { [string]: number } = {}\n\n"
                "local function add(part: { [string]: number })\n\tfor vpath, id in part do\n\t\tall[vpath] = id\n\tend\nend\n\n"
                + "".join(f'add(require("./texture_assets_{i}"))\n' for i in range(1, len(parts) + 1))
                + "\nreturn all\n")
    print(f"wrote {TSV.relative_to(ROOT)} and {LUA.relative_to(ROOT)} (+ {len(parts)} parts)")
    up = {c[0]: c[2] for c in rows("roblox-images.tsv") if len(c) > 4 and c[4] == "ok"}
    mids, mal = merged_index(merge_rows(), up)
    n = write_merged(mids, mal)
    print(f"wrote {MERGED_LUA.relative_to(ROOT)} (+ {n} parts): {len(mids)} merged ids, {len(mal)} alpha pairs "
          f"({sum(mal.values())} with alpha)")


if __name__ == "__main__":
    main()
