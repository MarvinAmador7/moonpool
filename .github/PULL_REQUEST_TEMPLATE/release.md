<!-- Title: `release: vX.Y.Z`. Change only the versions, CHANGELOG.md (the folded notes) and version mentions in docs
(AGENTS.md → Releases). -->

## Release vX.Y.Z

Stage: <!-- alpha | beta | rc | stable | patch --> (the commits-and-releases skill → Release channels)
Why this stage fits: <!-- e.g. "only fixes since rc.2", "new minor: 3 features, 1 breaking", "first release" -->
Last release: <!-- vX.Y.Z-rc.N | none -->. Changes since it, by kind: <!-- N feature, N fix, N breaking -->
Known issues (beta/rc): <!-- none | list -->

### Stage check

`python3 -I scripts/release-stage.py vX.Y.Z` on this branch (the Release stage check runs it too; the release workflow
runs it again on the tag before anything publishes):

```
<!-- its output: the changes by kind and PASS, or REFUSE with the version it proposes -->
```

<!-- If it refuses, propose its version to the maintainer instead of opening this PR. Only a maintainer overrides it:
they add the release-stage-override label and a line of their own, starting at the beginning of a line, of the form
"Stage override:" followed by their reason. Agents never write that line or add the label. -->

## Gates

- [ ] `main` CI is green at the base of this PR
- [ ] `python3 -I scripts/release-stage.py vX.Y.Z` passes (output above), or a maintainer overrode it on this PR
- [ ] `VERSION`, `MoonpoolVersion.current`, `guest/Cargo.toml` and `guest/Cargo.lock` say X.Y.Z;
      `python3 -I scripts/release-notes.py --check` passes
- [ ] `python3 -I scripts/release-notes.py vX.Y.Z` prints the notes (pasted below)
- [ ] Real-VM check on a quiet host (`Tests/e2e/smoke.sh`, and `Tests/escape/escape.sh` for anything near the
      boundary): <!-- passed, run by … on … | waived by a maintainer (say who and why) -->; VMs and state cleaned up
- [ ] Protocol changes (socket §3.2, guest §3.5) and Swift API changes since the last release are in the changelog as
      **Breaking:** or none

## After merge (maintainer or agent asked to release)

- [ ] Main CI on the merge commit is green, then tag that exact commit and push only the tag
- [ ] Release workflow green; the tarball and its `.sha256` are on the release, unpacked and run from a fresh directory
- [ ] Release URL reported on this PR

## Release notes

```
<!-- output of python3 -I scripts/release-notes.py vX.Y.Z -->
```
