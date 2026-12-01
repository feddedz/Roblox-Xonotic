#!/usr/bin/env python3
"""M1-UPLOAD: upload every texture of the release to Roblox as Image assets, byte-for-byte (the -high build
ships only .jpg, which Open Cloud accepts as is; nothing re-encoded or resized).

  python3 tools/upload/upload_images.py --user-id <id> [--jobs 8] [--limit N] [--type Image|Decal]
  python3 tools/upload/upload_images.py --user-id 0 --set alpha-merge --batch 100 --dry-run [--roles base]
      -> the merged RGBA PNGs of tools/textures/merge_alpha.py (assets/manifest/alpha-merge.tsv): prints count,
         bytes and the batches; --dry-run touches no network and writes nothing. Without --dry-run it runs the
         same gated batches as the texture set (owner's yes after the review sheet first: Q-016).

Unique by sha256 (pk3 symlinks and duplicates share one asset). Resumable: results are appended to
assets/manifest/roblox-images.tsv as each upload finishes; done sha256s are skipped on the next run.
Same safety as tools/sounds/upload_audio.py (expectedPrice 0, 429 back-off; key injected by the proxy).
"""
import argparse, json, sys, threading
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tools/sounds"))
import upload_audio as U  # noqa: E402

IDS = ROOT / "assets/manifest/roblox-images.tsv"
CT = {".jpg": "image/jpeg", ".jpeg": "image/jpeg", ".png": "image/png", ".tga": "image/tga", ".bmp": "image/bmp"}


def upload(path, vpath, sha, user, atype):
    # Neutral display name: Roblox also moderates names, and paths contain words like "blood"/"gore".
    # The game finds assets by id (roblox-images.tsv), so the name has no effect in game.
    name = f"Xonotic texture {sha[:12]}"
    meta = {"assetType": atype, "displayName": name,
            "description": f"Texture from the open-source game Xonotic 0.8.6 (GPLv3+), sha256 {sha[:16]}",
            "creationContext": {"creator": {"userId": user}, "expectedPrice": 0}}
    body, ctype = U.multipart({"request": (None, "application/json", json.dumps(meta).encode()),
                               "fileContent": (path.name, CT[path.suffix.lower()], path.read_bytes())})
    op = U.request("POST", f"{U.API}/assets", body, ctype)
    opid = op.get("path", "").removeprefix("operations/")
    for _ in range(120):
        if op.get("done"):
            break
        U.time.sleep(2)
        op = U.request("GET", f"{U.API}/operations/{opid}")
    if not op.get("done"):
        return "", opid, "pending", "not done after 240 s"
    if op.get("error"):
        return "", opid, "error", json.dumps(op["error"])[:300]
    r = op.get("response", {})
    return str(r.get("assetId", "")), opid, "ok", json.dumps(r.get("moderationResult", {}))


MERGED = ROOT / "work/textures/merged"
ALPHA_MANIFEST = ROOT / "assets/manifest/alpha-merge.tsv"


ALPHA_REVIEW = ROOT / "assets/manifest/alpha-merge-review.tsv"


def merged_review_held(path=None):
    """vpath -> verdict of every merged image whose own review (alpha-merge-review.tsv: columns n, page, tile,
    vpath, flags, verdict, ...) is not "ok" (hold / fix-needed). No review file = nothing may be uploaded: the
    merged images must have been looked at as merged images, not only through their sources."""
    path = path or ALPHA_REVIEW
    if not path.exists():
        raise SystemExit(f"{path.name} is missing: review the merged images first (tools/textures/merge_review.py)")
    held = {}
    for l in path.read_text(encoding="utf-8").splitlines():
        if not l or l.startswith("#"):
            continue
        f = l.split("\t")
        if len(f) >= 6 and f[5] != "ok":
            held[f[3]] = f[5]
    return held


