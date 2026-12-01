#!/usr/bin/env python3
"""Sound file metadata DarkPlaces' loaders read, for engine/snd_main.luau's S_LoadSound (M8-SOUND).

  python3 tools/sounds/sound_info.py [--vfs work/vfs-high] [--out game/generated/soundinfo]
                                     [--manifest assets/manifest/audio-plan.tsv]

The Roblox port does not decode audio (Roblox mixes), but the sound logic needs what DarkPlaces' decoders find in
the file headers: sfx->format (speed, width, channels), sfx->total_length, sfx->loopstart (snd_main.h sfx_t), the
ReplayGain tags and the file size (sfx->memsize, `soundlist`). This reads them from the extracted files with the
readers of the C loaders, without decoding:
  * WAV: snd_wav.c GetWavinfo L131-224 (FindChunk / FindNextChunk L68-104: RIFF/WAVE, `fmt `, `cue ` + the
    cooledit LIST `mark` loop length, `data`) and S_LoadWavFile L268-348 (RIFF/WAVE check L287, loopstart L340-344).
  * Ogg Vorbis: what snd_ogg.c OGG_LoadVorbisFile L603-718 gets from libvorbisfile: ov_info (identification header:
    channels, rate), ov_pcm_total (the granule position of the stream's last page, minus the first granule when the
    stream does not start at 0), ov_comment (the comment header), then OGG_DecodeTags L545-594 (REPLAYGAIN_TRACK_PEAK /
    _GAIN, LOOP_START + LOOP_END / LOOP_LENGTH, LOOPSTART + LOOPLENGTH / LOOPEND, LOOPPOINT; atof, bound to
    [0, numsamples], (unsigned int)). vorbis_comment_query matches tag names case-insensitively.
Only .wav / .ogg are listed: snd_mem.c S_LoadSound L335-362 never opens anything else.

Writes game/generated/soundinfo/init.luau + part modules (gitignored like the other generated data):
  vpath -> { kind (1 wav, 2 ogg, 0 = the loader rejects the file), speed, width, channels, pcmtotal (frames before
  LOOP_END / LOOP_LENGTH: snd_ogg.c's streaming decision and cache size use it), total_length, loopstart, filesize,
  peak, gaindb }
and cross-checks rate / channels / loop start / duration against assets/manifest/audio-plan.tsv.
"""
import argparse
import re
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PER_MODULE = 1000


def atof(s: str) -> float:
    """C atof: the longest leading decimal float, 0 if none."""
    m = re.match(r"\s*([+-]?(\d+\.?\d*([eE][+-]?\d+)?|\.\d+([eE][+-]?\d+)?))", s)
    return float(m.group(1)) if m else 0.0


def bound_uint(lo, x, hi):
    # (unsigned int) bound(0, x, numsamples): mathlib.h bound
    v = (x if x < hi else hi) if x >= lo else lo
    return int(v)


# ---------------------------------------------------------------- WAV (snd_wav.c)


def wav_info(data: bytes):
    """snd_wav.c GetWavinfo L131-224 + S_LoadWavFile L268-348; None when S_LoadWavFile returns false."""
    if data[0:4] != b"RIFF" or data[8:12] != b"WAVE":  # S_LoadWavFile L287
        return None
    end = len(data)
    st = {"last": 0, "len": 0}

    def find_next(start_data, name):
        # FindNextChunk L68-98 (data_p = last_chunk; ...)
        while True:
            p = st["last"]
            if p >= end:
                return None
            p += 4
            if p + 4 > end:
                return None
            ln = struct.unpack_from("<i", data, p)[0]
            p += 4
            st["len"] = ln
            if ln < 0:
                return None
            if p + ln > end:
                return None
            p -= 8
            st["last"] = p + 8 + ((ln + 1) & ~1)
            if data[p : p + 4] == name:
                return p

    def find(iff_data, name):
        st["last"] = iff_data
        return find_next(iff_data, name)

    info = dict(rate=0, width=0, channels=0, loopstart=0, samples=0)
    p = find(0, b"RIFF")
    if not (p is not None and data[p + 8 : p + 12] == b"WAVE"):
        return info
    iff_data = p + 12
    p = find(iff_data, b"fmt ")
    if p is None:
        return info
    p += 8
    fmt = struct.unpack_from("<h", data, p)[0]
    if fmt != 1:
        return info
    info["channels"] = struct.unpack_from("<h", data, p + 2)[0]
    info["rate"] = struct.unpack_from("<i", data, p + 4)[0]
    info["width"] = int(struct.unpack_from("<h", data, p + 14)[0] / 8)
    p = find(iff_data, b"cue ")
    if p is not None:
        info["loopstart"] = struct.unpack_from("<i", data, p + 32)[0]
        q = find_next(iff_data, b"LIST")
        if q is not None and data[q + 28 : q + 32] == b"mark":
            i = struct.unpack_from("<i", data, q + 24)[0]
            info["samples"] = info["loopstart"] + i
    else:
        info["loopstart"] = -1
    p = find(iff_data, b"data")
    if p is None:
        return info
    nbytes = struct.unpack_from("<i", data, p + 4)[0]
    samples = int(int(nbytes / info["width"]) / info["channels"]) if info["width"] and info["channels"] else 0
    if info["samples"]:
        if samples < info["samples"]:
            info["samples"] = samples
    else:
        info["samples"] = samples
    return info


