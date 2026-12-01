import struct
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from sound_info import ROOT, file_info, ogg_decode_tags, wav_info  # noqa: E402

VFS = ROOT / "work/vfs-high"


def chunk(cid: bytes, body: bytes) -> bytes:
    return cid + struct.pack("<i", len(body)) + body + (b"\0" if len(body) & 1 else b"")


def wav(channels=1, rate=22050, bits=16, frames=100, cue=None, mark=None):
    fmt = struct.pack("<hhiihh", 1, channels, rate, rate * channels * bits // 8, channels * bits // 8, bits)
    body = b"WAVE" + chunk(b"fmt ", fmt)
    if cue is not None:
        body += chunk(b"cue ", struct.pack("<i", 1) + struct.pack("<iiiiii", 0, 0, 0, 0, 0, cue))
        if mark is not None:
            # cooledit LIST: data_p + 28 == "mark", samples in loop at data_p + 24
            body += chunk(b"LIST", b"adtl" + b"ltxt" + struct.pack("<i", 20) + struct.pack("<ii", 0, mark) + b"mark")
    body += chunk(b"data", b"\0" * (frames * channels * bits // 8))
    return b"RIFF" + struct.pack("<i", len(body)) + body


class SoundInfoTest(unittest.TestCase):
    def test_wav_plain(self):
        i = wav_info(wav(frames=100))
        self.assertEqual((i["rate"], i["width"], i["channels"], i["samples"], i["loopstart"]), (22050, 2, 1, 100, -1))

    def test_wav_cue_and_mark(self):
        i = wav_info(wav(frames=100, cue=10))
        self.assertEqual((i["loopstart"], i["samples"]), (10, 100))
        i = wav_info(wav(frames=100, cue=10, mark=50))
        self.assertEqual((i["loopstart"], i["samples"]), (10, 60))  # loopstart + samples in loop
        i = wav_info(wav(frames=100, cue=10, mark=500))
        self.assertEqual(i["samples"], 100)  # "bad loop length": clamped to the data

    def test_not_wav(self):
        self.assertIsNone(wav_info(b"OggS" + b"\0" * 40))

    def test_ogg_tags(self):
        self.assertEqual(ogg_decode_tags({}, 1000), (1000, 1000, 0.0, 0.0))
        self.assertEqual(ogg_decode_tags({"LOOP_START": "100"}, 1000)[:2], (100, 1000))
        self.assertEqual(ogg_decode_tags({"LOOP_START": "100", "LOOP_END": "900"}, 1000)[:2], (100, 900))
        self.assertEqual(ogg_decode_tags({"LOOP_START": "100", "LOOP_LENGTH": "50"}, 1000)[:2], (100, 150))
        self.assertEqual(ogg_decode_tags({"LOOPSTART": "5", "LOOPEND": "7"}, 1000)[:2], (5, 7))
        self.assertEqual(ogg_decode_tags({"LOOPPOINT": "2000"}, 1000)[:2], (1000, 1000))  # bound to numsamples
        self.assertEqual(ogg_decode_tags({"LOOP_START": "12.9x"}, 1000)[0], 12)  # atof, (unsigned int)
        self.assertEqual(ogg_decode_tags({"REPLAYGAIN_TRACK_GAIN": "-6.5 dB"}, 1)[3], -6.5)

    @unittest.skipUnless((VFS / "sound/weapons/shotgun_fire.ogg").exists(), "work/vfs-high not extracted")
    def test_real_files(self):
        i = file_info(VFS / "sound/weapons/shotgun_fire.ogg")
        self.assertEqual((i["kind"], i["speed"], i["channels"], i["total"], i["loop"]), (2, 44100, 2, 88200, 88200))
        i = file_info(VFS / "sound/cdtracks/heavymetal.ogg")
        self.assertEqual((i["speed"], i["loop"]), (48000, 1289185))
        self.assertLess(i["total"], i["pcmtotal"])  # LOOP_END / LOOP_LENGTH shortens the sound
        t = file_info(VFS / "sound/weapons/tuba1_loopnote0.ogg")
        self.assertLess(t["loop"], t["total"])
        self.assertNotEqual(t["peak"], 0.0)


if __name__ == "__main__":
    unittest.main()
