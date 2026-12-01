Kind: feature

# CHANGELOG

- On a host whose egress rule injects an identity, the broker now strips credentials the guest put in the request's query string (`api_key`, `access_token`, `token`, `key`, `auth`, `sig`, `signature`, `password`, `secret` and a few more, matched case-insensitively and split on both `&` and `;`) before forwarding, just as it already strips credential headers. A tunnel or plain host without an injected identity keeps its query untouched. The egress log records how many parameters were removed, never their names or values.
