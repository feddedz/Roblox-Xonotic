import unittest
from pathlib import Path

from tools.fonts.extract_metrics import ROOT, ranges, read_face, rle
from tools.fonts.make_atlas import PP, search_size


class ExtractMetricsTest(unittest.TestCase):
    def test_ranges_and_rle(self):
        self.assertEqual(ranges({32: 1, 33: 2, 34: 3, 40: 9}), [[32, 34, 1], [40, 40, 9]])
        self.assertEqual(rle([5, 5, 5, 2, 5]), [5, 3, 2, 1, 5, 1])

    def test_postprocess_padding(self):
        pp = PP(1.0, 1.0)  # Xonotic: r_font_postprocess_outline 1, blur 1
        self.assertEqual((pp.pl, pp.pr, pp.pt, pp.pb), (2, 2, 2, 2))

    def test_xolonium(self):
        p = ROOT / "work/vfs-high/fonts/xolonium-regular.otf"
        if not p.is_file():
            self.skipTest("needs work/vfs-high")
        f = read_face(Path(p))
        self.assertEqual(f["upem"], 1000)
        self.assertEqual(f["height"], 1200)
        self.assertEqual(f["advances"][f["cmap"][ord("A")]], 800)
        self.assertIsNotNone(f["kern"])
        self.assertEqual(search_size(f, 12), 10)  # 1.2 em line height: 12 px requested -> 10 px


if __name__ == "__main__":
    unittest.main()
