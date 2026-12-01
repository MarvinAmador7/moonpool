"""scripts/release-notes.py: the version-agreement check and the notes for a tag.

    python3 -I -m unittest discover -s scripts/tests
"""
import importlib.util
import os
import shutil
import sys
import tempfile
import unittest

SCRIPTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
sys.path.insert(0, SCRIPTS)
_spec = importlib.util.spec_from_file_location("release_notes", os.path.join(SCRIPTS, "release-notes.py"))
rn = importlib.util.module_from_spec(_spec)
sys.modules["release_notes"] = rn  # dataclasses look their module up there
_spec.loader.exec_module(rn)

from test_release_stage import cargo_lock, cargo_toml, swift  # noqa: E402

CRATE = '[package]\nname = "moonpool-agent"\nversion.workspace = true\n'


def files(version, **over):
    fs = {"VERSION": version + "\n", "Sources/MoonpoolWire/Version.swift": swift(version), "guest/Cargo.toml": cargo_toml(version),
          "guest/Cargo.lock": cargo_lock(version), "guest/agent/Cargo.toml": CRATE, "guest/proto/Cargo.toml": CRATE}
    fs.update(over)
    return fs.get


class Agreement(unittest.TestCase):
    def test_every_source_carries_the_same_version(self):
        self.assertEqual(rn.agreement(files("0.1.0-alpha.1")), "0.1.0-alpha.1")

    def test_a_source_that_differs_is_named(self):
        cases = {
            "Sources/MoonpoolWire/Version.swift": swift("0.1.0"),
            "guest/Cargo.toml": cargo_toml("0.1.0"),
            "guest/Cargo.lock": cargo_lock("0.1.0"),
        }
        for path, text in cases.items():
            with self.assertRaises(rn.Fail) as e:
                rn.agreement(files("0.0.0", **{path: text}))
            self.assertIn(path, str(e.exception))
        with self.assertRaises(rn.Fail) as e:
            rn.agreement(files("0.0.0", **{"guest/proto/Cargo.toml": '[package]\nversion = "0.0.0"\n'}))
        self.assertIn("version.workspace = true", str(e.exception))
        with self.assertRaises(rn.Fail):
            rn.agreement(files("0.1"))


class Check(unittest.TestCase):
    def test_unreleased_first_and_the_newest_release_is_version(self):
        self.assertIn("0 releases", rn.check("# Changelog\n\n## Unreleased\n".split("\n"), "0.0.0"))
        with self.assertRaises(rn.Fail):
            rn.check("# Changelog\n\n## Unreleased\n".split("\n"), "0.1.0")
        lines = "## Unreleased\n\n## 0.1.0-alpha.1 (2026-12-01)\n\n- First.\n".split("\n")
        self.assertIn("1 release)", rn.check(lines, "0.1.0-alpha.1"))
        with self.assertRaises(rn.Fail):
            rn.check(lines, "0.0.0")
        with self.assertRaises(rn.Fail):
            rn.check("## 0.1.0 (2026-12-01)\n".split("\n"), "0.1.0")
        with self.assertRaises(rn.Fail):
            rn.check("## Unreleased\n\n## 0.1.0\n".split("\n"), "0.1.0")


class Notes(unittest.TestCase):
    def setUp(self):
        self.empty = tempfile.mkdtemp(prefix="moonpool-release-notes-")

    def tearDown(self):
        shutil.rmtree(self.empty, ignore_errors=True)

    def test_the_section_without_kinds_with_links_at_the_tag_and_install_lines(self):
        lines = ("# Changelog\n\n## Unreleased\n\n## 0.1.0-alpha.1 (2026-12-01)\n\n<!-- kinds: vm=feature -->\n\n"
                 "Alpha: the first release.\n\n- See [SPEC.md](SPEC.md).\n").split("\n")
        text = rn.notes(lines, "0.1.0-alpha.1", "v0.1.0-alpha.1", "o/r", self.empty)
        self.assertTrue(text.startswith("Alpha: the first release.\n\n- See [SPEC.md](https://github.com/o/r/blob/v0.1.0-alpha.1/SPEC.md)."))
        self.assertNotIn("kinds", text)
        self.assertNotIn("\n\n\n", text)
        self.assertIn("moonpool-0.1.0-alpha.1-macos-arm64.tar.gz.sha256", text)
        self.assertIn('exact: "0.1.0-alpha.1"', text)

    def test_refuses_a_tag_that_isnt_version_an_undated_section_or_pending_notes(self):
        lines = "## Unreleased\n\n## 0.1.0-alpha.1\n\n- x\n".split("\n")
        with self.assertRaises(rn.Fail):
            rn.notes(lines, "0.1.0-alpha.1", "v0.1.0-alpha.2", "o/r", self.empty)
        with self.assertRaises(rn.Fail):
            rn.notes(lines, "0.1.0-alpha.1", "v0.1.0-alpha.1", "o/r", self.empty)
        with open(os.path.join(self.empty, "x.md"), "w") as fh:
            fh.write("Kind: fix\n# CHANGELOG\n- x\n")
        with self.assertRaises(rn.Fail):
            rn.notes("## Unreleased\n\n## 0.1.0-alpha.1 (2026-12-01)\n\n- x\n".split("\n"), "0.1.0-alpha.1", "v0.1.0-alpha.1", "o/r", self.empty)


if __name__ == "__main__":
    unittest.main()
