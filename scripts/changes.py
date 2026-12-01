#!/usr/bin/env -S python3 -I
"""Change notes: one file per change in changes/, folded into CHANGELOG.md at release.

Parallel branches that each edit the same CHANGELOG.md lines conflict on every merge; a file of its own per change
never does. Format (changes/README.md): a first line `Kind: feature`, `Kind: fix` or `Kind: breaking`, then a
`# CHANGELOG` section of bullet lines. The kind is what scripts/release-stage.py reads to say which release stage the
changes fit; fold keeps it in CHANGELOG.md as one `<!-- kinds: <note>=<kind> ... -->` line under `## Unreleased`.

    python3 -I scripts/changes.py --check   every note parses (CI)
    python3 -I scripts/changes.py           list the pending notes
    python3 -I scripts/changes.py fold      append the notes' bullets under `## Unreleased`, record their kinds, and
                                            delete the notes (a release's first step)

Python 3.9 or later, standard library only (macOS's own /usr/bin/python3 is 3.9). A port of capcomd's
scripts/changes.ts without its plugin-spec table: the two repositories release the same way.
"""
from __future__ import annotations

import os
import re
import sys
from dataclasses import dataclass, field
from typing import List, Optional

KINDS = ("feature", "fix", "breaking")

_NAME = re.compile(r"^[a-z0-9][a-z0-9.-]*\.md$")
_BREAKING = re.compile(r"\*\*Breaking:\*\*")
KINDS_LINE = re.compile(r"^<!-- kinds: (.*?) -->\s*$")


class NoteError(ValueError):
    """A change note that doesn't parse; the message says why."""


@dataclass
class ChangeNote:
    file: str
    kind: str
    changelog: List[str] = field(default_factory=list)


def parse_note(file: str, text: str) -> ChangeNote:
    """Parses one note. Raises NoteError with the reason when it isn't one."""
    if not _NAME.match(file):
        raise NoteError(f"{file}: name it <lowercase-slug>.md")
    sections: dict = {}
    current: Optional[list] = None
    kind: Optional[str] = None
    for line in text.split("\n"):
        k = None if current is not None else re.match(r"^Kind:\s*(.*?)\s*$", line, re.I)
        if k:
            if kind:
                raise NoteError(f'{file}: "Kind:" appears twice')
            if k.group(1) not in KINDS:
                raise NoteError(f'{file}: "Kind: {k.group(1)}" isn\'t one of {", ".join(KINDS)}')
            kind = k.group(1)
            continue
        h = re.match(r"^# (.+?)\s*$", line)
        if h:
            key = h.group(1).lower()
            if key != "changelog":
                raise NoteError(f'{file}: unknown section "# {h.group(1)}" (only "# CHANGELOG")')
            if key in sections:
                raise NoteError(f'{file}: "# {h.group(1)}" appears twice')
            current = sections[key] = []
        elif current is not None:
            current.append(line)
        elif line.strip():
            raise NoteError(f"{file}: text before the first section")
    changelog = "\n".join(sections.get("changelog", [])).strip()
    if not changelog:
        raise NoteError(f'{file}: empty (give it a "# CHANGELOG" section of "- " bullets)')
    if not changelog.startswith("- "):
        raise NoteError(f'{file}: the CHANGELOG section is a list of "- " bullets')
    if not kind:
        raise NoteError(f'{file}: start it with "Kind: feature", "Kind: fix" or "Kind: breaking" (changes/README.md)')
    if kind != "breaking" and _BREAKING.search(changelog):
        raise NoteError(f"{file}: it has a **Breaking:** bullet, so its kind is breaking")
    if kind == "breaking" and not _BREAKING.search(changelog):
        raise NoteError(f"{file}: a breaking change marks its bullet **Breaking:** and says what to do instead")
    return ChangeNote(file, kind, changelog.split("\n"))


def kinds_line(notes: List[ChangeNote]) -> str:
    """The line fold writes under `## Unreleased`: each note's kind, by the note's name."""
    return "<!-- kinds: " + " ".join(f"{n.file[:-3]}={n.kind}" for n in notes) + " -->"


def parse_kinds(text: str) -> List[tuple]:
    """The (note, kind) pairs recorded in a CHANGELOG.md section's `<!-- kinds: ... -->` lines."""
    out = []
    for line in text.split("\n"):
        m = KINDS_LINE.match(line)
        if not m:
            continue
        for pair in m.group(1).split():
            note, _, kind = pair.partition("=")
            if note and kind in KINDS:
                out.append((note, kind))
    return out


def note_files(names: List[str]) -> List[str]:
    return sorted(f for f in names if f.endswith(".md") and f != "README.md")


def read_notes(directory: str) -> List[ChangeNote]:
    if not os.path.isdir(directory):
        return []
    notes = []
    for f in note_files(os.listdir(directory)):
        with open(os.path.join(directory, f), encoding="utf-8") as fh:
            notes.append(parse_note(f, fh.read()))
    return notes


def fold_changelog(changelog: str, notes: List[ChangeNote]) -> str:
    """CHANGELOG.md with the notes' kinds recorded under `## Unreleased` and their bullets appended at its end."""
    if not notes:
        return changelog
    bullets = [b for n in notes for b in n.changelog]
    lines = changelog.split("\n")
    if "## Unreleased" not in lines:
        raise NoteError('CHANGELOG.md has no "## Unreleased" section')
    start = lines.index("## Unreleased")
    end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("## ")), len(lines))
    last = end
    while last > start + 1 and not lines[last - 1].strip():
        last -= 1
    # The kinds line goes right under the heading, where regrouping the bullets into release notes leaves it alone.
    # An earlier fold's kinds lines stay together with this one's.
    at = start + 1
    kinds = []
    while at < last:
        if KINDS_LINE.match(lines[at]):
            kinds.append(lines[at])
        elif lines[at].strip():
            break
        at += 1
    content = lines[at:last] + bullets
    body = [""] + kinds + [kinds_line(notes)] + ([""] + content if content else [])
    return "\n".join(lines[: start + 1] + body + [""] + lines[end:])


ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def main(argv: List[str]) -> int:
    directory = os.path.join(ROOT, "changes")
    cmd = argv[0] if argv else None
    try:
        notes = read_notes(directory)
    except NoteError as e:
        print(f"changes: {e}", file=sys.stderr)
        return 1
    plural = lambda n, word: f"{n} {word}{'' if n == 1 else 's'}"  # noqa: E731
    if cmd == "--check" and len(argv) == 1:
        print(f"changes: {plural(len(notes), 'pending note')} parse")
    elif cmd == "fold" and len(argv) == 1:
        path = os.path.join(ROOT, "CHANGELOG.md")
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
        try:
            folded = fold_changelog(text, notes)
        except NoteError as e:
            print(f"changes: {e}", file=sys.stderr)
            return 1
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(folded)
        for n in notes:
            os.remove(os.path.join(directory, n.file))
        print(f"changes: folded {plural(len(notes), 'note')}")
    elif cmd is None:
        for n in notes:
            print(f"{n.file}: {n.kind}, {plural(len(n.changelog), 'changelog line')}")
        if not notes:
            print("changes: none pending")
    else:
        print("usage: python3 -I scripts/changes.py [--check | fold]", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
