Kind: feature

# CHANGELOG

- An exec can now be capped so one command can't take the whole VM down: pass `memoryMb` and/or `maxPids` to `exec.start` (and `ExecOptions.memoryMb` / `ExecOptions.maxPids` in the Swift API), or `mp vm exec --mem-limit <MiB>` / `--max-pids <n>`. The guest enforces them on the exec's own cgroup (`memory.max`, `pids.max`); exceeding the memory limit OOM-kills the exec and the pid limit refuses further process creation. Absent means no limit, as before.
