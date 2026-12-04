![Moonpool](assets/moonpool-banner.svg)

# Linux micro-VMs for coding agents

Moonpool is a Swift library and CLI for giving each coding agent its own Linux machine on your Mac. Your agent runtime can snapshot a workspace before a shell command, try two fixes from the same starting point, and test the patch it picks in a fresh VM.

Apple silicon · macOS 14+ · [v0.1.0-alpha.1 (first alpha)](https://github.com/MarvinAmador7/moonpool/releases/tag/v0.1.0-alpha.1) · [Design spec](SPEC.md)

## Why a VM per agent?

Say an agent gets a failing test to pass after editing a source file, running an install script, and restarting a service. You want to know whether its source change is enough. You also want to let it try a second fix without losing the first.

- **Undo an install.** A Btrfs checkpoint covers the whole workspace volume, including untracked files and package caches on it. Roll it back in place and a running `tsc --watch` sees the original files again.
- **Try two fixes at once.** Branch the workspace inside one VM. Each attempt sees its own writable files at the same path and shares the Linux kernel. Fork the VM when each attempt needs its own kernel.
- **Check the patch independently.** Export the candidate and run host-chosen checks on it in a fresh copy of the template. Protected paths keep the template’s copy of the test runner intact when Moonpool applies the patch.
- **Call an API without exposing the key.** The guest has no network card. A proxy on the Mac, the *moon pool*, checks the destination, method, and path of a model request and adds the API key before forwarding it. [Egress policy](SPEC.md#51-code-as-adversary)
- **Wait between turns.** Park a VM to free its guest memory on the Mac. Wake it with its dev server, language server, and other processes still running.

## From an edit to a verified patch

This example uses `jq` and a Btrfs template named `project` with a Node repo in `/work/repo`, its dependencies installed, and `format` and `test` scripts. The formatter stands in for any tool the agent wants to run.

```sh
mp vm create --template project --name attempt --boot
ws=$(mp ws open attempt /work/repo | jq -er '.result.ws')
mp ws begin attempt "$ws" format
mp vm exec attempt --ws "$ws" --cwd /work/repo -- npm run format
mp ws diff attempt "$ws"
```

The diff lists the files the formatter touched. Save the candidate on the Mac, undo it in the working VM, then test the saved patch in a fresh VM.

```sh
mp ws export attempt "$ws" format candidate.mppatch
mp ws rollback attempt "$ws" format
mp verify --template project --patch candidate.mppatch -- npm test
mp vm destroy attempt
```

`mp verify` exits with 0 if the checks pass and 1 if they fail. The verdict includes an `outputRef` for retrieving a check’s full log with `mp output`.

On an M4 Pro Mac mini, the median checkpoint took **2.0 ms** on a react-admin workspace. Rolling back a 13-file change took **3.6 ms** [T mini]. [Workspace measurements](SPEC.md#35-guest-protocol-helper-to-agent-over-vsock)

**Set up the alpha.** The release includes `mp`, the Swift daemon that boots VMs through Apple’s Virtualization.framework, and the Rust guest agent. Build the guest kernel and disk template separately. [Release and installation](https://github.com/MarvinAmador7/moonpool/releases/tag/v0.1.0-alpha.1) · [Guest kernel](guest/kernel/README.md) · [Disk templates](scripts/README.md)

<details>
<summary><strong>CLI command reference</strong></summary>

Run `mp --help` for arguments and flags. VM commands accept an ID or a unique VM name.

| What the agent runtime needs to do | Commands |
| --- | --- |
| Prepare a reusable starting disk | `mp template create`, `key`, `list`, `delete` |
| Allocate a VM and manage its lifetime | `mp vm create`, `boot`, `list`, `ttl`, `destroy` |
| Run a tool, move files, or retrieve its log | `mp vm exec`, `copy-in`, `copy-out` · `mp output` |
| Inspect, suspend, or restore a running session | `mp vm ping`, `stats`, `pause`, `resume`, `park`, `wake` |
| Save or duplicate a whole VM | `mp vm checkpoint`, `rollback`, `fork` (live fork is experimental) |
| Track and undo workspace edits | `mp ws open`, `begin`, `diff`, `changed-since`, `log`, `commit`, `rollback` |
| Explore alternatives and check a candidate | `mp ws branch`, `export` · `mp verify` |
| Configure outbound access and credentials | `mp vm egress` · `mp secret set`, `list`, `delete` |
| Inspect the host, collect expired resources, watch events, or call the socket API | `mp --version`, `hello`, `capacity`, `gc`, `events`, `call` |

</details>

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
