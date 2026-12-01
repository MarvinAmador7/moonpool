Kind: feature

# CHANGELOG

- After a VM is restored from a snapshot (park/wake or fork), the guest agent now runs executable hooks in `/etc/moonpool/restore.d/` in lexical order, each inside the guest with a clean environment and `MOONPOOL_GENERATION` set, so a long-lived service in your template can restart cleanly on a clone. Hooks are time-bounded and a failing or slow hook never blocks the VM from coming up.
- A long-lived tool in the guest can learn it was cloned by watching `/run/moonpool/generation`, a file the agent rewrites atomically with the current generation on every handshake. A process that wants a push instead of a poll drops a pidfile (its PID) in `/run/moonpool/generation.d/` and the agent sends it `SIGUSR2` on each restore.
