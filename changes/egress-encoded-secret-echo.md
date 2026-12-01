Kind: feature

# CHANGELOG

- The egress broker now withholds a response that echoes the host's injected secret not only in the clear but also base64-, hex- or percent-encoded, and when the secret is hidden inside a `gzip`- or `deflate`-compressed body: a compressed response from an injected host is read whole, inflated (bounded by `EgressOptions.maxDecodedScanBytes`, 8 MiB by default) and scanned before any byte reaches the guest. A compressed body the broker cannot inflate and scan safely — brotli, a malformed stream, or one past the bound — is withheld with reason `secret_echo` rather than forwarded blind.
