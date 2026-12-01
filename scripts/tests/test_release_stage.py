"""scripts/release-stage.py: the stage rules (decide), and the facts it reads from a git repository (gather) with tags,
change notes and a CHANGELOG.md, in a temporary repository per test.

    python3 -I -m unittest discover -s scripts/tests
"""
import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
SCRIPT = os.path.join(SCRIPTS, "release-stage.py")
sys.path.insert(0, SCRIPTS)
_spec = importlib.util.spec_from_file_location("release_stage", SCRIPT)
rs = importlib.util.module_from_spec(_spec)
sys.modules["release_stage"] = rs  # dataclasses look their module up there
_spec.loader.exec_module(rs)

# The fixture's own git identity and config: no global hooks, signing or templates of the machine running the tests.
GIT_ENV = {
    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
    "HOME": tempfile.gettempdir(),
    "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_AUTHOR_NAME": "test", "GIT_AUTHOR_EMAIL": "test@example.com",
    "GIT_COMMITTER_NAME": "test", "GIT_COMMITTER_EMAIL": "test@example.com",
}


def swift(version):
    return f'public enum MoonpoolVersion {{\n  public static let current = "{version}"\n}}\n'


def cargo_toml(version, edition="2021"):
    return f'[workspace]\nmembers = ["proto", "agent"]\n\n[workspace.package]\nversion = "{version}"\nedition = "{edition}"\n'


def cargo_lock(version, serde="1.0.0"):
    return (f'version = 4\n\n[[package]]\nname = "moonpool-agent"\nversion = "{version}"\n\n'
            f'[[package]]\nname = "moonpool-proto"\nversion = "{version}"\n\n[[package]]\nname = "serde"\nversion = "{serde}"\n')


def versioned(version):
    return {"VERSION": version + "\n", "Sources/MoonpoolWire/Version.swift": swift(version),
            "guest/Cargo.toml": cargo_toml(version), "guest/Cargo.lock": cargo_lock(version)}


def changelog(sections):
    return f"# Changelog\n\n## Unreleased\n\n{sections}"


def note(kind, bullet="- Something."):
    return f"Kind: {kind}\n\n# CHANGELOG\n\n{bullet}\n"


def v(s):
    return rs.parse_version(s)


def ch(*kinds):
    return [rs.Change(kind, "changes", f"n{i}.md") for i, kind in enumerate(kinds)]


def facts(requested, last, changes=(), **extra):
    f = rs.Facts(v(requested), v(last) if last else None, None, 3, list(changes), ["Sources/Moonpool/A.swift"])
    for k, x in extra.items():
        setattr(f, k, x)
    return f