# ---------------------------------------------------------------- Ogg Vorbis (libvorbisfile as snd_ogg.c uses it)


def ogg_pages(data: bytes):
    i = 0
    n = len(data)
    while i + 27 <= n:
        if data[i : i + 4] != b"OggS":
            j = data.find(b"OggS", i + 1)
            if j < 0:
                return
            i = j
            continue
        htype = data[i + 5]
        granule = struct.unpack_from("<q", data, i + 6)[0]
        serial = struct.unpack_from("<I", data, i + 14)[0]
        nseg = data[i + 26]
        lacing = data[i + 27 : i + 27 + nseg]
        body = i + 27 + nseg
        yield htype, granule, serial, lacing, body
        i = body + sum(lacing)


def ogg_info(data: bytes):
    packets = []
    cur = b""
    serial0 = None
    last_granule = None
    first_audio_granule = None
    for htype, granule, serial, lacing, body in ogg_pages(data):
        if serial0 is None:
            serial0 = serial
        if serial != serial0:
            continue
        off = body
        for seg in lacing:
            cur += data[off : off + seg]
            off += seg
            if seg < 255:
                packets.append(cur)
                cur = b""
        if granule != -1:
            last_granule = granule
            if first_audio_granule is None and len(packets) > 3:
                first_audio_granule = granule
    if len(packets) < 2 or packets[0][:7] != b"\x01vorbis":
        return None
    ident = packets[0]
    channels = ident[11]
    rate = struct.unpack_from("<I", ident, 12)[0]
    tags = {}
    c = packets[1]
    if c[:7] == b"\x03vorbis":
        p = 7
        vl = struct.unpack_from("<I", c, p)[0]
        p += 4 + vl
        cnt = struct.unpack_from("<I", c, p)[0]
        p += 4
        for _ in range(cnt):
            ln = struct.unpack_from("<I", c, p)[0]
            p += 4
            s = c[p : p + ln].decode("utf-8", "replace")
            p += ln
            if "=" in s:
                k, v = s.split("=", 1)
                tags.setdefault(k.upper(), v)  # vorbis_comment_query(vc, tag, 0): the first match
    return dict(channels=channels, rate=rate, pcmtotal=last_granule or 0, tags=tags)


def ogg_decode_tags(tags, numsamples):
    """snd_ogg.c OGG_DecodeTags L545-594."""
    start = length = numsamples
    peak = gaindb = 0.0
    if "REPLAYGAIN_TRACK_PEAK" in tags:
        peak = atof(tags["REPLAYGAIN_TRACK_PEAK"])
    if "REPLAYGAIN_TRACK_GAIN" in tags:
        gaindb = atof(tags["REPLAYGAIN_TRACK_GAIN"])
    startc = lengthc = endc = None
    startc = tags.get("LOOP_START")
    if startc is not None:
        endc = tags.get("LOOP_END")
        if endc is None:
            lengthc = tags.get("LOOP_LENGTH")
    else:
        startc = tags.get("LOOPSTART")
        if startc is not None:
            lengthc = tags.get("LOOPLENGTH")
            if lengthc is None:
                endc = tags.get("LOOPEND")
        else:
            startc = tags.get("LOOPPOINT")
    if startc is not None:
        start = bound_uint(0, atof(startc), numsamples)
        if endc is not None:
            length = bound_uint(0, atof(endc), numsamples)
        elif lengthc is not None:
            length = bound_uint(0, start + atof(lengthc), numsamples)
    return start, length, peak, gaindb


def file_info(p: Path):
    data = p.read_bytes()
    ext = p.suffix.lower()
    if ext == ".wav":
        w = wav_info(data)
        if w is None:
            return None
        total = w["samples"]
        loop = total if w["loopstart"] < 0 else w["loopstart"]
        loop = loop if loop < total else total  # min(loopstart, total_length)
        return dict(kind=1, speed=w["rate"], width=w["width"], channels=w["channels"], pcmtotal=total,
                    total=total, loop=loop, filesize=len(data), peak=0.0, gaindb=0.0)
    if ext == ".ogg":
        o = ogg_info(data)
        if o is None:
            return dict(kind=0, speed=0, width=0, channels=0, pcmtotal=0, total=0, loop=0, filesize=len(data),
                        peak=0.0, gaindb=0.0)
        start, length, peak, gaindb = ogg_decode_tags(o["tags"], o["pcmtotal"])
        return dict(kind=2, speed=o["rate"], width=2, channels=o["channels"], pcmtotal=o["pcmtotal"], total=length,
                    loop=start, filesize=len(data), peak=peak, gaindb=gaindb)
    return None


