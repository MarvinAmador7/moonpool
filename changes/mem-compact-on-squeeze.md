Kind: feature

# CHANGELOG

- The guest agent gains a new protocol method, `mem.compact`: an advisory, best-effort kernel memory compaction that writes `"1"` to `/proc/sys/vm/compact_memory` so freed pages coalesce. It is best-effort by design — it takes no guest lock (so it never blocks a park, stop or handshake), it never drops caches (the warm page cache is kept so the next command stays fast), and a guest that does not support it answers that it did nothing rather than failing. Its result is `{compacted}`, plus `error` when the write could not be made.
- The memory-reclaim helper now compacts guest memory before it squeezes an idle VM down: on both the periodic squeeze loop and the host memory-pressure handler it issues `mem.compact` and then balloons to the new, lower target (compact, then balloon, then hold), so the balloon reclaims more host RAM. It is not issued when the target only rises (the guest is being given memory back) or when nothing changes, and its outcome never affects whether the squeeze proceeds.
