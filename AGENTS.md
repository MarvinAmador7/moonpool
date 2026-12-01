# Working on Moonpool (for coding agents)

- Commits are authored and committed as `marvinamador7 <marvin.ac.cr@gmail.com>`. End messages with a `Co-Authored-By:` line at most. Never put "Generated with Claude Code", a claude.ai link or a `Claude-Session:` line in a commit or PR.
- **Local commits only for now.** The GitHub repo (MarvinAmador7/moonpool, public, still empty) is the remote, but don't push until the owner says so.
- SPEC.md is the source of truth. Change it in the same commit as the code that changes the design. Tag claims as the spec does: [T], [T mini], [V], [3P], [I], [U].
- Measure on a quiet host. This Mac (16 GB) swaps under load and once gave timings 5–10× too slow.
- **The Mac mini** (`ssh mar@Marvins-Mac-mini.local`, or `ssh mar@marvins-mac-mini` when the `.local` name does not resolve: M4 Pro, 24 GB, macOS 26.6.2) is the benchmark host. It is also the owner's PerfLoop runner:
  - never run while `pgrep -fl perfloop` shows a run;
  - no sudo;
  - leave no VM or process running;
  - the owner lifted the earlier limits on 2026-11-27 (only `~/moonpool-spike`, under 3 GB, only a README left behind): use the disk and keep toolchains and templates there as needed. Keep everything under `~/moonpool-spike` anyway, so it stays easy to find and delete.
- **VMs:** no sudo and nothing installed system-wide. Every experiment cleans up its VMs, disks and state files.
- Never copy Ignition's code (AGPL-3.0); only ideas. Read shuru (Apache-2.0) before building what it already has.

## Changes

The checklist is [.claude/skills/commits-and-releases/SKILL.md](.claude/skills/commits-and-releases/SKILL.md); these are the rules, and where the two disagree, this file wins.

- Once the repo is pushed, every change reaches `main` through a pull request with green CI (`.github/workflows/ci.yml`), unless the owner asks for a push to `main`. Never force-push `main`. Stack PRs only for dependent work.
- Before you say a change is done: `swift build` and `swift test`; for anything under `guest/`, `cargo fmt --all --check`, `cargo clippy --locked --workspace --all-targets -- -D warnings` and `cargo test --locked --workspace` (CI runs them on Linux arm64, where the agent builds for real). Report failures as failures.
- Stage only the files you changed (`git add <paths>`, never `-A`): other sessions work in this checkout.
- Anything a user would notice (an API, a protocol method, an `mp` command, a flag, output, behavior, a fix, a removal) gets a change note: a new file `changes/<slug>.md` whose first line is its kind (`Kind: feature`, `Kind: fix` or `Kind: breaking`), then a `# CHANGELOG` list, in the same commit or PR ([changes/README.md](changes/README.md)). Don't edit `CHANGELOG.md` itself; the notes are folded into it at release. Write it for users. Mark breaking changes with **Breaking:** and say what to do instead. Give the honest kind: an rc or a patch takes only fixes. Internal refactors, tests, spikes, benchmarks and SPEC.md-only changes don't need a note.
- Don't touch the version (`VERSION`, `MoonpoolVersion.current` in `Sources/MoonpoolWire/Version.swift`, `guest/Cargo.toml` and the crates' entries in `guest/Cargo.lock`) outside a release. `python3 -I scripts/release-notes.py --check` (CI) checks they agree with each other and with CHANGELOG.md.

## Releases

Releases follow [Semantic Versioning](https://semver.org) and a [Keep a Changelog](https://keepachangelog.com) style changelog, and are built only by CI from a tag (`.github/workflows/release.yml`). Cut one only when the owner asks, and never before the owner says to push the repo.

- **The first release is `0.1.0-alpha.1`** (the owner's decision, 2026-11-30). It is cut only once the owner says to push the repo; until that release PR the version stays `0.0.0`.
- One version for everything a release ships: the Swift package, `moonpoold`, `mp` and the guest agent. The tag is the SwiftPM release.
- Stages: alpha, beta, rc, stable (the skill → Release channels). While 0.x: breaking changes or notable features bump the minor; fixes only bump the patch. A minor goes through at least one rc; stable is the last rc with no code change since. Stages never go backwards. 1.0.0 is the owner's decision.
- Before any release, run `python3 -I scripts/release-stage.py vX.Y.Z[-stage.N]`. If it refuses, tell the owner what doesn't fit and propose the version it gives; don't proceed. Only the owner can override it, with the `release-stage-override` label and a `Stage override: <reason>` line on the release PR. Agents never add either.
- The release PR is titled `release: vX.Y.Z` and uses `.github/PULL_REQUEST_TEMPLATE/release.md`: `python3 -I scripts/changes.py fold`, then only the version files, `CHANGELOG.md` (dated section, a one-line summary naming the stage) and docs that pin a version. After it merges with green CI, tag that exact commit on `main` and push only the tag.

Never: create, edit or upload GitHub releases or their files by hand (the workflow is the only publisher; re-run it for the same tag to update one); move, delete or re-push a published tag (fix forward with the next version); tag a commit that isn't on `main` or whose CI didn't pass; change `LICENSE` or the package's name without the owner's decision.
