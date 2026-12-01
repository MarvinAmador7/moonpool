# Change notes

Each change that users would notice adds one file here instead of editing `CHANGELOG.md`. Parallel branches then never
conflict over its lines.

Name the file after the change, in lowercase (`vm-fork.md`). It starts with its kind, then a `# CHANGELOG` list:

```markdown
Kind: breaking

# CHANGELOG

- `mp vm fork` copies a running VM in about 20 ms; the copy starts paused.
- **Breaking:** `vm.create` no longer takes `--disk`; use `--template` instead.
```

The kind is one of:

- `feature`: something new or changed that users can use (an API, a socket method, an `mp` command, a flag, new
  output);
- `fix`: something that didn't work as it should and now does, with nothing new to learn;
- `breaking`: something users must change on their side (the Swift API, the socket or guest protocol, the store's
  layout, a flag). Its bullet starts with **Breaking:** and says what to do instead, and a note with a **Breaking:**
  bullet is `breaking`.

A note that mixes kinds, like the example, takes the strongest (breaking, then feature), or becomes two notes. The kind
decides which release can ship it: an rc or a patch takes only fixes (`python3 -I scripts/release-stage.py`, the
commits-and-releases skill → Release channels), so don't call a feature a fix to get it into one.

Write the bullets for users, as AGENTS.md says: what changed and how to use it, not how it was built. Internal
refactors, tests, CI, spikes, benchmarks and SPEC.md-only changes get no note.

`python3 -I scripts/changes.py` lists the pending notes and `--check` validates them (CI runs it). At a release,
`python3 -I scripts/changes.py fold` moves every note into `CHANGELOG.md` under `## Unreleased` and deletes the files
(AGENTS.md → Releases). It keeps the kinds in one `<!-- kinds: <note>=<kind> … -->` line under the heading, where
`scripts/release-stage.py` reads them later; leave that line in its section when you edit the notes into release notes.
