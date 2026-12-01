Kind: feature

# CHANGELOG

- The egress broker now caps a single brokered request and its response at a total deadline (`EgressOptions.requestDeadline`, 120 s by default); a request still in flight at the deadline is cut with a `504` (reason `deadline`), so a guest can no longer hold a VM's park or stop back by keeping one request open indefinitely.
