# Moonpool

Micro-VMs for coding agents on macOS: a VM built by agents, for agents, not for humans.

Each agent works in its own Linux micro-VM on Apple's Virtualization.framework. The guest has no network card: everything leaves through one host proxy, the moon pool, which allows only listed hosts and adds credentials on the way out, so the agent never holds a secret. Inside the VM, the workspace is transactional: checkpoint, diff, rollback and branch in milliseconds.

Status: **design.** Start with [SPEC.md](SPEC.md) (draft 3). No release yet.

## Layout
- `SPEC.md`: the design spec. Claims are tagged [T] tested, [T mini] tested on the Mac mini, [V] documented, [3P] third party, [I] inferred, [U] unknown.
- `research/`: reviews of the alternatives (BoxLite, Rivet agentOS) and raw benchmark output.
- `spikes/`: the throwaway code behind the measurements:
  - `vz-host/main.swift`: a Virtualization.framework host tool, ad-hoc signed with `vz.entitlements`;
  - `guest-init/init.c`: a static PID 1 with a line protocol on vsock port 5000.

  The kernel used was Kata Containers' `vmlinux-6.18.56-208`, the one Apple's `container` downloads; it's not committed.

## Planned shape
- **Host helper:** `moonpoold`, in Swift, ad-hoc signed with `com.apple.security.virtualization`. It also runs the egress proxy.
- **Guest agent:** in Rust, a static musl binary that is PID 1 and talks to the host over vsock.
- **SDKs:** Swift (in-process), plus TypeScript and others over the helper's Unix socket. Shipped on npm (per-platform optional dependencies), Homebrew and SwiftPM.
- **Platform:** Apple Silicon, macOS 14+ (memory reclaim needs macOS 27).

## License
Apache-2.0 (see LICENSE). The Linux kernel that Moonpool will ship is GPL-2.0, distributed as a separate file with its source.
