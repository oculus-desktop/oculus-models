#!/usr/bin/python3 -I
"""A read-only OCI registry on 127.0.0.1 that serves one model, one layer of SIZE bytes, at RATE bytes a second, so a test can
watch an install in progress. usage: slow-registry.py PORTFILE SIZE RATE [ID...]
Writes the port to PORTFILE once it listens. The model is served under every ID given (default "tiny")."""
import hashlib, http.server, json, sys, time

portfile, size, rate = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
ids = sys.argv[4:] or ["tiny"]

layer = (b"slow weights\n" * (size // 13 + 1))[:size]
layer_digest = "sha256:" + hashlib.sha256(layer).hexdigest()
config = b"{}"
config_digest = "sha256:" + hashlib.sha256(config).hexdigest()
manifest = json.dumps({
    "schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
    "config": {"mediaType": "application/vnd.oci.empty.v1+json", "digest": config_digest, "size": len(config)},
    "layers": [{"mediaType": "application/vnd.oculus.model.weights.v1", "digest": layer_digest, "size": len(layer)}],
}).encode()
manifest_digest = "sha256:" + hashlib.sha256(manifest).hexdigest()
blobs = {layer_digest: layer, config_digest: config}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, body, ctype, head=False, slow=False):
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Docker-Content-Digest", "sha256:" + hashlib.sha256(body).hexdigest())
        self.end_headers()
        if head:
            return
        step = max(rate // 10, 1) if slow else len(body) or 1
        for i in range(0, len(body), step):
            self.wfile.write(body[i:i + step])
            self.wfile.flush()
            if slow:
                time.sleep(0.1)

    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError):
            pass  # the client gave up: a cancelled install

    def do_HEAD(self):
        self.do_GET(True)

    def do_GET(self, head=False):
        parts = self.path.split("?")[0].strip("/").split("/")
        if parts == ["v2"]:
            return self.reply(b"{}", "application/json", head)
        if len(parts) >= 4 and parts[0] == "v2" and parts[1] in ids:
            if parts[-2] == "manifests":
                return self.reply(manifest, "application/vnd.oci.image.manifest.v1+json", head)
            if parts[-2] == "blobs" and parts[-1] in blobs:
                return self.reply(blobs[parts[-1]], "application/octet-stream", head, slow=parts[-1] == layer_digest)
        self.send_response(404)
        self.end_headers()

class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

srv = Server(("127.0.0.1", 0), Handler)
with open(sys.argv[1], "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
