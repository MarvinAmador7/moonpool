# ![Moonpool](assets/moonpool-banner.svg)

**Linux VMs your coding agent can control.**

Moonpool is an open-source Swift library for macOS that gives each coding agent its own Linux micro-VM on Apple’s Virtualization.framework.

The guest has no network card. Outbound requests pass through a host proxy, the *moon pool*, which allows only listed hosts and adds credentials on the way out. The agent never receives those credentials. Inside the VM, an agent can checkpoint, diff, roll back, or branch its workspace in milliseconds.

**First alpha** · [v0.1.0-alpha.1](https://github.com/MarvinAmador7/moonpool/releases/tag/v0.1.0-alpha.1). The Swift API, socket and guest protocols, `mp` commands, and store layout may change between alphas. [Read the design spec (draft 3).](SPEC.md)

## Layout
- `SPEC.md`: the design spec. Claims are tagged [T] tested, [T mini] tested on the Mac mini, [V] documented, [3P] third party, [I] inferred, [U] unknown.
- [`site/`](site/README.md) is the Next.js website. It has its own npm package and lockfile.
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
