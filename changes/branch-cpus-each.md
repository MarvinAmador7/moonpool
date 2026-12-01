Kind: feature

# CHANGELOG

- `ws.branch` now takes `cpusEach`, a CPU cap for the branch's execs, so N parallel branch attempts on a few vCPUs don't thrash each other: pass it to `ws.branch` (`mp ws branch VM WS COUNT --cpus-each <n>`). It is a number of vCPUs and may be fractional (`0.5` is half a vCPU, `2` is two). The cap is recorded on every branch the call makes, and each exec bound to a branch gets it on the exec's own cgroup as CPU bandwidth (`cpu.max`: at most `cpusEach` vCPUs of CPU time per 100 ms window). It is floored at the kernel's 1 ms minimum and is not clamped to the VM's vCPU count, so a value at or above the number of online CPUs simply never throttles. Absent means no cap, as before.
