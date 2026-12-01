Kind: feature

# CHANGELOG

- A VM's egress capability counters (`requests`, `denied`, `bytesOut`, `bytesIn`) and its budget's use now survive a `moonpoold` restart: they are persisted per VM under `vms/<id>/egress.counters` and reloaded when the VM comes back, so `vm.stats` egress figures and the remaining budget are no longer reset to zero by a restart. Writes are atomic and opportunistic (throttled on the request path via `EgressOptions.statsFlushInterval`, and forced when the policy is set or the VM is stopped, parked or destroyed), so a clean restart keeps the counts; a crash may lose only those served since the last flush. `vm.setEgress` still restarts the budget's use, and that reset is now durable immediately.
