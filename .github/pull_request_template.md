## What and why

<!-- What changes for users or contributors, and why. Link issues. If the design changes, say which SPEC.md sections
this PR updates (SPEC.md changes in the same PR as the code). -->

## How it was tested

<!-- Commands run and their results, failures included. VM tests: which host (this Mac or the Mac mini) and that it was
quiet. -->

## Checklist

- [ ] `swift build` and `swift test` pass; for guest changes, `cargo fmt --check`, `cargo clippy -- -D warnings` and
      `cargo test` in `guest/`
- [ ] User-visible change? A note in `changes/<slug>.md` (`Kind: feature|fix|breaking`, then `# CHANGELOG`;
      **Breaking:** marked, with what to do instead). `python3 -I scripts/changes.py --check` passes
- [ ] SPEC.md and docs updated where the design or behavior changed
- [ ] `VERSION`, `MoonpoolVersion.current` and the guest crates' version unchanged (they change only in a
      `release: vX.Y.Z` PR, see AGENTS.md)
- [ ] No VMs, disks or state files left behind by the tests
