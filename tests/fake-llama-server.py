#!/usr/bin/python3 -I
"""Stands in for llama-server in the run test: same flags, a private Unix socket, /health and chat completions."""
import ctypes, http.server, json, os, signal, socketserver, sys

# Never outlive the daemon that started it, even one that crashed or was killed. SIGKILL, so no "stop" is noted and the
# tests that count clean stops still fail when the daemon leaves a server running. (1 is PR_SET_PDEATHSIG.)
ctypes.CDLL(None).prctl(1, signal.SIGKILL)

args = sys.argv[1:]
openvino = "--listen" in args   # started as oculus-models-openvino, not llama-server
sock = args[args.index("--listen" if openvino else "--host") + 1]
model = os.path.basename(args[args.index("--model" if openvino else "-m") + 1]); assert "--alias" in args
log = os.environ["FAKE_LOG"]

def note(text):
    with open(log, "a") as f:
        f.write(text + "\n")

if openvino:
    folder = args[args.index("--model") + 1]
    files = sorted(os.listdir(folder))
    assert "openvino_model.xml" in files and os.path.exists(os.path.join(folder, "openvino_model.bin")), files
    note("start openvino=%s device=%s files=%d" % (args[args.index("--alias") + 1], args[args.index("--device") + 1], len(files)))
else:
    note("start model=%s ngl=%s" % (model[:8], args[args.index("-ngl") + 1]))
    note("context=%s" % args[args.index("-c") + 1])
    path = args[args.index("-m") + 1]
    if "-of-" in path:
        other = path.replace("-00001-of-", "-00002-of-")
        note("split %s first=%d second=%d" % (os.path.basename(path), os.path.getsize(path), os.path.getsize(other)))

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def address_string(self): return "unix"
    def log_message(self, *a): pass
    def send_json(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def do_GET(self):
        self.send_json(200, {"status": "ok"}) if self.path == "/health" else self.send_json(404, {})
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path.startswith("/v1/messages"):
            return self.send_json(200, {"type": "message", "role": "assistant", "content": [{"type": "text", "text": "messages:" + self.path}]})
        if self.path.startswith("/v1/responses"):
            return self.send_json(200, {"object": "response", "output": [{"type": "message", "content": [{"type": "output_text", "text": "responses:" + self.path}]}]})
        text = body["messages"][-1]["content"]
        if body.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            def chunk(s):
                b = s.encode()
                self.wfile.write(b"%x\r\n%s\r\n" % (len(b), b)); self.wfile.flush()
            for word in ("echo", ":", text):
                chunk("data: " + json.dumps({"choices": [{"delta": {"content": word}}]}) + "\n\n")
            chunk("data: [DONE]\n\n")
            self.wfile.write(b"0\r\n\r\n"); self.wfile.flush()
        else:
            self.send_json(200, {"choices": [{"message": {"role": "assistant", "content": "echo:" + text}}]})

class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

def stop(*_):
    note("stop")
    os._exit(0)
signal.signal(signal.SIGTERM, stop)
Server(sock, Handler).serve_forever()