def alpha_merge_todo(done, manifest=None, roles="all", merged_review=None):
    """--set alpha-merge (M1-TEX-ALPHA, Q-016): the merged RGBA PNGs of tools/textures/merge_alpha.py that
    assets/manifest/alpha-merge.tsv marks upload = yes (non-trivial alpha, one per identical PNG, both sources in the
    owner's review indexes). Same row shape as the texture set: (vpath, key sha256, file, tier). The review rules of
    the normal set apply through the sources: a row whose review is not "reviewed" or whose source asset was
    Rejected is refused here even if the manifest says yes; the tier is the stricter tier of the two sources."""
    manifest = manifest or ALPHA_MANIFEST
    lines = manifest.read_text(encoding="utf-8").splitlines()
    cols = lines[0].lstrip("# ").split("   ")[0].split("\t")
    want = None if roles == "all" else set(roles.split(","))
    held = merged_review_held() if merged_review is None else merged_review
    todo, refused, seen = [], [], set()
    rows = [dict(zip(cols, l.split("\t"))) for l in lines[1:] if l and not l.startswith("#")]
    # a held image's pixels are held under every name: identical merged PNGs share its verdict
    heldkeys = {r["merged_sha256"]: held[r["base"]] for r in rows if r["base"] in held}
    for r in rows:
        if r["upload"] != "yes" or (want is not None and r["role"] not in want):
            continue
        if r["base"] in held or r["merged_sha256"] in heldkeys:
            # the review of the MERGED image itself (assets/manifest/alpha-merge-review.tsv) did not say ok
            verdict = held.get(r["base"]) or heldkeys[r["merged_sha256"]]
            refused.append((r["base"], "merged image: " + verdict, r["roblox_state"]))
            continue
        if r["review"] != "reviewed" or "Rejected" in r["roblox_state"]:
            refused.append((r["base"], r["review"], r["roblox_state"]))
            continue
        key = r["merged_sha256"]
        if key in done or key in seen:
            continue
        seen.add(key)
        v = r["colour_vpath"][:-4] + ".png"
        todo.append((v, key, MERGED / v, r["tier"], r["role"]))
    return todo, refused


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--user-id", required=True)
    ap.add_argument("--set", default="textures", choices=("textures", "alpha-merge"),
                    help="textures = upload-ready.tsv (default); alpha-merge = merged RGBA PNGs (alpha-merge.tsv)")
    ap.add_argument("--roles", default="all", help="--set alpha-merge only: comma list of roles (base,norm,gloss,...)")
    ap.add_argument("--jobs", type=int, default=8)
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--type", default="Image")
    ap.add_argument("--tier", default="all", help="only this tier of assets/manifest/texture-review.tsv (auto/review/approved)")
    ap.add_argument("--batch", type=int, default=300, help="upload N, then wait until Roblox moderated all of them")
    ap.add_argument("--max-batches", type=int, default=1000)
    ap.add_argument("--dry-run", action="store_true", help="list what would be uploaded, upload nothing")
    a = ap.parse_args(argv)
    done, probe = set(), ""
    if IDS.exists():
        for l in IDS.read_text().splitlines():
            c = l.split("\t")
            if not l.startswith("#") and len(c) > 4 and c[4] == "ok":
                done.add(c[0])
                probe = c[2]
    elif not a.dry_run:
        IDS.write_text("# sha256\tvpath\tasset_id\toperation\tstatus\tdetail\n")
    if a.set == "alpha-merge":
        todo, refused = alpha_merge_todo(done, roles=a.roles)
        for base, rev, st in refused:
            print(f"  REFUSED (source review): {base} ({rev}, {st})")
        if a.tier != "all":
            todo = [x for x in todo if x[3] == a.tier]
        if a.limit:
            todo = todo[: a.limit]
        missing = [str(p) for _, _, p, _, _ in todo if not p.exists()]
        if missing:
            sys.exit(f"{len(missing)} merged PNGs missing (run tools/textures/merge_alpha.py), e.g. {missing[0]}")
        size = sum(p.stat().st_size for _, _, p, _, _ in todo)
        nb = (len(todo) + a.batch - 1) // a.batch
        roles = {}
        for x in todo:
            roles[x[4]] = roles.get(x[4], 0) + 1
        print(f"alpha-merge: {len(done)} done, {len(todo)} to upload, {size} bytes ({size / 1e6:.1f} MB), "
              f"{nb} batches of {a.batch}; roles {roles}", flush=True)
        if a.dry_run:
            for b in range(nb):
                chunk = todo[b * a.batch:(b + 1) * a.batch]
                print(f"  batch {b + 1}: {len(chunk)} files, {sum(p.stat().st_size for _, _, p, _, _ in chunk)} bytes, "
                      f"{chunk[0][0]} .. {chunk[-1][0]}")
            print("dry run: nothing uploaded, no network")
            return
        todo = [(v, key, p) for v, key, p, _, _ in todo]
    else:
        todo = texture_todo(done, a)
        print(f"{len(done)} done, {len(todo)} to upload", flush=True)
        if a.dry_run:
            for v, key, p in todo[:20]:
                print(f"  would upload {v} ({p.relative_to(ROOT)})")
            return
    upload_all(todo, probe, a)


