"""upload_images.py --set alpha-merge --dry-run: what would go up, on a synthetic manifest; no network, no writes."""
import contextlib
import io
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import upload_images as UI  # noqa: E402

COLS = ["base", "role", "colour_vpath", "alpha_vpath", "colour_sha256", "alpha_sha256", "status", "merged_sha256",
        "width", "height", "alpha_min", "png_bytes", "replaced", "review", "roblox_state", "tier", "over_limit", "dedupe",
        "upload", "note"]


def row(base, role="base", merged="m", review="reviewed", state="Approved/Active+Approved/Active", tier="auto",
        upload="yes"):
    r = dict.fromkeys(COLS, "")
    r.update(base=base, role=role, colour_vpath=base + ".jpg", alpha_vpath=base + "_alpha.jpg", merged_sha256=merged,
             review=review, roblox_state=state, tier=tier, upload=upload, status="merged")
    return "\t".join(r[c] for c in COLS)


class DryRun(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        d = Path(self.tmp.name)
        self.manifest = d / "alpha-merge.tsv"
        lines = ["# " + "\t".join(COLS) + "   (test)",
                 row("gfx/a", merged="s1"), row("gfx/b", merged="s2", role="norm", tier="review"),
                 row("gfx/c", merged="s1"),  # same PNG as gfx/a (manifest would say no, but the key dedupes too)
                 row("gfx/d", merged="s3", upload="no:same-png-as-dedupe"),
                 row("gfx/e", merged="s4", review="unreviewed:gfx/e_alpha.jpg"),
                 row("gfx/f", merged="s5", state="Approved/Active+Rejected/Active"),
                 row("gfx/g", merged="done1")]
        self.manifest.write_text("\n".join(lines) + "\n", encoding="utf-8")
        self.merged = d / "merged"
        for b, n in (("gfx/a", 100), ("gfx/b", 50), ("gfx/c", 7), ("gfx/g", 1)):
            p = self.merged / (b + ".png")
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_bytes(b"x" * n)
        self.ids = d / "roblox-images.tsv"
        self.ids.write_text("# h\nother\tx\t1\top\tok\t{}\ndone1\tgfx/g.png\t2\top\tok\t{}\n", encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def run_main(self, *args):
        out = io.StringIO()

        def no_network(*_a, **_k):
            raise AssertionError("network used in a dry run")

        with mock.patch.object(UI, "ALPHA_MANIFEST", self.manifest), mock.patch.object(UI, "MERGED", self.merged), \
                mock.patch.object(UI, "IDS", self.ids), mock.patch.object(UI.U, "request", no_network), \
                mock.patch.object(UI, "upload", no_network), contextlib.redirect_stdout(out):
            UI.main(["--user-id", "0", "--set", "alpha-merge", "--dry-run", *args])
        return out.getvalue()

    def test_todo(self):
        todo, refused = UI.alpha_merge_todo({"done1"}, self.manifest)
        self.assertEqual([t[0] for t in todo], ["gfx/a.png", "gfx/b.png"])  # c = same key as a, g done, d not yes
        self.assertEqual(todo[0][2], UI.MERGED / "gfx/a.png")
        self.assertEqual(sorted(r[0] for r in refused), ["gfx/e", "gfx/f"])  # source review rules inherited

    def test_merged_review_gate(self):
        # the review of the merged image itself: anything not "ok" is refused, whatever its sources say
        todo, refused = UI.alpha_merge_todo({"done1"}, self.manifest, merged_review={"gfx/a": "fix-needed"})
        self.assertEqual([t[0] for t in todo], ["gfx/b.png"])  # gfx/c is the same PNG as the held gfx/a: held too
        self.assertIn("gfx/a", [r[0] for r in refused])
        self.assertIn("gfx/c", [r[0] for r in refused])
        self.assertTrue(all(r[1] == "merged image: fix-needed" for r in refused if r[0] in ("gfx/a", "gfx/c")))
        review = Path(self.tmp.name) / "alpha-merge-review.tsv"
        review.write_text("# n\tpage\ttile\tvpath\tflags\tverdict\n1\tp001\t1\tgfx/a\t-\tok\n2\tp001\t2\tgfx/b\tR\thold\n",
                          encoding="utf-8")
        self.assertEqual(UI.merged_review_held(review), {"gfx/b": "hold"})
        with self.assertRaises(SystemExit):  # no review file: nothing may be uploaded
            UI.merged_review_held(Path(self.tmp.name) / "missing.tsv")

    def test_dry_run_prints_plan(self):
        before = self.ids.read_text(encoding="utf-8")
        out = self.run_main("--batch", "1")
        self.assertIn("alpha-merge: 2 done, 2 to upload, 150 bytes", out)
        self.assertIn("2 batches of 1", out)
        self.assertIn("batch 2: 1 files, 50 bytes, gfx/b.png .. gfx/b.png", out)
        self.assertIn("REFUSED (source review): gfx/e", out)
        self.assertIn("dry run: nothing uploaded, no network", out)
        self.assertEqual(self.ids.read_text(encoding="utf-8"), before)

    def test_filters(self):
        self.assertIn("1 to upload, 100 bytes", self.run_main("--roles", "base"))
        self.assertIn("1 to upload, 50 bytes", self.run_main("--tier", "review"))

    def test_missing_png_stops(self):
        (self.merged / "gfx/b.png").unlink()
        with self.assertRaises(SystemExit):
            self.run_main()


if __name__ == "__main__":
    unittest.main()
