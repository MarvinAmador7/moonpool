Kind: feature

# CHANGELOG

- Workspace paths that are not valid UTF-8 are now reported losslessly. `ws.diff` and `ws.changedSince` add a
  `pathBytes` field (base64 of the path's raw bytes) beside the lossy `path` whenever a path is not valid UTF-8, and
  `ws.export`'s manifest carries the raw bytes of such deleted paths in `deletedBytes`, so a file with a non-UTF-8 name
  survives `ws.export`/`ws.apply` exactly. Consumers that only read `path` are unaffected.
