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
