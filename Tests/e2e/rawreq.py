#!/usr/bin/env python3
"""Runs inside a guest: sends bytes no HTTP client would send to the egress broker and prints what came back.

  rawreq.py [--vsock] [--body] REQUEST

REQUEST is the request with \\r and \\n written as escapes; {a*70000} stands for a run of one byte.
Without --vsock the bytes go to the agent's forwarder on 127.0.0.1:3128; with it they go straight to the
host's vsock port 3, the way a guest that bypasses the forwarder would send them.

Prints "<status> <x-moonpool-denied reason>" for every response on the connection, separated by ", ",
or "closed" when the broker answered nothing. With --body, prints everything received instead.
"""
import codecs, re, socket, sys

args = sys.argv[1:]
vsock = "--vsock" in args
body = "--body" in args
text = [a for a in args if not a.startswith("--")][0]
text = re.sub(r"\{(.)\*(\d+)\}", lambda m: m.group(1) * int(m.group(2)), text)
if vsock:
    s = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    s.settimeout(10)
    s.connect((2, 3))
else:
    s = socket.create_connection(("127.0.0.1", 3128))
    s.settimeout(10)
s.sendall(codecs.decode(text, "unicode_escape").encode("latin1"))
received = b""
while True:
    try:
        piece = s.recv(65536)
    except Exception:
        break
    if not piece:
        break
    received += piece
if body:
    sys.stdout.write(received.decode("latin1"))
    sys.exit(0)
out = []
rest = received
while rest.startswith(b"HTTP/1.1 ") and b"\r\n\r\n" in rest:
    raw_head, rest = rest.split(b"\r\n\r\n", 1)
    head = raw_head.decode("latin1").split("\r\n")
    fields = dict((k.lower(), v) for k, v in (x.split(": ", 1) for x in head[1:] if ": " in x))
    status = head[0].split(" ")[1]
    out.append((status + " " + fields.get("x-moonpool-denied", "")).strip())
    # Step over the body, so that text inside it is not taken for another response.
    if fields.get("transfer-encoding") == "chunked":
        end = rest.find(b"0\r\n\r\n")
        rest = rest[end + 5:] if end >= 0 else b""
    elif status != "100":
        rest = rest[int(fields.get("content-length", "0")):]
print(", ".join(out) if out else "closed")
