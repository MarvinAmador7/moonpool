#!/usr/bin/env python3
"""A local stand-in for a model API, for testing the egress broker with no key and no network.

  fake_upstream.py --port-file FILE --log FILE [--cert PEM --key PEM]

It listens on 127.0.0.1 (an ephemeral port, written to --port-file), speaks HTTP/1.1, with TLS when a
certificate is given, and appends one JSON line per request to --log: method, path and every header as it
arrived. The tests read that log to see what the broker really sent.

  POST /v1/messages      JSON; with {"stream": true} in the body, five server-sent events 300 ms apart
  POST /v1/files         reads the body without keeping it; answers its length and SHA-256
  GET  /v1/models        JSON
  GET  /v1/echo          the request's headers, in the response body
  GET  /v1/echo-header   the request's x-api-key, in a response header
  GET  /v1/redirect      307 to https://evil.example/steal
  GET  /v1/big?n=BYTES   BYTES bytes
  GET  /v1/reflect-header?enc=base64|hex|percent   the request's x-api-key, encoded, in a response header
  GET  /v1/reflect-body?enc=base64|hex|percent     the request's x-api-key, encoded, in the response body
  GET  /v1/reflect-gzip  the request's x-api-key in a gzip-compressed body
  GET  /v1/reflect-deflate  the request's x-api-key in a deflate-compressed body
  GET  /v1/slow?delay=SECONDS   sleeps SECONDS (default 130) before answering, to trip the request deadline
"""
import argparse, base64, gzip, hashlib, json, ssl, sys, threading, time, zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

LOCK = threading.Lock()
LOG = None


def encode_secret(value, how):
    """The whole value, aligned, in one of the encodings an echo could hide in (SPEC §5.1 'As built')."""
    raw = value.encode()
    if how == "hex":
        return raw.hex()
    if how == "percent":
        return "".join("%%%02X" % b for b in raw)
    return base64.b64encode(raw).decode()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def record(self, extra=None):
        line = {"method": self.command, "path": self.path, "headers": [[k, v] for k, v in self.headers.items()]}
        if extra:
            line.update(extra)
        with LOCK:
            LOG.write(json.dumps(line) + "\n")
            LOG.flush()

    def body(self, sink):
        """Feeds the request body to sink(bytes) and returns its length."""
        total = 0
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            while True:
                size = int(self.rfile.readline().split(b";")[0].strip(), 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass
                    return total
                left = size
                while left:
                    piece = self.rfile.read(min(left, 1 << 16))
                    if not piece:
                        raise IOError("short chunk")
                    sink(piece)
                    left -= len(piece)
                    total += len(piece)
                self.rfile.readline()
        left = int(self.headers.get("Content-Length", "0"))
        while left:
            piece = self.rfile.read(min(left, 1 << 16))
            if not piece:
                raise IOError("short body")
            sink(piece)
            left -= len(piece)
            total += len(piece)
        return total

    def reply(self, status, obj, headers=()):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Set-Cookie", "session=from-upstream")
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        path = urlparse(self.path).path
        if path == "/v1/files":
            digest = hashlib.sha256()
            n = self.body(digest.update)
            self.record({"bodyBytes": n, "sha256": digest.hexdigest()})
            return self.reply(200, {"id": "file_fake", "bytes": n, "sha256": digest.hexdigest()})
        chunks = []
        n = self.body(chunks.append)
        self.record({"bodyBytes": n})
        try:
            request = json.loads(b"".join(chunks) or b"{}")
        except ValueError:
            request = {}
        if path == "/v1/messages" and request.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for i in range(5):
                event = ("event: content_block_delta\ndata: {\"index\": %d}\n\n" % i).encode()
                self.wfile.write(b"%x\r\n%s\r\n" % (len(event), event))
                self.wfile.flush()
                time.sleep(0.3)
            self.wfile.write(b"0\r\n\r\n")
            return
        self.reply(200, {"id": "msg_fake", "type": "message", "content": [{"type": "text", "text": "hello from the fake upstream"}]})

    def do_GET(self):
        url = urlparse(self.path)
        self.record()
        if url.path == "/v1/echo":
            return self.reply(200, {"headers": dict(self.headers.items())})
        if url.path == "/v1/echo-header":
            return self.reply(200, {}, [("X-Reflected", self.headers.get("x-api-key", "none"))])
        if url.path == "/v1/redirect":
            self.send_response(307)
            self.send_header("Location", "https://evil.example/steal?from=upstream")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if url.path == "/v1/reflect-header":
            how = parse_qs(url.query).get("enc", ["base64"])[0]
            return self.reply(200, {}, [("X-Reflected", encode_secret(self.headers.get("x-api-key", "none"), how))])
        if url.path == "/v1/reflect-body":
            how = parse_qs(url.query).get("enc", ["base64"])[0]
            return self.reply(200, {"echo": encode_secret(self.headers.get("x-api-key", "none"), how)})
        if url.path in ("/v1/reflect-gzip", "/v1/reflect-deflate"):
            secret = self.headers.get("x-api-key", "none").encode()
            blob, coding = (gzip.compress(secret), "gzip") if url.path.endswith("gzip") else (zlib.compress(secret), "deflate")
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Encoding", coding)
            self.send_header("Content-Length", str(len(blob)))
            self.end_headers()
            self.wfile.write(blob)
            return
        if url.path == "/v1/slow":
            time.sleep(float(parse_qs(url.query).get("delay", ["130"])[0]))
            return self.reply(200, {"slept": True})
        if url.path == "/v1/big":
            n = int(parse_qs(url.query).get("n", ["1048576"])[0])
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(n))
            self.end_headers()
            block = b"z" * 65536
            while n > 0:
                self.wfile.write(block[: min(n, len(block))])
                n -= len(block)
            return
        self.reply(200, {"data": [{"id": "fake-model"}], "path": url.path})

    do_DELETE = do_GET
    do_HEAD = do_GET


class Server(ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        # A request the broker cut short (a refused upload) ends here; that is expected, not a fault.
        pass


def main():
    global LOG
    parser = argparse.ArgumentParser()
    parser.add_argument("--port-file", required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--cert")
    parser.add_argument("--key")
    args = parser.parse_args()
    LOG = open(args.log, "a")
    server = Server(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    if args.cert:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(args.cert, args.key)
        server.socket = context.wrap_socket(server.socket, server_side=True)
    with open(args.port_file, "w") as f:
        f.write(str(server.server_address[1]))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    sys.exit(main())