class Repo:
    def __init__(self, root, released=True):
        self.dir = tempfile.mkdtemp(dir=root)
        self.git("init", "-q", "-b", "main")
        if released:
            self.commit({**versioned("0.1.0-rc.1"),
                         "CHANGELOG.md": changelog("## 0.1.0-rc.1 (2026-11-01)\n\n- First.\n"),
                         "Sources/Moonpool/A.swift": "let a = 1\n",
                         "changes/README.md": "# Change notes\n"}, "first")
            self.tag("v0.1.0-rc.1")

    def git(self, *args):
        p = subprocess.run(["git", *args], cwd=self.dir, env=GIT_ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if p.returncode != 0:
            raise RuntimeError(f"git {' '.join(args)}: {p.stderr.decode()}")
        return p.stdout.decode().strip()

    def write(self, files):
        for path, text in files.items():
            full = os.path.join(self.dir, path)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w") as fh:
                fh.write(text)

    def commit(self, files, message="change"):
        self.write(files)
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def tag(self, t):
        self.git("tag", "-a", t, "-m", t)

    def rm(self, path):
        os.remove(os.path.join(self.dir, path))


class Versions(unittest.TestCase):
    def test_parse_the_stages_this_repo_uses_and_nothing_else(self):
        self.assertEqual(v("v0.13.0-rc.4"), rs.Version(0, 13, 0, "rc", 4))
        self.assertEqual(v("1.2.3"), rs.Version(1, 2, 3, "stable", 0))
        for bad in ["v1.2", "v1.2.3-rc", "v1.2.3-rc.0", "v1.2.3-pre.1", "v1.2.3+meta"]:
            self.assertIsNone(rs.parse_version(bad), bad)


class StageRules(unittest.TestCase):
    def test_rc_after_rc_takes_only_fixes(self):
        self.assertEqual(rs.decide(facts("v0.13.0-rc.5", "v0.13.0-rc.4", ch("fix", "fix"))).verdict, "PASS")
        for kind in ["feature", "breaking", "untyped"]:
            d = rs.decide(facts("v0.13.0-rc.5", "v0.13.0-rc.4", ch("fix", kind)))
            self.assertEqual(d.verdict, "REFUSE")
            self.assertEqual(d.instead, ["v0.14.0-alpha.1", "v0.14.0-beta.1", "v0.14.0-rc.1"])
            self.assertIn("an rc takes only fixes", " ".join(d.reasons))

    def test_stable_is_the_last_rc_with_no_code_change_since(self):
        self.assertEqual(rs.decide(facts("v0.13.0", "v0.13.0-rc.4", [], code=[])).verdict, "PASS")
        # Copied rc bullets (no recorded kind) aren't changes; a change note since the rc is.
        self.assertEqual(rs.decide(facts("v0.13.0", "v0.13.0-rc.4", ch("untyped"), code=[])).verdict, "PASS")
        recorded = [rs.Change("fix", "changes", "a.md", True)]
        self.assertIn("1 change note landed", rs.decide(facts("v0.13.0", "v0.13.0-rc.4", recorded, code=[])).reasons[0])
        fixed = rs.decide(facts("v0.13.0", "v0.13.0-rc.4", ch("fix"), code=["Sources/Moonpool/A.swift"]))
        self.assertEqual(fixed.verdict, "REFUSE")
        self.assertIn("no code change since", fixed.reasons[0])
        self.assertEqual(fixed.instead, ["v0.13.0-rc.5"])
        featured = rs.decide(facts("v0.13.0", "v0.13.0-rc.4", ch("feature"), code=["Sources/Moonpool/A.swift"]))
        self.assertEqual(featured.instead, ["v0.14.0-alpha.1", "v0.14.0-beta.1", "v0.14.0-rc.1"])
        self.assertEqual(rs.decide(facts("v0.13.0", "v0.13.0-beta.2", [], code=[])).instead, ["v0.13.0-rc.1"])

    def test_stages_and_counters_never_go_backwards_or_skip(self):
        self.assertIn("never go backwards", rs.decide(facts("v0.13.0-alpha.3", "v0.13.0-beta.1", ch("fix"))).reasons[0])
        self.assertEqual(rs.decide(facts("v0.13.0-rc.4", "v0.13.0-rc.4", ch("fix"))).verdict, "REFUSE")
        self.assertEqual(rs.decide(facts("v0.12.9", "v0.13.0", ch("fix"))).verdict, "REFUSE")
        self.assertEqual(rs.decide(facts("v0.13.0-rc.6", "v0.13.0-rc.4", ch("fix"))).instead, ["v0.13.0-rc.5"])
        self.assertEqual(rs.decide(facts("v0.13.0-rc.2", "v0.13.0-beta.1", ch("fix"))).instead, ["v0.13.0-rc.1"])
        self.assertIn("already tagged", rs.decide(facts("v0.13.0-rc.5", "v0.13.0-rc.4", ch("fix"), tagged_at="abcdef1234567890")).reasons[0])
        self.assertIn("nothing changed", rs.decide(facts("v0.13.0-rc.5", "v0.13.0-rc.4", [], commits=0, code=[])).reasons[0])

    def test_a_patch_is_fixes_only_after_a_stable_release_of_that_minor(self):
        self.assertEqual(rs.decide(facts("v0.12.3", "v0.12.2", ch("fix"))).verdict, "PASS")
        self.assertEqual(rs.decide(facts("v0.12.3-rc.1", "v0.12.2", ch("fix"))).verdict, "PASS")
        feature = rs.decide(facts("v0.12.3", "v0.12.2", ch("fix", "feature")))
        self.assertEqual(feature.verdict, "REFUSE")
        self.assertEqual(feature.instead, ["v0.13.0-alpha.1", "v0.13.0-beta.1", "v0.13.0-rc.1"])
        self.assertEqual(rs.decide(facts("v0.12.4", "v0.12.2", ch("fix"))).instead, ["v0.12.3"])
        self.assertIn("hasn't shipped stable", rs.decide(facts("v0.13.1", "v0.13.0-rc.4", ch("fix"))).reasons[0])

    def test_a_minor_while_0x_starts_at_a_prerelease_never_straight_at_stable(self):
        for s in ["v0.14.0-alpha.1", "v0.14.0-beta.1", "v0.14.0-rc.1"]:
            self.assertEqual(rs.decide(facts(s, "v0.13.0-rc.4", ch("feature", "breaking"))).verdict, "PASS")
        self.assertIn("at least one rc before stable", rs.decide(facts("v0.14.0", "v0.13.0", ch("feature"))).reasons[0])
        self.assertEqual(rs.decide(facts("v0.14.0-rc.2", "v0.13.0", ch("feature"))).instead, ["v0.14.0-rc.1"])
        self.assertIn("the next minor is 0.14.0", rs.decide(facts("v0.15.0-rc.1", "v0.13.0", ch("feature"))).reasons[0])
        self.assertIn("a patch, v0.13.1, would do", " ".join(rs.decide(facts("v0.14.0-rc.1", "v0.13.0", ch("fix"))).warnings))
        self.assertIn("maintainer's decision", rs.decide(facts("v1.0.0-rc.1", "v0.13.0", ch("feature"))).reasons[0])

    def test_after_a_beta(self):
        self.assertEqual(rs.decide(facts("v0.14.0-rc.1", "v0.14.0-beta.2", ch("feature"))).verdict, "REFUSE")
        self.assertEqual(rs.decide(facts("v0.14.0-beta.3", "v0.14.0-beta.2", ch("breaking"))).verdict, "REFUSE")
        more = rs.decide(facts("v0.14.0-beta.3", "v0.14.0-beta.2", ch("feature")))
        self.assertEqual(more.verdict, "PASS")
        self.assertIn("features keep arriving after a beta", " ".join(more.warnings))
        self.assertEqual(rs.decide(facts("v0.14.0-rc.1", "v0.14.0-alpha.2", ch("feature"))).verdict, "PASS")

    def test_the_first_release_is_a_prerelease_at_1_never_stable_never_1_0(self):
        for s in ["v0.1.0-alpha.1", "v0.1.0-beta.1", "v0.1.0-rc.1"]:
            d = rs.decide(facts(s, None, ch("feature")))
            self.assertEqual(d.verdict, "PASS", s)
            self.assertIn("first release", " ".join(d.warnings))
        stable = rs.decide(facts("v0.1.0", None, ch("feature")))
        self.assertEqual(stable.verdict, "REFUSE")
        self.assertIn("the first release is a prerelease", stable.reasons[0])
        self.assertEqual(stable.instead, ["v0.1.0-alpha.1", "v0.1.0-beta.1", "v0.1.0-rc.1"])
        self.assertEqual(rs.decide(facts("v0.1.0-alpha.2", None)).instead, ["v0.1.0-alpha.1"])
        one = rs.decide(facts("v1.0.0-alpha.1", None))
        self.assertIn("maintainer's decision", one.reasons[0])
        self.assertEqual(one.instead, ["v0.1.0-alpha.1"])


class FromARepository(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = tempfile.mkdtemp(prefix="moonpool-release-stage-")

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.root, ignore_errors=True)

    def repo(self, released=True):
        return Repo(self.root, released)

    def run_script(self, r, *args):
        p = subprocess.run([sys.executable, "-I", SCRIPT, *args, "--repo", r.dir], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        return p.returncode, p.stdout.decode()

    def test_pending_notes_count_by_kind_and_an_rc_after_an_rc_refuses_a_feature(self):
        r = self.repo()
        r.commit({"Sources/Moonpool/A.swift": "let a = 2\n", "changes/bug.md": note("fix")})
        f = rs.gather(r.dir, v("v0.1.0-rc.2"))
        self.assertEqual(f.last, v("v0.1.0-rc.1"))
        self.assertEqual([c.kind for c in f.changes], ["fix"])
        self.assertEqual(f.commits, 1)
        self.assertEqual(rs.decide(f).verdict, "PASS")
        r.commit({"changes/new.md": note("feature")})
        f = rs.gather(r.dir, v("v0.1.0-rc.2"))
        self.assertEqual([f"{c.text.split(' ')[0]}={c.kind}" for c in f.changes], ["bug.md=fix", "new.md=feature"])
        self.assertEqual(rs.decide(f).instead, ["v0.2.0-alpha.1", "v0.2.0-beta.1", "v0.2.0-rc.1"])

    def test_a_release_commits_folded_section_carries_the_kinds(self):
        r = self.repo()
        r.commit({**versioned("0.1.0-rc.2"),
                  "CHANGELOG.md": changelog("## 0.1.0-rc.2 (2026-11-02)\n\n<!-- kinds: bug=fix -->\n\nRelease candidate: one fix.\n\n- Fixed.\n\n## 0.1.0-rc.1 (2026-11-01)\n\n- First.\n"),
                  "Sources/Moonpool/A.swift": "let a = 2\n"}, "release: v0.1.0-rc.2")
        f = rs.gather(r.dir, v("v0.1.0-rc.2"))
        self.assertEqual(f.changes, [rs.Change("fix", "CHANGELOG.md 0.1.0-rc.2", "bug.md", True)])
        self.assertEqual(rs.decide(f).verdict, "PASS")

    def test_bullets_with_no_recorded_kind_count_as_features_and_breaking_as_breaking(self):
        r = self.repo()
        r.commit({"CHANGELOG.md": changelog("## 0.1.0-rc.2 (2026-11-02)\n\n- A new thing.\n  - Its detail.\n- **Breaking:** x is gone; use y.\n\n## 0.1.0-rc.1 (2026-11-01)\n\n- First.\n")})
        self.assertEqual([c.kind for c in rs.gather(r.dir, v("v0.1.0-rc.2")).changes], ["untyped", "breaking"])
        # With kinds recorded, a **Breaking:** bullet none of them accounts for is still breaking.
        r.commit({"CHANGELOG.md": changelog("<!-- kinds: a=fix -->\n\n- **Breaking:** x is gone; use y.\n\n## 0.1.0-rc.1 (2026-11-01)\n\n- First.\n")})
        self.assertEqual([c.kind for c in rs.gather(r.dir, v("v0.1.0-rc.2")).changes], ["fix", "breaking"])

    def test_stable_from_the_last_rc_version_edits_are_not_code_anything_else_is(self):
        r = self.repo()
        r.commit({**versioned("0.1.0"),
                  "CHANGELOG.md": changelog("## 0.1.0 (2026-11-03)\n\nStable release of 0.1.0-rc.1, no code changes since.\n\n## 0.1.0-rc.1 (2026-11-01)\n\n- First.\n")},
                 "release: v0.1.0")
        f = rs.gather(r.dir, v("v0.1.0"))
        self.assertEqual(f.code, [])
        self.assertEqual(rs.decide(f).verdict, "PASS")
        # Each version file changed beyond its version, and source, are code changes.
        r.write({"guest/Cargo.toml": cargo_toml("0.1.0", edition="2024"), "guest/Cargo.lock": cargo_lock("0.1.0", serde="1.0.1"),
                 "Sources/MoonpoolWire/Version.swift": swift("0.1.0") + "// more\n", "Sources/Moonpool/A.swift": "let a = 3\n"})
        f = rs.gather(r.dir, v("v0.1.0"))
        self.assertEqual(sorted(f.code), ["Sources/Moonpool/A.swift", "Sources/MoonpoolWire/Version.swift", "guest/Cargo.lock", "guest/Cargo.toml"])
        self.assertEqual(rs.decide(f).instead, ["v0.1.0-rc.2"])

    def test_a_stable_section_that_repeats_its_rcs_notes_has_no_new_changes(self):
        r = self.repo()
        r.commit({"CHANGELOG.md": changelog("## 0.1.0-rc.2 (2026-11-02)\n\n<!-- kinds: new=feature -->\n\n- New.\n\n## 0.1.0-rc.1 (2026-11-01)\n\n- First.\n"),
                  "Sources/Moonpool/A.swift": "let a = 2\n"}, "release: v0.1.0-rc.2")
        r.tag("v0.1.0-rc.2")
        r.commit({**versioned("0.1.0"),
                  "CHANGELOG.md": changelog("## 0.1.0 (2026-11-03)\n\nStable release of 0.1.0-rc.2, no code changes since.\n\n<!-- kinds: new=feature -->\n\n- New.\n- **Breaking:** an rc's bullet, repeated.\n\n## 0.1.0-rc.2 (2026-11-02)\n\n<!-- kinds: new=feature -->\n\n- New.\n\n## 0.1.0-rc.1 (2026-11-01)\n\n- First.\n")},
                 "release: v0.1.0")
        f = rs.gather(r.dir, v("v0.1.0"))
        self.assertEqual([c for c in f.changes if c.recorded], [])
        self.assertEqual(rs.decide(f).verdict, "PASS")

    def test_at_checks_a_commit_as_of_then(self):
        r = self.repo()
        r.commit({"changes/new.md": note("feature")})
        r.commit({"CHANGELOG.md": changelog("## 0.1.0-rc.2 (2026-11-02)\n\n<!-- kinds: new=feature -->\n\n- New.\n\n## 0.1.0-rc.1 (2026-11-01)\n\n- First.\n")}, "release")
        r.rm("changes/new.md")
        released = r.commit({}, "release: v0.1.0-rc.2")
        r.tag("v0.1.0-rc.2")
        r.commit({"changes/later.md": note("fix")})  # after the tag: not part of rc.2
        f = rs.gather(r.dir, v("v0.1.0-rc.2"), "v0.1.0-rc.2")
        self.assertEqual(f.last, v("v0.1.0-rc.1"))
        self.assertIsNone(f.tagged_at)
        self.assertEqual([c.kind for c in f.changes], ["feature"])
        self.assertEqual(rs.decide(f).verdict, "REFUSE")
        # From a later commit, the same tag is somewhere else: already released.
        self.assertEqual(rs.gather(r.dir, v("v0.1.0-rc.2"), "HEAD").tagged_at, released)

    def test_with_no_tag_yet_the_first_alpha_passes_and_stable_is_refused(self):
        r = self.repo(released=False)
        r.commit({**versioned("0.0.0"), "CHANGELOG.md": changelog(""), "changes/README.md": "# Change notes\n",
                  "changes/vm.md": note("feature")}, "first")
        code, out = self.run_script(r, "v0.1.0-alpha.1")
        self.assertEqual(code, 0, out)
        self.assertIn("after no release", out)
        self.assertIn("1 feature, 0 fix, 0 breaking", out)
        code, out = self.run_script(r, "v0.1.0")
        self.assertEqual(code, 1, out)
        self.assertIn("Use instead: v0.1.0-alpha.1, v0.1.0-beta.1, v0.1.0-rc.1", out)

    def test_the_command_exits_0_on_pass_1_on_refuse_2_when_it_cant_check(self):
        r = self.repo()
        r.commit({"changes/bug.md": note("fix")})
        code, out = self.run_script(r, "v0.1.0-rc.2")
        self.assertEqual(code, 0, out)
        self.assertIn("changes since v0.1.0-rc.1: 0 feature, 1 fix, 0 breaking", out)
        self.assertIn("PASS: v0.1.0-rc.2 fits the changes", out)
        code, out = self.run_script(r, "v0.1.0")
        self.assertEqual(code, 1)
        self.assertIn("REFUSE: v0.1.0 doesn't fit", out)
        self.assertIn("Use instead: v0.1.0-rc.2", out)
        self.assertEqual(self.run_script(r, "v0.1")[0], 2)
        r.commit({"changes/bad.md": "# CHANGELOG\n\n- No kind.\n"})
        code, out = self.run_script(r, "v0.1.0-rc.2")
        self.assertEqual(code, 2)
        self.assertIn('bad.md: start it with "Kind: feature"', out)


class Gate(unittest.TestCase):
    """scripts/release-stage-gate.sh: a REFUSE passes only with the label and a `Stage override:` line."""

    @classmethod
    def setUpClass(cls):
        cls.root = tempfile.mkdtemp(prefix="moonpool-release-gate-")
        cls.r = Repo(cls.root)
        cls.r.commit({"changes/new.md": note("feature")})

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.root, ignore_errors=True)

    def gate(self, label, body, version="v0.1.0-rc.2"):
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "OVERRIDE_LABEL": label, "PR_BODY": body}
        p = subprocess.run(["bash", os.path.join(SCRIPTS, "release-stage-gate.sh"), version, "--repo", self.r.dir],
                           env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        return p.returncode, p.stdout.decode()

    def test_only_the_label_and_a_reason_together_pass_a_refuse(self):
        self.assertEqual(self.gate("false", "")[0], 1)
        self.assertEqual(self.gate("true", "")[0], 1)
        self.assertEqual(self.gate("false", "Stage override: it's fine")[0], 1)
        self.assertEqual(self.gate("true", "Stage override: <reason>")[0], 1)
        code, out = self.gate("true", "Intro.\r\nStage override: the owner wants it out today\r\n")
        self.assertEqual(code, 0, out)
        self.assertIn("the owner wants it out today", out)
        self.assertEqual(self.gate("true", "Stage override: x", version="v0.1")[0], 2)


if __name__ == "__main__":
    unittest.main()
