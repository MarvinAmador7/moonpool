![Moonpool](assets/moonpool-banner.svg)

# Linux micro-VMs for coding agents

Moonpool is a Swift library and CLI for macOS. Give each agent a Linux VM, run its commands there, and roll back its edits without touching your checkout.

Apple silicon · macOS 14+ · [v0.1.0-alpha.1 (first alpha)](https://github.com/MarvinAmador7/moonpool/releases/tag/v0.1.0-alpha.1) · [Design spec](SPEC.md)

## Run a test suite in Linux

This example uses a template named `project` with a Node project and its dependencies in `/work/repo`.

```sh
mp vm create --template project --name test-run --boot
mp vm exec test-run --cwd /work/repo -- npm test
mp vm destroy test-run
```

`mp vm exec` streams stdout and stderr to your terminal and returns the command’s exit code. To set up the alpha, build the guest kernel and a disk template. [Kernel setup](guest/kernel/README.md) · [Disk templates](scripts/README.md)

## How isolation works

- **Execution.** On the Mac, `moonpoold` boots each VM through Apple’s Virtualization.framework. A small Rust agent receives commands over vsock and executes them inside Linux.
- **Workspace.** Btrfs snapshots let an agent checkpoint before an edit, inspect the diff, then keep the change or roll it back. Branches let it try two fixes from the same checkpoint.
- **Network.** The guest has no network card. Its only route out is a proxy on the Mac. You choose which hosts it can reach and which requests get an API key. The proxy adds the key outside the VM.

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
