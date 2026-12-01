"""tools/textures/merge_alpha.py: image.c's companion rules and pixel merge, on synthetic files (no game data)."""
import hashlib
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import merge_alpha as MA  # noqa: E402


class Rules(unittest.TestCase):
    def test_format_lists(self):
        self.assertIs(MA.format_list("textures/a/b"), MA.FORMATS_TEXTURES)
        self.assertIs(MA.format_list("GFX/x"), MA.FORMATS_GFX)  # strcasecmp
        self.assertIs(MA.format_list("models/x"), MA.FORMATS_OTHER)
        self.assertIs(MA.format_list("foo"), MA.FORMATS_NOPATH)

    def test_strip(self):
        self.assertEqual(MA.strip_image_extension("a/b.c/d.jpg"), "a/b.c/d")
        self.assertEqual(MA.strip_image_extension("a/b.blend"), "a/b.blend")

    def test_loaded_file(self):
        have = {"textures/w.jpg", "textures/w_alpha.jpg", "gfx/p.tga", "gfx/p.jpg", "gfx/p_alpha.jpg"}
        self.assertEqual(MA.loaded_file("textures/w", have.__contains__), ("textures/w.jpg", "textures/w_alpha.jpg"))
        # .tga comes first: the jpg (and its companion) is never loaded
        self.assertEqual(MA.loaded_file("gfx/p.jpg", have.__contains__), ("gfx/p.tga", None))
        # a name without '/' tries textures/ before the plain name
        self.assertEqual(MA.loaded_file("w", have.__contains__), ("textures/w.jpg", "textures/w_alpha.jpg"))

    def test_engine_pairs(self):
        v = ["gfx/a.jpg", "gfx/a_alpha.jpg", "gfx/b_alpha.jpg", "gfx/c.png", "gfx/c.jpg", "gfx/c_alpha.jpg",
             "x.jpg", "x_alpha.jpg", "textures/x.jpg", "gfx/d_norm.jpg", "gfx/d_norm_alpha.jpg"]
        got = {r["alpha_vpath"]: (r["status"], r["role"]) for r in MA.engine_pairs(v)}
        self.assertEqual(got["gfx/a_alpha.jpg"], ("", "base"))
        self.assertEqual(got["gfx/b_alpha.jpg"], ("no-base", "base"))
        self.assertEqual(got["gfx/c_alpha.jpg"], ("not-loaded", "base"))  # gfx/c.png wins
        self.assertEqual(got["x_alpha.jpg"], ("not-loaded", "base"))  # textures/x.jpg wins
        self.assertEqual(got["gfx/d_norm_alpha.jpg"], ("", "norm"))


class Merge(unittest.TestCase):
    def setUp(self):
        from PIL import Image

        self.Image = Image
        self.tmp = tempfile.TemporaryDirectory()
        self.d = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def jpg(self, name, mode, size, colour):
        p = self.d / name
        self.Image.new(mode, size, colour).save(p, "JPEG", quality=100, subsampling=0)
        return p

    def test_grey_alpha(self):
        c = self.jpg("c.jpg", "RGB", (8, 4), (200, 100, 50))
        a = self.jpg("a.jpg", "L", (8, 4), 128)
        out = self.d / "m.png"
        r = MA.merge_files(c, a, out)
        self.assertEqual(r["status"], "merged")
        with self.Image.open(out) as m:
            self.assertEqual(m.mode, "RGBA")
            self.assertEqual(m.size, (8, 4))
            with self.Image.open(c) as ci:
                self.assertEqual(m.convert("RGB").tobytes(), ci.convert("RGB").tobytes())  # colour untouched
            self.assertEqual(m.getchannel("A").getextrema(), (128, 128))
        self.assertEqual(r["merged_sha256"], hashlib.sha256(out.read_bytes()).hexdigest())

    def test_colour_alpha_uses_blue(self):
        c = self.jpg("c.jpg", "L", (4, 4), 90)
        a = self.jpg("a.jpg", "RGB", (4, 4), (250, 10, 60))
        out = self.d / "m.png"
        self.assertEqual(MA.merge_files(c, a, out)["status"], "merged")
        with self.Image.open(a) as ai:
            blue = ai.convert("RGB").getchannel("B").tobytes()
        with self.Image.open(out) as m:
            self.assertEqual(m.getchannel("A").tobytes(), blue)  # Image_CopyAlphaFromBlueBGRA
            r, g, b, _ = m.getpixel((0, 0))
            self.assertTrue(r == g == b)  # greyscale colour -> B = G = R

    def test_size_mismatch_and_trivial(self):
        c = self.jpg("c.jpg", "RGB", (8, 8), (1, 2, 3))
        self.assertEqual(MA.merge_files(c, self.jpg("a.jpg", "L", (4, 4), 0), None)["status"], "size-mismatch")
        r = MA.merge_files(c, self.jpg("w.jpg", "L", (8, 8), 255), self.d / "t.png")
        self.assertEqual(r["status"], "trivial")
        self.assertFalse((self.d / "t.png").exists())

    def test_decode_error(self):
        c = self.jpg("c.jpg", "RGB", (8, 8), (1, 2, 3))
        bad = self.d / "bad.jpg"
        bad.write_bytes(b"not a jpeg")
        self.assertEqual(MA.merge_files(c, bad, None)["status"], "alpha-decode-error")


if __name__ == "__main__":
    unittest.main()
