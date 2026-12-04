Kind: fix

# CHANGELOG
- `moonpoold` keeps accepting client connections through a transient accept error (for example `ECONNABORTED` under load), instead of its listener stopping on the first one and refusing every later connection. Only closing the socket ends the accept loop.