def texture_todo(done, a):
    # Reviewed set (tools/upload/build_ready.py): key = sha256 of the file actually uploaded, so a fixed
    # version of an already-uploaded original is uploaded as a new asset; originals keep their old key.
    todo, seen = [], set()
    for l in (ROOT / "assets/manifest/upload-ready.tsv").read_text().splitlines():
        if not l or l.startswith("#"):
            continue
        v, kind, ready_sha, orig_sha = l.split("\t")[:4]
        key = orig_sha if kind == "original" else ready_sha
        if key in done or key in seen:
            continue
        seen.add(key)
        todo.append((v, key, ROOT / "work/upload/ready" / v))
    tiers = {}
    tf = ROOT / "assets/manifest/texture-review.tsv"
    for l in tf.read_text().splitlines():
        if l and not l.startswith("#"):
            v, k = l.split("\t")[:2]
            tiers[v] = k
    if a.tier != "all":
        todo = [x for x in todo if tiers.get(x[0]) == a.tier]
    if a.limit:
        todo = todo[: a.limit]
    return todo


def upload_all(todo, probe, a):
    if probe:  # key check on an asset we own: a missing/blocked key stops here, not after a batch of error rows
        try:
            U.request("GET", f"{U.API}/assets/{probe}?readMask=moderationResult")
        except RuntimeError as e:
            sys.exit(f"preflight: cannot read asset {probe} - nothing uploaded: {e}")
    lock, n = threading.Lock(), {"ok": 0, "err": 0, "i": 0}

    stop = threading.Event()

    def one(t):
        vpath, sha, p = t
        if stop.is_set():
            return
        try:
            res = upload(p, vpath, sha, a.user_id, a.type)
        except RuntimeError as e:
            res = ("", "", "error", str(e)[:300])
        if "moderated" in res[3] or "403" in res[3]:
            stop.set()  # account blocked (unacknowledged warning / suspension): stop everything at once
        with lock:
            with open(IDS, "a") as f:
                f.write("\t".join([sha, vpath, *res[:3], res[3].replace("\t", " ").replace("\n", " ")]) + "\n")
            n["ok" if res[2] == "ok" else "err"] += 1
            n["i"] += 1
            if res[2] != "ok" or n["i"] % 250 == 0:
                print(f"[{n['i']}/{len(todo)}] {res[2]} {vpath} {res[0] or res[3][:150]}", flush=True)

    def moderation_gate(ids):
        """Wait until every asset of the batch is moderated; False if any is rejected or the account is moderated."""
        pending = set(ids)
        for _ in range(90):  # up to 45 min
            for aid in list(pending):
                try:
                    r = U.request("GET", f"{U.API}/assets/{aid}?readMask=moderationResult")
                except RuntimeError as e:
                    print(f"gate: {e}", flush=True)
                    return False
                st = r.get("moderationResult", {}).get("moderationState", "")
                if st == "Rejected":
                    print(f"gate: asset {aid} REJECTED - stopping", flush=True)
                    return False
                if st == "Approved":
                    pending.discard(aid)
            if not pending:
                return True
            U.time.sleep(30)
        print(f"gate: {len(pending)} still in review after 45 min - stopping to be safe", flush=True)
        return False

    for b in range(min(a.max_batches, (len(todo) + a.batch - 1) // a.batch)):
        chunk = todo[b * a.batch:(b + 1) * a.batch]
        before = n["ok"]
        start = IDS.read_text().count("\n")
        with ThreadPoolExecutor(max_workers=a.jobs) as ex:
            list(ex.map(one, chunk))
        new = [l.split("\t")[2] for l in IDS.read_text().splitlines()[start:] if "\tok\t" in l]
        if n["err"] or n["ok"] == before:
            print(f"batch {b + 1}: upload errors - stopping", flush=True)
            break
        print(f"batch {b + 1}: {len(new)} uploaded, waiting for moderation...", flush=True)
        if not moderation_gate(new):
            break
        print(f"batch {b + 1}: all approved", flush=True)
    print(f"done: {n['ok']} ok, {n['err']} not ok", flush=True)


if __name__ == "__main__":
    main()
