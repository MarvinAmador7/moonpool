Kind: feature

# CHANGELOG

- Live fork (experimental): fork a running VM into N clones that carry its **running processes**, not just its disk (SPEC §4.3). Use `VM.liveFork(count:)` or `Moonpool.fork(id, count:, live: true)` in Swift, `vm.fork {vm, count, live: true}` over the socket, or `mp vm fork <id> --count N --live`; each returns a full, running child VM with its own id, disk clone and no egress policy, reachable afterwards by its own id. The default disk-only fork (`live: false`) is unchanged.
- The helper advertises a new `fork` capability in its `hello`, distinct from `diskFork`. `fork` means live fork is available; `diskFork` is the disk-only default.
- Admission: a live fork of N children needs N times the source's configured memory free, because each restored child makes all of its RAM resident. The fork is refused with `no_capacity` before the source is touched when the children do not fit; a save that fails leaves the source running and reserves nothing, and a child that fails to restore is cleaned up on its own while the others succeed.
- **Fork at a quiescent point.** The handshake reseeds the kernel's randomness and restarts workload processes via the restore hooks, but it cannot fix userspace generators that keep their own buffers (OpenSSL's DRBG, Node's `randomUUID` cache, V8 `Math.random`, Rust's `ThreadRng`, Python's `random`), nor in-memory TLS sessions or tokens, which are duplicated into every clone. Fork only when no workload process is mid-flight holding such state — for a coding agent, between turns with the agent CLI not running.
