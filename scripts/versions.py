"""Where Moonpool's version lives, and how to read it from each place.

One number for everything a release ships (AGENTS.md → Releases): `VERSION`, the Swift constant
`MoonpoolVersion.current` (`Moonpool.version`; `mp --version`, `moonpoold --version`, the helper's `hello`), and the
guest crates' version (`guest/Cargo.toml`'s `[workspace.package]`, which both crates inherit, and their entries in
`guest/Cargo.lock`; the agent reports it in its `hello`). scripts/release-notes.py --check says whether they agree;
scripts/release-stage.py uses `without_version` to tell a release's version edits from code changes.
"""
from __future__ import annotations

import re
from typing import Callable, List, Optional, Tuple

VERSION = "VERSION"
SWIFT = "Sources/MoonpoolWire/Version.swift"
CARGO_TOML = "guest/Cargo.toml"
CARGO_LOCK = "guest/Cargo.lock"
CRATES = ("moonpool-agent", "moonpool-proto")
CRATE_MANIFESTS = ("guest/agent/Cargo.toml", "guest/proto/Cargo.toml")
FILES = (VERSION, SWIFT, CARGO_TOML, CARGO_LOCK)

_SWIFT = re.compile(r'(public static let current = )"([^"]*)"')
_LOCK = re.compile(r'(name = "(?:' + "|".join(CRATES) + r')"\nversion = )"([^"]*)"')


def _workspace_package(text: str) -> Optional[Tuple[int, int]]:
    """The [workspace.package] table of a Cargo.toml, as (start, end) offsets."""
    m = re.search(r"(?m)^\[workspace\.package\]\s*$", text)
    if not m:
        return None
    nxt = re.search(r"(?m)^\[", text[m.end():])
    return m.end(), m.end() + nxt.start() if nxt else len(text)


def _cargo_toml(text: str) -> Optional[str]:
    span = _workspace_package(text)
    if not span:
        return None
    m = re.search(r'(?m)^version\s*=\s*"([^"]*)"', text[span[0]:span[1]])
    return m.group(1) if m else None


def read_all(read: Callable[[str], Optional[str]]) -> List[Tuple[str, Optional[str]]]:
    """(where, version) for every place the version lives; None where it can't be read."""
    out: List[Tuple[str, Optional[str]]] = []
    v = read(VERSION)
    out.append((VERSION, v.strip() if v is not None else None))
    s = read(SWIFT)
    m = _SWIFT.search(s) if s is not None else None
    out.append((f"{SWIFT} (MoonpoolVersion.current)", m.group(2) if m else None))
    t = read(CARGO_TOML)
    out.append((f"{CARGO_TOML} [workspace.package]", _cargo_toml(t) if t is not None else None))
    lock = read(CARGO_LOCK) or ""
    found = {m.group(0).split('"')[1]: m.group(2) for m in _LOCK.finditer(lock)}
    for crate in CRATES:
        out.append((f"{CARGO_LOCK} {crate}", found.get(crate)))
    return out


def crates_inherit(read: Callable[[str], Optional[str]]) -> List[str]:
    """The crate manifests that set a version of their own instead of `version.workspace = true`."""
    bad = []
    for path in CRATE_MANIFESTS:
        text = read(path)
        if text is not None and not re.search(r"(?m)^version\.workspace\s*=\s*true\s*$", text):
            bad.append(path)
    return bad


def without_version(path: str, text: Optional[str]) -> Optional[str]:
    """The file with Moonpool's version blanked out, so that a release's version edit compares equal."""
    if text is None:
        return None
    if path == VERSION:
        return ""
    if path == SWIFT:
        return _SWIFT.sub(r'\1""', text)
    if path == CARGO_LOCK:
        return _LOCK.sub(r'\1""', text)
    if path == CARGO_TOML:
        span = _workspace_package(text)
        if not span:
            return text
        table = re.sub(r'(?m)^(version\s*=\s*)"[^"]*"', r'\1""', text[span[0]:span[1]])
        return text[: span[0]] + table + text[span[1]:]
    return text
