#!/usr/bin/env -S python3 -I
"""Release notes for a tag, from CHANGELOG.md, and the version-agreement check.

    python3 -I scripts/release-notes.py vX.Y.Z [owner/repo]
        Checks that the tag is `v` + VERSION, that every version source agrees (scripts/versions.py), that changes/
        has no pending notes and that CHANGELOG.md has a dated section for it; prints that section with relative links
        pointed at the tag, plus install lines. Exits 1 with the reason otherwise. With GITHUB_OUTPUT set (in
        Actions), also writes version, title and prerelease there.
    python3 -I scripts/release-notes.py --check
        CI, every push: CHANGELOG.md starts with `## Unreleased`, every other section is `## X.Y.Z (YYYY-MM-DD)`, the
        newest released section is VERSION (0.0.0 while nothing is released: it changes only in a release commit), and
        VERSION, the Swift constant and the guest crates agree.

A port of capcomd's scripts/release-notes.ts.
"""
from __future__ import annotations

import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import changes  # noqa: E402
import versions  # noqa: E402

ROOT = changes.ROOT
DEFAULT_REPO = "MarvinAmador7/moonpool"
HEADING = re.compile(r"^## \d+\.\d+\.\d+(-[0-9A-Za-z.]+)? \(\d{4}-\d{2}-\d{2}\)")


class Fail(Exception):
    pass


def read(path: str):
    try:
        with open(os.path.join(ROOT, path), encoding="utf-8") as fh:
            return fh.read()
    except OSError:
        return None


def agreement(read=read) -> str:
    """The one version every source carries; raises Fail naming the ones that differ."""
    found = versions.read_all(read)
    want = found[0][1]
    if not want or not re.match(r"^\d+\.\d+\.\d+(-(alpha|beta|rc)\.[1-9]\d*)?$", want):
        raise Fail(f"VERSION holds {want!r}, not X.Y.Z or X.Y.Z-alpha|beta|rc.N")
    bad = [f"{where} has {v or 'no version'}" for where, v in found[1:] if v != want]
    if bad:
        raise Fail(f"VERSION is {want} but " + "; ".join(bad) + ": change them together, only in a release commit")
    inherit = versions.crates_inherit(read)
    if inherit:
        raise Fail(", ".join(inherit) + " must take the workspace's version (`version.workspace = true`)")
    return want


def check(lines, version: str) -> str:
    heads = [l for l in lines if l.startswith("## ")]
    if not heads or heads[0] != "## Unreleased":
        raise Fail(f'CHANGELOG.md must start with "## Unreleased" (found "{heads[0] if heads else "no sections"}")')
    released = heads[1:]
    for h in released:
        if not HEADING.match(h):
            raise Fail(f'CHANGELOG.md heading "{h}" isn\'t "## X.Y.Z (YYYY-MM-DD)"')
    newest = released[0].split(" ")[1] if released else "0.0.0"
    if newest != version:
        raise Fail(f"VERSION is {version} but the newest CHANGELOG.md release is {newest}"
                   f"{' (none yet: 0.0.0)' if not released else ''}: change it only in a release commit")
    return f"CHANGELOG.md, VERSION, MoonpoolVersion.current and the guest crates agree ({version}; {len(released)} release{'' if len(released) == 1 else 's'})"


def notes(lines, version: str, tag: str, repo: str, changes_dir: str = os.path.join(ROOT, "changes")) -> str:
    if changes.read_notes(changes_dir):
        raise Fail("changes/ still has notes: run `python3 -I scripts/changes.py fold` in the release commit")
    if tag != f"v{version}":
        raise Fail(f"tag {tag} doesn't match VERSION {version} (expected v{version})")
    start = next((i for i, l in enumerate(lines) if re.match(rf"^## {re.escape(version)}( |$)", l)), -1)
    if start < 0:
        raise Fail(f'CHANGELOG.md has no "## {version} (date)" section (move the Unreleased entries under one)')
    heading = lines[start]
    if not re.search(r"\(\d{4}-\d{2}-\d{2}\)", heading):
        raise Fail(f'CHANGELOG.md heading "{heading}" has no (YYYY-MM-DD) date')
    end = next((i for i in range(start + 1, len(lines)) if lines[i].startswith("## ")), len(lines))
    # The `<!-- kinds: ... -->` lines are for scripts/release-stage.py, not readers.
    body = "\n".join(l for l in lines[start + 1:end] if not changes.KINDS_LINE.match(l)).strip()
    body = re.sub(r"\n{3,}", "\n\n", body)  # the blank lines around a removed kinds line
    if not body:
        raise Fail(f"CHANGELOG.md section {version} is empty")
    # Relative links would resolve against the releases page: point them at the tag.
    body = re.sub(r"\]\((?!https?:|#|mailto:)([^)\s]+)\)", lambda m: f"](https://github.com/{repo}/blob/{tag}/{m.group(1)})", body)
    tgz = f"moonpool-{version}-macos-arm64.tar.gz"
    install = f"""### Install

Apple silicon, macOS 14 or later.

```sh
gh release download {tag} --repo {repo} --pattern '{tgz}*'
shasum -a 256 -c {tgz}.sha256
tar -xzf {tgz}
moonpool-{version}/bin/mp --version
```

The archive holds `bin/moonpoold` (the helper, ad hoc signed with `com.apple.security.virtualization`; not notarized),
`bin/mp`, `guest/moonpool-agent` (the guest agent, a static aarch64 musl binary) and `guest/initramfs.cpio` (the
initramfs that boots it). The guest kernel and the disk templates are not part of a release yet: build them with
`scripts/build-kernel.sh` and `scripts/build-template.sh`. A browser marks a download as quarantined; `gh` and `curl`
don't. If you used a browser: `xattr -dr com.apple.quarantine moonpool-{version}`.

Swift package: `.package(url: "https://github.com/{repo}.git", exact: "{version}")`. The tag is the SwiftPM release."""
    return f"{body}\n\n{install}"


def main(argv) -> int:
    if not argv:
        print("usage: python3 -I scripts/release-notes.py vX.Y.Z [owner/repo] | --check", file=sys.stderr)
        return 1
    tag = argv[0]
    repo = argv[1] if len(argv) > 1 else os.environ.get("GITHUB_REPOSITORY") or DEFAULT_REPO
    lines = (read("CHANGELOG.md") or "").split("\n")
    try:
        version = agreement()
        if tag == "--check":
            print(check(lines, version))
            return 0
        text = notes(lines, version, tag, repo)
    except (Fail, changes.NoteError) as e:
        print(f"release-notes: {e}", file=sys.stderr)
        return 1
    print(text)
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a", encoding="utf-8") as fh:
            fh.write(f"version={version}\ntitle=Moonpool {version}\nprerelease={'true' if '-' in version else 'false'}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
