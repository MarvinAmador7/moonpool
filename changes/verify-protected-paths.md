Kind: feature

# CHANGELOG

- Clean-room verification now protects the template's own tools from a tampered workspace. `verify.run` writes no
  workspace entry or deletion under a set of protected path prefixes (defaulting to `node_modules`), so a patch can no
  longer slip a replaced runner, binary or config (for example `node_modules/.bin/jest`) into the clean room and fool
  the check; the result reports how many entries were skipped. Tune it with `VerifyPlan.protectedPaths` (and
  `VerifyRequest.protectedPaths` on the socket), or from the CLI with `mp verify --protect <prefix>` to add one and
  `mp verify --no-protect` to turn protection off.
