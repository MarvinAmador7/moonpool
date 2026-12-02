Kind: feature

# CHANGELOG

- The helper now reclaims memory from idle VMs while they run (SPEC §6), instead of holding every VM at its configured `max` until it is parked. On macOS 27 and later a background loop watches each running VM's host footprint and the guest's `MemAvailable`, and when an idle VM (no request in flight for the idle grace, 10 s by default) is holding more host memory than it is using (by more than a 256 MiB margin by default), it inflates the balloon to `max(floor, workingSet + 128 MiB)` and holds it there, giving memory back the moment the guest needs it again. The balloon is always kept within `[floor, max]`. On macOS 26.x, where a booted guest's balloon frees nothing, the loop does not squeeze and the helper relies on park, as before. The helper picks the policy from the macOS version at startup (and confirms it with a best-effort probe VM when one can boot). Admission is unchanged: every VM still counts at its `max` and overcommit stays 1.0.
- Under host memory pressure (`DISPATCH_SOURCE_TYPE_MEMORYPRESSURE`) the helper now squeezes all VMs and then parks the least-recently-used ones (one on a warning, more on a critical).
- `vm.stats` gains `balloonTargetBytes`: the memory balloon's current target while a VM runs (its `max` until the reclaim policy squeezes it), or absent when the VM is not running.
- New knobs on `MoonpoolOptions.reclaim` and on `moonpoold`: `--no-reclaim` holds every VM at its `max` (no squeezing); `--reclaim-margin-mb` and `--reclaim-headroom-mb` tune when an idle VM is squeezed and how much slack it keeps.
