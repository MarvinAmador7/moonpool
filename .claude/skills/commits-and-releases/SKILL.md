---
name: commits-and-releases
description: Moonpool's standard for commits, pull requests, change notes (with their kind) and the release cycle (alpha, beta, rc, stable; tagging, watching and verifying a release). Use when committing, opening or merging a PR, writing a change note, or when anyone asks to ship, release, cut, tag or promote a version or a new rc: it checks the stage with scripts/release-stage.py and pushes back when the requested stage doesn't fit the changes.
---
# Commits, PRs and releases in Moonpool

[AGENTS.md](../../../AGENTS.md) is the source of truth for the rules. This skill is the checklist; if it disagrees with
AGENTS.md, AGENTS.md wins (and fix this file in the same change). capcomd releases the same way; this is its skill,
adapted.

## Commits

- Subject: `area: imperative summary`, lowercase after the colon, no trailing period, 72 characters or fewer.
  `area` is what a reader would grep for: `helper`, `guest`, `egress`, `verify`, `kernel`, `template`, `spec`, `bench`,
  `spike N`, `ci`, `release`. Release commits are exactly `release: vX.Y.Z`.
- Body (when the why isn't obvious from the diff): blank line, then what was wrong or why this approach, measured facts
  with the host and date (`[T mini] 2026-11-30`), and what the reader should do differently.
- One topic per commit. Don't mix a refactor with a behavior change. SPEC.md changes in the same commit as the code
  that changes the design.
- Never commit secrets, keys, kernels, disk images, `.vzstate` files or anything under `research/`.
- Author and committer: `marvinamador7 <marvin.ac.cr@gmail.com>`. End the message with a `Co-Authored-By:` line at
  most: never "Generated with Claude Code", a claude.ai link or a `Claude-Session:` line, in commits or PRs.
- Stage only the files you changed (`git add <paths>`, never `-A`): other sessions work in this checkout too.

## Branches and pull requests

- **Until the owner pushes the repository** (MarvinAmador7/moonpool), work lands as local commits on `main`. Never
  push; the owner decides when.
- After that, every change reaches `main` through a PR with green CI, unless the owner asks for a push to `main`.
  Never force-push `main`.
- Branch from up-to-date `main`: `feat/<topic>`, `fix/<topic>`, `spec/<topic>`, `ci/<topic>`. One topic per PR, titled
  like a commit subject. Fill in `.github/pull_request_template.md`, with how it was tested (commands and results,
  failures included).
- **Stacked PRs only for dependent work:** when B can't be reviewed or tested without A. Independent changes are
  independent PRs from `main`. Merge a stack bottom-up and retarget the next PR to `main` after each merge.
- Before saying it's done: `swift build` and `swift test`; for guest changes, in `guest/`: `cargo fmt --all --check`,
  `cargo clippy --locked --workspace --all-targets -- -D warnings` and `cargo test --locked --workspace` (on Linux: on
  macOS the agent builds to a stub; CI runs them on Linux arm64). Report a failure as a failure.
- Anything a user would notice gets a change note in `changes/` in the same PR (below).
- Merge only with green CI. If another PR merged since your last green run, merge `main` into yours and re-run CI
  first: PRs that pass alone can break `main` together.
- Don't touch `VERSION`, `MoonpoolVersion.current` or the guest crates' version outside a release PR.

## Change notes (what becomes the changelog)

- Don't edit `CHANGELOG.md` in a change. Add one file per change, `changes/<slug>.md`, starting with its kind
  (`Kind: feature`, `Kind: fix` or `Kind: breaking`), then a `# CHANGELOG` list:
  [changes/README.md](../../../changes/README.md). `python3 -I scripts/changes.py --check` validates them (CI runs it).
- One bullet per user-visible change (a Swift API, a socket or guest protocol method, an `mp` command, a flag, output,
  behavior, a fix, a removal), written for the user: what changed and how to use it, not how it's built.
- Breaking changes start with **Breaking:**, say what to do instead, and make the note `Kind: breaking`. A change to the
  socket protocol (SPEC §3.2), the guest protocol (§3.5), the Swift API or the store's layout that an older peer can't
  handle is breaking.
- Give the honest kind: it decides which release can ship the note (an rc or a patch takes only fixes). A feature
  called a fix to squeeze into an rc is the mistake the stage check exists to stop.
- Internal refactors, tests, CI, spikes, benchmarks and SPEC.md-only changes get no note.
- At a release, `python3 -I scripts/changes.py fold` moves every note into `CHANGELOG.md` under `## Unreleased` and
  deletes the files; `scripts/release-notes.py` refuses a release while `changes/` still has notes.

## What a release ships, and its trust

- **One version, lockstep.** One `vX.Y.Z` tag, one `CHANGELOG.md`, one GitHub release for everything Moonpool ships:
  the Swift package (`Moonpool`, `MoonpoolClient`, `MoonpoolWire`), `moonpoold`, `mp` and the guest agent. The version
  lives in `VERSION`, `Sources/MoonpoolWire/Version.swift` (`MoonpoolVersion.current`, `Moonpool.version`) and
  `guest/Cargo.toml` (`[workspace.package]`, inherited by both crates, plus their `guest/Cargo.lock` entries).
  `python3 -I scripts/release-notes.py --check` (CI) fails when they disagree. `0.0.0` means nothing released yet.
- **Every artifact says its version:** `mp --version`, `moonpoold --version`, the helper's `hello` (`moonpoold/X.Y.Z`)
  and the agent's `hello` (`moonpool-agent X.Y.Z`). The release workflow runs both binaries from the unpacked tarball
  and refuses a mismatch. Compatibility between the SDKs, the helper and the agent is the protocol versions (§3.2,
  §3.5), not a matrix of release versions.
- **The artifacts** (`.github/workflows/release.yml`), for Apple silicon, macOS 14 or later:
  - `moonpool-X.Y.Z-macos-arm64.tar.gz`: `bin/moonpoold` (release build, ad hoc signed with
    `com.apple.security.virtualization` by `scripts/sign.sh`), `bin/mp`, `guest/moonpool-agent` (static aarch64 musl,
    `scripts/build-guest.sh`), `guest/initramfs.cpio`, LICENSE, README.md, CHANGELOG.md;
  - its `.sha256` (`shasum -a 256 -c` checks it);
  - the notes, from CHANGELOG.md.
  - **The tag is the SwiftPM release:** Swift packages are consumed by git tag
    (`.package(url: "https://github.com/MarvinAmador7/moonpool.git", exact: "X.Y.Z")`; a prerelease needs `exact:`),
    so the tag must never move.
- **Trust, for an open-source release anyone can install:** every artifact has a `.sha256`; binaries are built only by
  the workflow from the tag. `moonpoold` is ad hoc signed and not notarized until a Developer ID exists (never use
  someone else's Apple certificate): the notes say how to clear a browser's quarantine. Not yet (say so in the release
  PR, don't claim them): GitHub build-provenance attestations, an SBOM, notarization.
- **Later** (not in a release until the owner decides; add each to the workflow before relying on it):
  - the guest kernel (GPL-2.0, `scripts/build-kernel.sh`: must ship as a separate file with its source) and the disk
    templates (`scripts/build-template.sh`: gigabytes, reproducible by input hash but not byte for byte). Until then
    users build them; the release notes say so;
  - Homebrew (a formula in a tap, updated by the workflow for stable releases only, as capcomd's);
  - the TypeScript SDK on npm (per-platform optional dependencies, README → Planned shape);
  - attestations, an SBOM, notarization.

## Release channels: when to flag alpha, beta, rc or stable

The stage is part of the version (`X.Y.Z-alpha.N`, `-beta.N`, `-rc.N`, then plain `X.Y.Z`) and the tag (`v…`). The
counter restarts at 1 for each stage; semver orders them alpha < beta < rc < stable, so never go backwards (after a
beta, no new alpha for the same `X.Y.Z`; start `X.Y.(Z+1)` or the next minor instead).

| Stage | Say it when | Promise to users | Gate before tagging |
|---|---|---|---|
| **alpha** | A surface is still moving: the Swift API, socket or guest protocol methods, `mp` commands or the store layout may change or break between alphas. Early feedback. | None. Expect breakage; don't build on it. | CI green. Real-VM check optional. |
| **beta** | The version's features are all in; its API and protocols are frozen except for fixes. Known issues are listed in the changelog summary. | Usable by outside testers; changes are fixes only, plus a **Breaking:** entry if a fix must break something. | CI green, and the real-VM check (`Tests/e2e/smoke.sh`) passed or waived by the owner. |
| **rc** | You'd ship this exact content as stable. No known blocking bug; only fixes since the beta (or the last rc). | Same as stable unless someone finds a blocker. | Full gates (below): real-VM check and the escape suite (`Tests/escape/escape.sh`) passed or waived. |
| **stable** | The last rc had no code change since, and its testing found nothing blocking. | Supported and recommended; GitHub's "latest". | Full gates; changelog summary says "Stable release of X.Y.Z-rc.N, no code changes since". |

How to choose, in order (stop at the first that fits):
1. Fix-only change on a released minor → **patch, straight to stable** (`0.3.1`); add an rc only if the fix touches the
   VM lifecycle, egress, verification, the protocols or anything security-relevant.
2. Minor bump (new feature, **Breaking:**, protocol change) → at least one **rc**; use **alpha/beta** first when the
   change is large, spans host and guest, or changes a protocol.
3. Unsure which stage → pick the earlier, less-promising one and ask the maintainer.
Never go to stable from an alpha or beta; stable always follows an rc of the same `X.Y.Z`. While Moonpool is 0.x,
even a stable release is "early" (README); 1.0.0 is the maintainer's decision, never an agent's.

**The first release is `v0.1.0-alpha.1`** (decided by the owner, 2026-11-30). It happens only when the owner says to
push the repository; until that release PR, the version files stay at `0.0.0`. With no earlier tag, the stage check
accepts only a prerelease at `.1` (`v0.1.0-alpha.1` passes, `v0.1.0` is refused).

What the flag does today (`scripts/release-notes.py`, `release.yml`): any version containing `-` is a GitHub
**prerelease** (not "latest"); a stable one is marked latest. Say the stage in the changelog section's summary line
(`Alpha: …`, `Beta: …`, `Release candidate: …`); the GitHub release title (`Moonpool X.Y.Z-rc.N`) comes from the
version.

Flag these in the release PR: the stage and why it fits the table, what changed since the last stage, and for a beta
or rc, the known issues. If the work doesn't meet the stage's row, say so and propose the earlier stage rather than
shipping it under the later one.

## Cutting a release

### Before any release: pick the stage, push back

- "Ship it", "cut a release" or "new rc" never decides the stage. The changes since the last tag do.
- Step 0, before any branch, fold or version edit: `python3 -I scripts/release-stage.py vX.Y.Z[-stage.N]`. It lists the
  changes since the last release tag by kind and says PASS, or REFUSE with the version to use instead.
- If it refuses, or the request doesn't fit the table above, stop and tell the maintainer plainly what doesn't fit
  ("3 features landed since rc.4; an rc takes only fixes") and propose the version it gives. Do nothing else first.
- Proceed with a stage that doesn't fit only on the maintainer's explicit override. They record it themselves on the
  release PR: the `release-stage-override` label and a `Stage override: <reason>` line in the description (CI and the
  release workflow honour nothing else). Never add either yourself.
- Features still landing during an rc means the rc was early: say so, and propose the next minor (`X.(Y+1).0-alpha.1`,
  `beta.1` or `rc.1`) instead of `rc.N+1`.

Only when a maintainer asks, and only once the repository is pushed. Open the release PR with
`gh pr create --template release.md` (`.github/PULL_REQUEST_TEMPLATE/release.md`) so the gates show on the PR. Releases
are built only by CI from a tag; never create or edit GitHub releases or upload their files by hand, and never move or
delete a published tag. Fix forward with a patch.

1. **Pick the version.** Start from up-to-date `main` with green CI (`gh run list --branch main -L 3`). Read
   `## Unreleased` and the pending notes (`python3 -I scripts/changes.py`). While 0.x: breaking change or notable
   feature → minor bump; fixes only → patch. `python3 -I scripts/release-stage.py vX.Y.Z` must PASS (above). Confirm
   the number with the maintainer.
2. **Release PR** titled `release: vX.Y.Z`. First `python3 -I scripts/changes.py fold`, then change only:
   - the version, to `X.Y.Z`, in `VERSION`, `Sources/MoonpoolWire/Version.swift`, `guest/Cargo.toml`
     (`[workspace.package]`) and the `moonpool-agent` and `moonpool-proto` entries of `guest/Cargo.lock` (`--check`
     requires all of them);
   - `CHANGELOG.md`: `## Unreleased` → `## X.Y.Z (YYYY-MM-DD)` (today), a one-line summary under it (it starts with the
     stage for a prerelease: `Alpha: …`), and a new empty `## Unreleased` above. Edit the folded bullets into release
     notes a user reads top to bottom; keep the `<!-- kinds: … -->` line in its section;
   - docs that pin a version (README's status line, for one).
3. **Check locally:** `python3 -I scripts/release-notes.py --check`, `python3 -I scripts/release-notes.py vX.Y.Z` (must
   print the notes) and `python3 -I scripts/release-stage.py vX.Y.Z` again on the release commit (paste its output in
   the PR; the Release stage check runs it on the PR and the release workflow on the tag). `swift build`, and a local
   `scripts/build.sh <dir>` whose `mp --version` says X.Y.Z.
4. **Real-VM check** on a quiet host (this Mac or the Mac mini, by AGENTS.md's rules): `Tests/e2e/smoke.sh`, and for
   an rc or stable `Tests/escape/escape.sh`. They need a kernel and a template the workflow doesn't build: ask the
   owner to run them or waive them, and say which happened in the PR body. Clean up every VM and state file.
5. **Merge** the release PR once CI is green. Wait for CI on the merge commit on `main`.
6. **Tag that exact commit, push only the tag:**
   `git tag -a vX.Y.Z -m "Moonpool X.Y.Z" <sha> && git push origin vX.Y.Z`
   (the workflow refuses a commit not on `main`; CI having passed is on you).
7. **Watch** `gh run watch` on the Release workflow. Report the release URL (`gh release view vX.Y.Z --json url`) and
   whether it's a prerelease, or the failing job with its log. On failure: fix on `main`, then re-run the workflow
   (Actions → Release → Run workflow, with the tag) for the same tag if nothing published, else cut the next version.
8. **Verify what shipped,** not just that the workflow went green: `gh release view vX.Y.Z --json assets` lists the
   tarball and its `.sha256`; download them into a fresh directory, `shasum -a 256 -c`, unpack, run
   `bin/mp --version` and `bin/moonpoold --version`, and check `codesign -d --entitlements - bin/moonpoold` shows the
   virtualization entitlement. For the Swift package, resolve the tag from a scratch package
   (`.package(url:…, exact: "X.Y.Z")`, `swift build`).

## Promoting an rc to stable

When the last rc found nothing blocking (its real-VM check passed or was waived, no blocker reported): a release PR
`release: vX.Y.Z` from `main` with **no code change since that rc**, only the version (`X.Y.Z-rc.N` → `X.Y.Z`) and a
`CHANGELOG.md` section `## X.Y.Z (date)` whose summary says "Stable release of X.Y.Z-rc.N, no code changes since" (keep
the rc's bullets under it, or point to them). Any code change at all means another rc (`-rc.N+1`) first;
`python3 -I scripts/release-stage.py vX.Y.Z` refuses it otherwise. Then tag and verify as above.

## Never

Push before the owner says so; force-push `main`; push to `main` without being asked; tag a commit that isn't on
`main` or lacks green CI; move, delete or re-push a published tag; create, edit or upload GitHub releases by hand;
change `LICENSE` or the package or product names without a maintainer's decision; bump the version outside a release
PR; add the `release-stage-override` label or a `Stage override:` line yourself.
