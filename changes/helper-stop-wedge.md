Kind: fix

# CHANGELOG

- A guest that resets in a loop can no longer wedge a VM's whole lifecycle. The hypervisor's stop could stay pending
  forever while the VM held its exclusive lock, so a boot that failed into teardown never returned and every later
  `park` and `destroy` on that VM hung behind it. The stop is now bounded and abandoned if it does not return, so the
  lock is always released; the wait is tunable with `MoonpoolOptions.stopTimeout` (5 s by default).