def num(x):
    return repr(float(x)) if isinstance(x, float) and x != int(x) else str(int(x))


def collect(vfs: Path):
    out = {}
    for base in ("sound", "music"):
        d = vfs / base
        if d.is_dir():
            for p in sorted(d.rglob("*")):
                if p.is_file() and p.suffix.lower() in (".wav", ".ogg"):
                    out[p.relative_to(vfs).as_posix()] = p
    return out


def cross_check(rows, manifest: Path):
    if not manifest.exists():
        return []
    issues = []
    with manifest.open(encoding="utf-8") as f:
        hdr = None
        for line in f:
            parts = line.rstrip("\n").split("\t")
            if line.startswith("#"):
                hdr = [h.split("(")[0] for h in parts]
                hdr[0] = hdr[0].lstrip("# ")
                continue
            r = dict(zip(hdr, parts))
            i = rows.get(r.get("vpath"))
            if i is None:
                continue
            if r.get("rate") and int(r["rate"]) != i["speed"]:
                issues.append(f"{r['vpath']}: rate manifest {r['rate']} file {i['speed']}")
            if r.get("channels") and int(r["channels"]) != i["channels"]:
                issues.append(f"{r['vpath']}: channels manifest {r['channels']} file {i['channels']}")
            ml = int(r["loop_start"]) if r.get("loop_start") else None
            fl = i["loop"] if i["loop"] < i["total"] else None
            if ml != fl:
                issues.append(f"{r['vpath']}: loop start manifest {ml} sfx loopstart {fl}")
            if r.get("duration_s") and i["speed"]:
                d = float(r["duration_s"])
                if abs(d - i["pcmtotal"] / i["speed"]) > 0.002:
                    issues.append(f"{r['vpath']}: duration manifest {d} file {i['pcmtotal'] / i['speed']:.6f}")
    return issues


def main(argv=None):
    ap = argparse.ArgumentParser()
    ap.add_argument("--vfs", default=str(ROOT / "work/vfs-high"))
    ap.add_argument("--out", default=str(ROOT / "game/generated/soundinfo"))
    ap.add_argument("--manifest", default=str(ROOT / "assets/manifest/audio-plan.tsv"))
    a = ap.parse_args(argv)
    vfs, out = Path(a.vfs), Path(a.out)
    if not vfs.is_dir():
        print(f"missing {vfs}", file=sys.stderr)
        return 1
    rows = {}
    for vpath, p in collect(vfs).items():
        i = file_info(p)
        if i is not None:
            rows[vpath] = i
    out.mkdir(parents=True, exist_ok=True)
    items = sorted(rows.items())
    parts = []
    for k, s in enumerate(range(0, len(items), PER_MODULE)):
        name = f"part{k + 1}"
        body = ["--!strict", f"-- GENERATED by tools/sounds/sound_info.py (part {k + 1}). Do not edit.", "return {"]
        for vpath, i in items[s : s + PER_MODULE]:
            q = vpath.replace("\\", "\\\\").replace('"', '\\"')
            vals = [i["kind"], i["speed"], i["width"], i["channels"], i["pcmtotal"], i["total"], i["loop"],
                    i["filesize"], i["peak"], i["gaindb"]]
            body.append(f'\t["{q}"] = {{ ' + ", ".join(num(v) for v in vals) + " },")
        body.append("}")
        (out / f"{name}.luau").write_text("\n".join(body) + "\n", encoding="utf-8")
        parts.append(name)
    init = [
        "--!strict",
        "-- GENERATED by tools/sounds/sound_info.py. Do not edit.",
        "-- sound file vpath -> { kind (1 wav, 2 ogg, 0 rejected), speed, width, channels, pcmtotal, total_length,",
        "-- loopstart, filesize, replaygain peak, replaygain gain dB } (see tools/sounds/sound_info.py)",
        "local all: { [string]: { number } } = {}",
        "for _, part in { " + ", ".join(f'require("@self/{n}")' for n in parts) + " } :: { { [string]: { number } } } do",
        "\tfor k, v in part do",
        "\t\tall[k] = v",
        "\tend",
        "end",
        "return all",
    ]
    (out / "init.luau").write_text("\n".join(init) + "\n", encoding="utf-8")
    loops = sum(1 for i in rows.values() if i["loop"] < i["total"])
    rg = sum(1 for i in rows.values() if i["peak"] or i["gaindb"])
    print(f"{len(rows)} sound files -> {out} ({len(parts)} parts); {loops} looped; {rg} with ReplayGain tags")
    issues = cross_check(rows, Path(a.manifest))
    print(f"manifest cross-check: {len(issues)} mismatches")
    for s in issues:
        print("  " + s)
    return 0


if __name__ == "__main__":
    sys.exit(main())
