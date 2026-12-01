#!/usr/bin/env -S python3 -I
"""The release stage check: does the version asked for fit the changes since the last release tag?

    python3 -I scripts/release-stage.py vX.Y.Z[-alpha.N|-beta.N|-rc.N] [--at <ref>] [--repo <dir>]

It finds the last release tag reachable from the commit (`--at`, default the checkout as it is), reads what changed
since (the change notes in changes/ and the CHANGELOG.md sections newer than that tag, with the kinds fold records
there; scripts/changes.py) and the files that changed, and applies the stage rules in the commits-and-releases skill
("Release channels"). It prints the changes by kind and PASS or REFUSE with the version to use instead.
Exit 0: PASS (with any warnings). 1: REFUSE. 2: it couldn't check (bad arguments, a note that doesn't parse).
CI runs it on a release PR (.github/workflows/release-stage.yml) and the release workflow on the tag, before anything
publishes; scripts/release-stage-gate.sh is where a maintainer's override on the release PR is honoured.

A port of capcomd's scripts/release-stage.ts, with one rule more: with no earlier release tag, the first release is a
prerelease (`0.Y.Z-alpha.1`, `-beta.1` or `-rc.1`), never a stable one and never 1.0.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
from dataclasses import dataclass, field, replace
from typing import Callable, List, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import changes  # noqa: E402
import versions  # noqa: E402

ORDER = {"alpha": 0, "beta": 1, "rc": 2, "stable": 3}


@dataclass(frozen=True)
class Version:
    major: int
    minor: int
    patch: int
    stage: str = "stable"
    n: int = 0


@dataclass
class Change:
    """A change since the last tag: a change note, pending or folded (`recorded`), or a CHANGELOG.md bullet with no
    recorded kind (`untyped`; a **Breaking:** one is `breaking`)."""
    kind: str
    where: str
    text: str
    recorded: bool = False


@dataclass
class Facts:
    requested: Version
    last: Optional[Version]
    # The requested tag already exists on another commit.
    tagged_at: Optional[str] = None
    commits: int = 0
    changes: List[Change] = field(default_factory=list)
    # Files changed since the last tag beyond a release's own edits (versions, CHANGELOG.md, change notes).
    code: List[str] = field(default_factory=list)


@dataclass
class Decision:
    verdict: str
    reasons: List[str]
    warnings: List[str]
    instead: List[str]


def parse_version(s: str) -> Optional[Version]:
    m = re.match(r"^v?(\d+)\.(\d+)\.(\d+)(?:-(alpha|beta|rc)\.([1-9]\d*))?$", s.strip())
    if not m:
        return None
    return Version(int(m.group(1)), int(m.group(2)), int(m.group(3)), m.group(4) or "stable", int(m.group(5) or 0))


def core(v: Version) -> str:
    return f"{v.major}.{v.minor}.{v.patch}"


def show(v: Version) -> str:
    return f"v{core(v)}" + ("" if v.stage == "stable" else f"-{v.stage}.{v.n}")


def key(v: Version):
    """Semver order for the versions this repo uses: alpha < beta < rc < stable within one X.Y.Z."""
    return (v.major, v.minor, v.patch, ORDER[v.stage], v.n)


def count_kinds(cs: List[Change]) -> dict:
    c = {"feature": 0, "fix": 0, "breaking": 0, "untyped": 0}
    for x in cs:
        c[x.kind] += 1
    return c


def _s(n: int) -> str:
    return "" if n == 1 else "s"


def decide(f: Facts) -> Decision:
    """The stage rules (the commits-and-releases skill → Release channels), on the facts gathered from git."""
    r, l = f.requested, f.last
    reasons: List[str] = []
    warnings: List[str] = []
    instead: List[str] = []
    k = count_kinds(f.changes)
    not_fix = k["feature"] + k["breaking"] + k["untyped"]

    def what() -> str:
        parts = [p for p in (k["feature"] and f"{k['feature']} feature", k["breaking"] and f"{k['breaking']} breaking",
                             k["untyped"] and f"{k['untyped']} untyped") if p]
        return f"{', '.join(parts)} change{_s(not_fix)}" + (" (untyped: released before kinds, counted as features)" if k["untyped"] else "")

    # Where features and breaking changes go once l's X.Y.Z is in rc or beta: the next minor (the next major after 1.0
    # for a breaking change), at any of its first prereleases.
    def next_line(frm: Version) -> List[str]:
        base = f"{frm.major + 1}.0.0" if frm.major >= 1 and k["breaking"] else f"{frm.major}.{frm.minor + 1}.0"
        return [f"v{base}-alpha.1", f"v{base}-beta.1", f"v{base}-rc.1"]

    nxt = "major" if l and l.major >= 1 and k["breaking"] else "minor"

    def done() -> Decision:
        return Decision("REFUSE" if reasons else "PASS", reasons, warnings, instead if reasons else [])

    def refuse(why: str, use: List[str] = ()) -> None:
        reasons.append(why)
        for u in use:
            if u not in instead:
                instead.append(u)

    if f.tagged_at:
        refuse(f"{show(r)} is already tagged ({f.tagged_at[:12]}): a published tag never moves; release the next version instead")
    if not l:
        # The first release: a prerelease of 0.Y.Z, at .1.
        warnings.append("no earlier release tag: this is the first release")
        first = f"{r.major}.{r.minor}.{r.patch}" if r.major == 0 else "0.1.0"
        if r.major >= 1:
            refuse("1.0.0 is the maintainer's decision, never an agent's", [f"v{first}-alpha.1"])
        elif r.stage == "stable":
            refuse("the first release is a prerelease: stable follows an rc of the same version, and there is none",
                   [f"v{first}-alpha.1", f"v{first}-beta.1", f"v{first}-rc.1"])
        elif r.n != 1:
            refuse("a new version's first prerelease is .1", [f"v{first}-{r.stage}.1"])
        return done()
    if key(r) <= key(l):
        refuse(f"stages never go backwards: {show(r)} isn't after the last release, {show(l)}",
               [f"v{l.major}.{l.minor}.{l.patch + 1}", *next_line(l)] if l.stage == "stable" else [show(replace(l, n=l.n + 1))])
        return done()
    if not f.commits and not f.code and r.stage != "stable":
        refuse(f"nothing changed since {show(l)}")

    if core(r) == core(l):
        # l is a prerelease of the same X.Y.Z (a stable l would make r not newer).
        if r.stage == "stable":
            # Change notes since the rc (pending or folded) mean changes since it; unrecorded bullets can be the rc's.
            notes = len([c for c in f.changes if c.recorded])
            if l.stage != "rc":
                refuse(f"stable follows an rc of the same version, and {show(l)} is a {l.stage}", [f"v{core(r)}-rc.1"])
            elif f.code or notes:
                listed = ", ".join(f.code[:8]) + (f" and {len(f.code) - 8} more" if len(f.code) > 8 else "")
                refuse(f"stable is the last rc with no code change since, and {len(f.code)} file{_s(len(f.code))} changed since {show(l)}: {listed}"
                       if f.code else f"stable is the last rc with no change since, and {notes} change note{_s(notes)} landed since {show(l)}",
                       next_line(l) if not_fix else [show(replace(l, n=l.n + 1))])
                if not_fix:
                    reasons.append(f"{what()} since {show(l)}: those can't ship in {core(r)} at all, they go in the next {nxt}")
            return done()
        if r.stage == l.stage and r.n != l.n + 1:
            refuse(f"the {r.stage} after {show(l)} is {r.stage}.{l.n + 1}", [show(replace(l, n=l.n + 1))])
        if r.stage != l.stage and r.n != 1:
            refuse("a new stage starts at .1", [f"v{core(r)}-{r.stage}.1"])
        if l.stage == "rc" and not_fix:
            refuse(f"an rc takes only fixes, and {what()} landed since {show(l)}: an rc is what ships as stable, so these go in the next {nxt}", next_line(l))
        elif l.stage == "beta" and k["breaking"]:
            refuse(f"a beta froze {core(r)}, and {k['breaking']} breaking change{_s(k['breaking'])} landed since {show(l)}: "
                   f"this needs the next {'major' if l.major >= 1 else 'minor'}", next_line(l))
        elif l.stage == "beta" and r.stage == "rc" and not_fix:
            refuse(f"an rc has only fixes since the beta, and {what()} landed since {show(l)}: these go in the next {nxt}", next_line(l))
        elif l.stage == "beta" and not_fix:
            warnings.append(f"features keep arriving after a beta ({what()} since {show(l)}): a beta's features are all in. "
                            f"If more are coming, move them to {next_line(l)[0]} and keep {core(r)} to fixes")
        return done()

    if r.major > l.major:
        if l.major == 0:
            refuse("1.0.0 is the maintainer's decision, never an agent's")
        elif r.major != l.major + 1 or r.minor or r.patch:
            refuse(f"the next major is {l.major + 1}.0.0", [f"v{l.major + 1}.0.0-rc.1"])
        elif r.stage == "stable":
            refuse("a major needs at least one rc before stable", [f"v{core(r)}-alpha.1", f"v{core(r)}-beta.1", f"v{core(r)}-rc.1"])
        elif r.n != 1:
            refuse("a new version's first prerelease is .1", [f"v{core(r)}-{r.stage}.1"])
        return done()
    if r.minor > l.minor:
        base = f"{l.major}.{l.minor + 1}.0"
        firsts = [f"v{base}-alpha.1", f"v{base}-beta.1", f"v{base}-rc.1"]
        if r.minor != l.minor + 1 or r.patch:
            refuse(f"the next minor is {base}", firsts)
        elif r.stage == "stable":
            refuse("a minor needs at least one rc before stable", firsts)
        elif r.n != 1:
            refuse("a new version's first prerelease is .1", [f"v{base}-{r.stage}.1"])
        elif l.major >= 1 and k["breaking"]:
            refuse(f"{k['breaking']} breaking change{_s(k['breaking'])} since {show(l)}: after 1.0 that's a major", next_line(l))
        elif not not_fix:
            warnings.append(f"only fixes since {show(l)}: " + (f"a patch, v{l.major}.{l.minor}.{l.patch + 1}, would do" if l.stage == "stable"
                                                              else f"the next {l.stage}, {show(replace(l, n=l.n + 1))}, would do"))
        if l.stage != "stable" and not reasons:
            warnings.append(f"{core(l)} never shipped stable: its changes ship in {base}")
        return done()
    # A later patch of the same X.Y.
    if l.stage != "stable":
        refuse(f"{core(l)} hasn't shipped stable (last: {show(l)}): finish it before a patch", next_line(l) if not_fix else [show(replace(l, n=l.n + 1))])
    elif r.patch != l.patch + 1:
        refuse(f"the next patch is {l.major}.{l.minor}.{l.patch + 1}", [f"v{l.major}.{l.minor}.{l.patch + 1}"])
    elif not_fix:
        refuse(f"a patch takes only fixes, and {what()} landed since {show(l)}", next_line(l))
    elif r.stage != "stable" and r.n != 1:
        refuse("a new version's first prerelease is .1", [f"v{core(r)}-{r.stage}.1"])
    return done()


def report(f: Facts, d: Decision) -> str:
    out = []
    k = count_kinds(f.changes)
    out.append(f"release-stage: {show(f.requested)} ({f.requested.stage}) after {show(f.last) if f.last else 'no release'}, "
               f"{f.commits} commit{_s(f.commits)} since")
    out.append(f"changes since {show(f.last) if f.last else 'the start'}: {k['feature']} feature, {k['fix']} fix, {k['breaking']} breaking"
               + (f", {k['untyped']} untyped (counted as features)" if k["untyped"] else ""))
    width = max([len(c.kind) for c in f.changes] or [0])
    for c in f.changes:
        out.append(f"  {c.kind.ljust(width)}  {c.where}: {c.text}")
    if f.requested.stage == "stable" and f.last:
        out.append(f"code changed since {show(f.last)}: {len(f.code)} file{_s(len(f.code))}" if f.code else f"no code change since {show(f.last)}")
    for w in d.warnings:
        out.append(f"warning: {w}")
    if d.verdict == "PASS":
        out.append(f"PASS: {show(f.requested)} fits the changes")
    else:
        out.append(f"REFUSE: {show(f.requested)} doesn't fit")
        out.extend(f"  - {r}" for r in d.reasons)
        if d.instead:
            out.append(f"  Use instead: {', '.join(d.instead)}")
        out.append("  Tell the maintainer and propose the version above; only their override on the release PR ships it as asked.")
    return "\n".join(out)


# ----------------------------------------------------------------------------------------------------------------
# Gathering the facts from git.

def git(repo: str, args: List[str]) -> Optional[str]:
    """Runs git in `repo`; None when it fails."""
    p = subprocess.run(["git", *args], cwd=repo, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    return p.stdout.decode("utf-8", "replace") if p.returncode == 0 else None


class Reader:
    """Reads files at `at` (a commit), or from the checkout as it is when `at` is None."""

    def __init__(self, repo: str, at: Optional[str]):
        self.repo, self.at = repo, at

    def read(self, path: str) -> Optional[str]:
        if self.at:
            return git(self.repo, ["show", f"{self.at}:{path}"])
        try:
            with open(os.path.join(self.repo, path), encoding="utf-8") as fh:
                return fh.read()
        except OSError:
            return None

    def list(self, d: str) -> List[str]:
        if self.at:
            out = git(self.repo, ["ls-tree", "--name-only", self.at, f"{d}/"]) or ""
            return [p[len(d) + 1:] for p in out.split("\n") if p]
        try:
            return os.listdir(os.path.join(self.repo, d))
        except OSError:
            return []


def _short(s: str) -> str:
    t = re.sub(r"\s+", " ", re.sub(r"^- ", "", s)).strip()
    return t if len(t) <= 90 else t[:89] + "…"


def read_changes(files: Reader, last: Optional[Version]) -> List[Change]:
    """The changes since `last` that CHANGELOG.md (its sections newer than `last`) and changes/ hold."""
    out: List[Change] = []
    lines = (files.read("CHANGELOG.md") or "").split("\n")
    heads = [i for i, l in enumerate(lines) if l.startswith("## ")]
    bounds = [(h, heads[j + 1] if j + 1 < len(heads) else len(lines)) for j, h in enumerate(heads)]
    # Notes already released (recorded in the sections of `last` and before) aren't new, even when a newer section
    # repeats them, as a stable release that keeps its rc's notes does.
    released = set()
    for h, e in bounds:
        v = parse_version(lines[h][3:].strip().split(" ")[0])
        if last and v and key(v) <= key(last):
            released.update(note for note, _ in changes.parse_kinds("\n".join(lines[h + 1:e])))
    for h, e in bounds:
        title = lines[h][3:].strip()
        v = parse_version(title.split(" ")[0])
        if last and v and key(v) <= key(last):
            break
        if title != "Unreleased" and not v:
            continue
        name = show(v)[1:] if v else "Unreleased"
        body = lines[h + 1:e]
        kinds = changes.parse_kinds("\n".join(body))
        bullets = [b for b in body if b.startswith("- ")]
        breaking = [b for b in bullets if "**Breaking:**" in b]
        for note, kind in kinds:
            if note not in released:
                out.append(Change(kind, f"CHANGELOG.md {name}", f"{note}.md", True))
        if kinds:
            # Kinds recorded: a **Breaking:** bullet with no breaking kind next to it is still breaking.
            if breaking and not any(kind == "breaking" for _, kind in kinds):
                out.extend(Change("breaking", f"CHANGELOG.md {name}", _short(b)) for b in breaking)
        else:
            out.extend(Change("breaking" if "**Breaking:**" in b else "untyped", f"CHANGELOG.md {name}", _short(b)) for b in bullets)
    for file in changes.note_files(files.list("changes")):
        n = changes.parse_note(file, files.read(f"changes/{file}") or "")
        first = f" ({_short(n.changelog[0])})" if n.changelog else ""
        out.append(Change(n.kind, "changes", f"{file}{first}", True))
    return out


def gather(repo: str, requested: Version, at: Optional[str] = None) -> Facts:
    """Gathers the facts for `requested` at `at` (a ref; None: the checkout as it is) in the repository `repo`."""
    ref = at or "HEAD"
    head = (git(repo, ["rev-parse", f"{ref}^{{commit}}"]) or "").strip()
    if not head:
        raise ValueError(f"{ref} isn't a commit here")
    tags = [t for t in (git(repo, ["tag", "--merged", head, "--list", "v*"]) or "").split("\n") if t]
    tagged = [(t, parse_version(t)) for t in tags]
    tagged = [(t, v) for t, v in tagged if v and show(v) == t]
    mine = show(requested)
    earlier = sorted(((t, v) for t, v in tagged if t != mine), key=lambda x: key(x[1]), reverse=True)
    last = earlier[0] if earlier else None
    existing = (git(repo, ["rev-parse", "-q", "--verify", f"refs/tags/{mine}^{{commit}}"]) or "").strip() or None
    files = Reader(repo, at)
    facts = Facts(requested, last[1] if last else None, existing if existing and existing != head else None)
    facts.changes = read_changes(files, facts.last)
    if not last:
        facts.commits = int((git(repo, ["rev-list", "--count", head]) or "0").strip() or 0)
    else:
        facts.commits = int((git(repo, ["rev-list", "--count", f"{last[0]}..{head}"]) or "0").strip() or 0)
        diff = git(repo, ["diff", "--name-only", last[0], head] if at else ["diff", "--name-only", last[0]]) or ""
        before = Reader(repo, last[0])
        for path in (p for p in diff.split("\n") if p):
            if path == "CHANGELOG.md" or path.startswith("changes/"):
                continue
            if path in versions.FILES and versions.without_version(path, before.read(path)) == versions.without_version(path, files.read(path)):
                continue
            facts.code.append(path)
    return facts


def main(argv: List[str]) -> int:
    args = list(argv)

    def opt(name: str) -> Optional[str]:
        if name not in args:
            return None
        i = args.index(name)
        if i + 1 >= len(args):
            print(f"release-stage: {name} needs a value", file=sys.stderr)
            sys.exit(2)
        v = args[i + 1]
        del args[i:i + 2]
        return v

    at = opt("--at")
    repo = opt("--repo") or changes.ROOT
    requested = parse_version(args[0]) if len(args) == 1 else None
    if not requested:
        print("usage: python3 -I scripts/release-stage.py vX.Y.Z[-alpha.N|-beta.N|-rc.N] [--at <ref>] [--repo <dir>]", file=sys.stderr)
        return 2
    try:
        facts = gather(repo, requested, at)
    except (ValueError, changes.NoteError) as e:
        print(f"release-stage: {e}", file=sys.stderr)
        return 2
    d = decide(facts)
    print(report(facts, d))
    return 0 if d.verdict == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
