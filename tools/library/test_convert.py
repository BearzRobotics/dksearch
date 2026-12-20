"""Tests of convert.py with a stand-in converter; Docling is not run. `python3 -m unittest` in this folder."""

import contextlib
import io
import json
import os
import tempfile
import unittest

import convert


class ConvertTest(unittest.TestCase):
    def test_converts_skips_and_survives_bad_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, out = os.path.join(tmp, "lib"), os.path.join(tmp, "out")
            os.makedirs(os.path.join(root, "a"))
            names = {"a/good.pdf": "one\n<!-- page break -->\ntwo", "bad.pdf": "fail", "boom.pdf": "crash", "slow.pdf": "hang", "last.pdf": "after them all"}
            for name, text in names.items():
                with open(os.path.join(root, name), "w") as f:
                    f.write(text)
            listed = os.path.join(tmp, "list.txt")
            with open(listed, "w") as f:
                f.writelines(os.path.join(root, n) + "\n" for n in names)

            def run(*extra):
                said = io.StringIO()
                with contextlib.redirect_stdout(said), contextlib.redirect_stderr(said):
                    code = convert.main([listed, "--root", root, "--out", out, "--engine", "fake", "--timeout", "3", *extra])
                return code, said.getvalue().strip().splitlines()[-1]

            self.assertEqual(run(), (1, "converted 2, unchanged or left 0, failed 3"))
            with open(os.path.join(out, "a/good.pdf.md")) as f:
                self.assertIn(convert.PAGE_BREAK, f.read())
            self.assertTrue(os.path.exists(os.path.join(out, "last.pdf.md")))
            self.assertFalse(os.path.exists(os.path.join(out, "bad.pdf.md")))
            with open(os.path.join(out, ".failures.txt")) as f:
                why = dict(line.rstrip("\n").split("\t") for line in f)
            self.assertEqual(why["boom.pdf"], "the converter crashed")
            self.assertEqual(why["slow.pdf"], "took longer than 3 s")
            self.assertIn("cannot read this one", why["bad.pdf"])

            # Again: nothing to do, until a file changes.
            self.assertEqual(run(), (0, "converted 0, unchanged or left 5, failed 0"))
            with open(os.path.join(root, "bad.pdf"), "w") as f:
                f.write("mended now")
            self.assertEqual(run(), (0, "converted 1, unchanged or left 4, failed 0"))
            self.assertEqual(run("--retry-failed", "--limit", "1"), (1, "converted 0, unchanged or left 2, failed 1"))
            with open(os.path.join(out, ".state.jsonl")) as f:
                self.assertTrue(all(json.loads(line) for line in f))

    def test_refuses_to_write_into_the_library(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit):
                convert.main([os.devnull, "--root", tmp, "--out", os.path.join(tmp, "md")])


if __name__ == "__main__":
    unittest.main()
