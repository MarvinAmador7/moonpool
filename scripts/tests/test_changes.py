"""scripts/changes.py: parsing change notes and folding them into CHANGELOG.md.

    python3 -I -m unittest discover -s scripts/tests
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

from changes import NoteError, fold_changelog, parse_kinds, parse_note  # noqa: E402

CHANGELOG = "# Changelog\n\nIntro.\n\n## Unreleased\n\n- Existing entry.\n\n## 0.6.0 (2026-10-25)\n\n- Old.\n"


class ChangeNotes(unittest.TestCase):
    def refused(self, name, text, reason):
        with self.assertRaises(NoteError) as e:
            parse_note(name, text)
        self.assertIn(reason, str(e.exception))

    def test_a_note_parses(self):
        n = parse_note("vm-fork.md", "Kind: feature\n\n# CHANGELOG\n\n- One.\n- Two.\n")
        self.assertEqual(n.changelog, ["- One.", "- Two."])
        self.assertEqual(n.kind, "feature")

    def test_bad_notes_are_refused_with_the_reason(self):
        self.refused("Routes.md", "Kind: fix\n# CHANGELOG\n- x", "lowercase")
        self.refused("a.md", "Kind: fix\n", "empty")
        self.refused("a.md", "Kind: fix\n# Notes\n- x", "unknown section")
        self.refused("a.md", "Kind: fix\n# Spec\nx", "unknown section")
        self.refused("a.md", "Kind: fix\n# CHANGELOG\nplain text", "bullets")
        self.refused("a.md", "Kind: fix\nintro\n# CHANGELOG\n- x", "before the first section")
        self.refused("a.md", "Kind: fix\n# CHANGELOG\n- x\n# CHANGELOG\n- y", "twice")

    def test_a_note_says_its_kind_first_and_a_breaking_one_marks_its_bullet(self):
        self.refused("a.md", "# CHANGELOG\n- x", 'start it with "Kind: feature"')
        self.refused("a.md", "Kind: chore\n# CHANGELOG\n- x", "isn't one of feature, fix, breaking")
        self.refused("a.md", "Kind: fix\nKind: fix\n# CHANGELOG\n- x", '"Kind:" appears twice')
        self.refused("a.md", "Kind: fix\n# CHANGELOG\n- **Breaking:** x; use y", "its kind is breaking")
        self.refused("a.md", "Kind: breaking\n# CHANGELOG\n- x", "**Breaking:**")
        self.assertEqual(parse_note("a.md", "Kind: breaking\n# CHANGELOG\n- **Breaking:** x; use y").kind, "breaking")
        # "Kind:" inside a section is text, not the kind.
        self.refused("a.md", "# CHANGELOG\nKind: fix", "")

    def test_fold_appends_bullets_at_the_end_of_unreleased_in_note_order(self):
        out = fold_changelog(CHANGELOG, [parse_note("a.md", "Kind: fix\n# CHANGELOG\n- A."), parse_note("b.md", "Kind: feature\n# CHANGELOG\n- B.")])
        self.assertEqual(out, "# Changelog\n\nIntro.\n\n## Unreleased\n\n<!-- kinds: a=fix b=feature -->\n\n- Existing entry.\n- A.\n- B.\n\n## 0.6.0 (2026-10-25)\n\n- Old.\n")
        self.assertEqual(parse_kinds(out), [("a", "fix"), ("b", "feature")])

    def test_fold_into_an_empty_unreleased(self):
        out = fold_changelog("## Unreleased\n\n## 0.6.0 (2026-10-25)\n", [parse_note("a.md", "Kind: fix\n# CHANGELOG\n- A.")])
        self.assertEqual(out, "## Unreleased\n\n<!-- kinds: a=fix -->\n\n- A.\n\n## 0.6.0 (2026-10-25)\n")

    def test_a_second_fold_keeps_the_kinds_lines_together(self):
        once = fold_changelog("## Unreleased\n\n## 0.6.0 (2026-10-25)\n", [parse_note("a.md", "Kind: fix\n# CHANGELOG\n- A.")])
        twice = fold_changelog(once, [parse_note("s.md", "Kind: breaking\n# CHANGELOG\n- **Breaking:** B; use C.")])
        self.assertEqual(twice, "## Unreleased\n\n<!-- kinds: a=fix -->\n<!-- kinds: s=breaking -->\n\n- A.\n- **Breaking:** B; use C.\n\n## 0.6.0 (2026-10-25)\n")
        self.assertEqual([k for _, k in parse_kinds(twice)], ["fix", "breaking"])

    def test_nothing_to_fold_leaves_the_file_as_it_is(self):
        self.assertEqual(fold_changelog(CHANGELOG, []), CHANGELOG)
        with self.assertRaises(NoteError):
            fold_changelog("# Changelog\n", [parse_note("a.md", "Kind: fix\n# CHANGELOG\n- A.")])


if __name__ == "__main__":
    unittest.main()
